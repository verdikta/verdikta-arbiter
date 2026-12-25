#!/bin/bash
# Node A6a, on the real binary: smartcontract/chainlink:2.23.0 with Postgres, anvil,
# the ArbiterOperator of this checkout (built by forge, with the Foundry suite's LINK,
# keeper and consumer stand-ins) and a fake External Adapter. What the design reads from
# Chainlink's source is measured here. It needs Docker and linux/amd64 (the image has no
# arm64 variant; JOB_TIMEOUTS_EMULATE=1 runs it emulated on another architecture, slowly);
# installer.yml runs it on every change to chainlink-node/, installer/ or the operator.
#
#   default    the 10 m default, the config rendered from the template, a restart
#              taking a config change and nothing else taking it, a stale job measured,
#              replaced by apply-job-timeouts.sh with its id, and then answering a real
#              OracleRequest log; each limit cutting a run, at a scale of seconds.
#              The job's admission gates and its bridge credential (PR #210): the
#              request is made through LINK's transferAndCall by an approved consumer,
#              the adapter is called with the job's bearer header, the answer lands on
#              chain; a requester revoked before the run costs no bridge call, one revoked
#              during it no transaction, and an answer after EXPIRYTIME still lands.
#              An operator from before request authorization (the fixture
#              LegacyArbiterOperator): what its node answers before the upgrade, then
#              job-template.cjs replacing its jobs under their ids by jobs that ask the
#              keeper, which serve an approved requester and stop an unapproved one before
#              the bridge; and the migration's move of those jobs to this checkout's
#              operator, where they answer again. Needs node (20).
#   JOB_TIMEOUTS_FULL=1   adds the real scale: a bridge call of 660 s, past the old
#              300 s and past the 10 m default, on two nodes side by side (12 minutes):
#              one on the default config, cut at 600 s, one on the template, answered.
#
#   JOB_TIMEOUTS_ONLY=async,health   runs only the named sections (after the common setup):
#              async   one job, two requests at once: with a synchronous bridge call the second
#                      waits for the first; with the template's async bridge task the adapter
#                      answers "pending", the job takes the next request, and each run is resumed
#                      at /v2/resume/<task id> and lands on chain. A synchronous answer to an async
#                      task (a reveal) still lands.
#              health  the health job (chainlink-node/healthJobSpec) against a stand-in keeper: what
#                      the node sends the adapter as `head`, and its rotateChain on chain.
#              deadline  a commit that takes longer than maxTaskDuration, the bridge timeout and
#                      MaxRunDuration: its suspended run is still resumed; and the round's deadline
#                      (a CBOR parameter since 2026-12-24) reaches the adapter, with or without it.
#              All three also run at the end of the default run.
#   JOB_TIMEOUTS_HOSTNET=1   the node uses the host's network and reaches the adapter stand-in, anvil
#              and Postgres on 127.0.0.1. For a host whose firewall drops traffic from Docker's
#              bridge to the host (the default run needs the node to reach host.docker.internal).
#
# Everything is named job-timeouts-<run id> and removed at the end.
# Run: bash installer/tests/job-timeouts.integration.sh
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v docker >/dev/null || { echo "docker is required"; exit 1; }
if [ "$(docker info --format '{{.Architecture}}')" != "x86_64" ] && [ "${JOB_TIMEOUTS_EMULATE:-}" != "1" ]; then
    echo "smartcontract/chainlink:2.23.0 is linux/amd64 only and this daemon is $(docker info --format '{{.Architecture}}'): run this on amd64 (CI does), or emulated with JOB_TIMEOUTS_EMULATE=1"
    exit 1
fi
exec python3 -u - "$ROOT" <<'PY'
import datetime, http.server, json, os, re, secrets, shutil, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

ROOT = sys.argv[1]
REPO = os.path.dirname(ROOT)
TOOL = os.path.join(ROOT, 'util', 'apply-job-timeouts.sh')
JOB_TEMPLATE = open(os.path.join(REPO, 'chainlink-node', 'basicJobSpec')).read()
HEALTH_TEMPLATE = open(os.path.join(REPO, 'chainlink-node', 'healthJobSpec')).read()
CONFIG_TEMPLATE = open(os.path.join(REPO, 'chainlink-node', 'config_template.toml')).read()
IMAGE = 'smartcontract/chainlink:2.23.0'
POSTGRES = 'postgres:16-alpine'
# @verdikta/common's BASE_IMAGE_PINS.foundry, the release the code runner's forge comes from.
FOUNDRY = 'ghcr.io/foundry-rs/foundry@sha256:f00b023f65e3aab6b7f994dd13b9faff1441aba92df60a53850cb644a4b8b3b5'
# An anvil dev account, unlocked by anvil itself: no key is involved.
DEV_ACCOUNT = '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266'
RUN = 'job-timeouts-' + secrets.token_hex(3)
EMAIL = 'it@example.test'
PASSWORD = 'Zz9!Yy8@' + secrets.token_hex(16)
KEYSTORE = 'Qq7#Ww6$' + secrets.token_hex(16)
DB_PASSWORD = secrets.token_hex(16)
# The adapter's service credential, as configure-service-auth.cjs renders it into a job.
EA_TOKEN = secrets.token_hex(32)
FULL = os.environ.get('JOB_TIMEOUTS_FULL') == '1'
EMULATED = os.environ.get('JOB_TIMEOUTS_EMULATE') == '1'
HOSTNET = os.environ.get('JOB_TIMEOUTS_HOSTNET') == '1'
ONLY = {s for s in os.environ.get('JOB_TIMEOUTS_ONLY', '').split(',') if s}
HOST = {}   # HOSTNET: the host ports of anvil ('anvil') and of each node's Postgres and web server
OLD_LIMIT = 300

work = tempfile.mkdtemp(prefix=RUN + '-')
containers = []
passed = failed = 0

def ok(name, cond, detail=''):
    global passed, failed
    if cond:
        passed += 1
        print(f'  ok   {name}' + (f'  ({detail})' if detail else ''))
    else:
        failed += 1
        print(f'  FAIL {name}' + (f'  ({detail})' if detail else ''))

def sh(*args, check=True, timeout=600):
    r = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if check and r.returncode != 0:
        raise RuntimeError(f'{" ".join(args)}: exit {r.returncode}: {r.stderr[-2000:]}')
    return r

def cleanup():
    for c in reversed(containers):
        sh('docker', 'rm', '-f', '-v', c, check=False)
    sh('docker', 'network', 'rm', RUN, check=False)
    shutil.rmtree(work, ignore_errors=True)

# ── A fake External Adapter ──────────────────────────────────────────────────
seen = []
resumes = []   # what the node answered to each resume: {'agg', 'status', 'body'}
HEALTH_PREIMAGE = '0x' + 'ab' * 32
HEALTH_NEW_HEAD = '0x' + 'cd' * 32
def resume_run(url, agg, answer, delay):
    """What the adapter does after answering "pending": the evaluation, then the run's resume."""
    time.sleep(delay)
    req = urllib.request.Request(url, json.dumps({'value': answer}).encode(), {'Content-Type': 'application/json'}, method='PATCH')
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            resumes.append({'agg': agg, 'status': r.status, 'body': r.read().decode()[:300]})
    except urllib.error.HTTPError as e:
        resumes.append({'agg': agg, 'status': e.code, 'body': e.read().decode()[:300]})
    except Exception as e:
        resumes.append({'agg': agg, 'status': 0, 'body': str(e)[:300]})

class FakeEA(http.server.BaseHTTPRequestHandler):
    delay = {}
    during = {}  # aggId -> something done while the adapter is working on that request
    pending = set()  # paths on which a request that carries a responseURL is answered "pending"
    resume_base = {}  # path -> where this stand-in reaches the node (the adapter's EA_CHAINLINK_URL)
    def log_message(self, *a):
        pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length') or 0)) or b'{}')
        agg = body.get('data', {}).get('aggId')
        seen.append({'path': self.path, 'body': body, 'auth': self.headers.get('Authorization'), 'at': time.time()})
        if agg in FakeEA.during:
            FakeEA.during.pop(agg)()
            time.sleep(4)
        answer = {'jobRunID': '1', 'statusCode': 200, 'status': 'success',
                  'data': {'aggregatedScore': [600000, 400000], 'justificationCid': 'QmFakeJustification'}}
        if 'healthKey' in body.get('data', {}):
            answer = {'jobRunID': '1', 'statusCode': 200, 'status': 'success',
                      'data': {'answer': True, 'preimage': HEALTH_PREIMAGE, 'newHead': HEALTH_NEW_HEAD}}
        elif self.path in FakeEA.pending and body.get('responseURL'):
            # The adapter's asynchronous commit (external-adapter/src/services/asyncRuns.js)
            url = body['responseURL']
            if self.path in FakeEA.resume_base:
                url = FakeEA.resume_base[self.path] + url[url.index('/v2/resume/'):]
            threading.Thread(target=resume_run, args=(url, agg, answer, FakeEA.delay.get(self.path, 0)), daemon=True).start()
            answer = {'jobRunID': '1', 'pending': True}
        else:
            time.sleep(FakeEA.delay.get(self.path, 0))
        out = json.dumps(answer).encode()
        try:
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(out)))
            self.end_headers()
            self.wfile.write(out)
        except (BrokenPipeError, ConnectionResetError):
            pass
ea = http.server.ThreadingHTTPServer(('0.0.0.0', 0), FakeEA)
threading.Thread(target=ea.serve_forever, daemon=True).start()
EA_URL = f'http://127.0.0.1:{ea.server_port}' if HOSTNET else f'http://host.docker.internal:{ea.server_port}'

# ── Nodes ────────────────────────────────────────────────────────────────────
def render_config(without_job_pipeline=False, max_run=None, default_timeout=None):
    text = CONFIG_TEMPLATE
    anvil = f'127.0.0.1:{HOST["anvil"]}' if HOSTNET else f'{RUN}-anvil:8545'
    nodes = f'[[EVM.Nodes]]\nName="anvil"\nWSURL="ws://{anvil}"\nHTTPURL="http://{anvil}"\n'
    for k, v in {'<CHAIN_ID>': '31337', '<TIP_CAP_DEFAULT>': '1 gwei', '<FEE_CAP_DEFAULT>': '20 gwei', '<EVM_NODES_BLOCK>': nodes}.items():
        text = text.replace(k, v)
    if without_job_pipeline:
        text = re.sub(r'^\[JobPipeline\]\n(?:^[^\[\n][^\n]*\n)*\n?', '', text, flags=re.M)
    if max_run is not None:
        text = re.sub(r'^MaxRunDuration = .*$', f'MaxRunDuration = "{max_run}"', text, flags=re.M)
    if default_timeout is not None:
        text = re.sub(r'^DefaultTimeout = .*$', f'DefaultTimeout = "{default_timeout}"', text, flags=re.M)
    return text

class Node:
    def __init__(self, name, config):
        self.name = f'{RUN}-{name}'
        self.dir = os.path.join(work, name)
        os.makedirs(self.dir)
        os.chmod(self.dir, 0o777)
        self.pg = self.name + '-pg'
        self.config_path = os.path.join(self.dir, 'config.toml')
        self.api_path = os.path.join(self.dir, '.api')
        open(self.api_path, 'w').write(f'{EMAIL}\n{PASSWORD}\n')
        containers.append(self.pg)
        sh('docker', 'run', '-d', '--name', self.pg, '--network', RUN, *(('-p', '127.0.0.1::5432') if HOSTNET else ()),
           '-e', f'POSTGRES_PASSWORD={DB_PASSWORD}', POSTGRES)
        db = f'{self.pg}:5432'
        if HOSTNET:
            # the node shares the host's network: its own web port, and Postgres on a published one
            with __import__('socket').socket() as s:
                s.bind(('127.0.0.1', 0))
                self.port = s.getsockname()[1]
            db = '127.0.0.1:' + sh('docker', 'port', self.pg, '5432/tcp').stdout.strip().split('\n')[0].rsplit(':', 1)[1]
            config = config.replace('[WebServer]\n', f'[WebServer]\nHTTPPort={self.port}\n', 1)
            config = re.sub(r'^BridgeResponseURL=.*$', f'BridgeResponseURL="http://127.0.0.1:{self.port}"', config, flags=re.M)
        open(self.config_path, 'w').write(config)
        open(os.path.join(self.dir, 'secrets.toml'), 'w').write(
            f"[Database]\nURL = 'postgresql://postgres:{DB_PASSWORD}@{db}/postgres?sslmode=disable'\n"
            f"[Password]\nKeystore = '{KEYSTORE}'\n")
        for f in os.listdir(self.dir):
            os.chmod(os.path.join(self.dir, f), 0o644)
        # Over TCP: the image's first, init-only server listens on the socket alone.
        for _ in range(60):
            if sh('docker', 'exec', self.pg, 'pg_isready', '-h', '127.0.0.1', '-U', 'postgres', check=False).returncode == 0:
                break
            time.sleep(1)
        containers.append(self.name)
        self.create()
        self.jar = None
        _, keys = self.api('GET', '/v2/keys/evm')
        self.key = next(k['attributes']['address'] for k in keys['data'] if str(k['attributes'].get('evmChainID')) == '31337')
        cast('rpc', '--rpc-url', 'http://localhost:8545', 'anvil_setBalance', self.key, '0x56BC75E2D63100000')
        authorize_sender(self.key)

    def create(self):
        net = ('--network', 'host') if HOSTNET else ('--network', RUN, '--add-host=host.docker.internal:host-gateway', '-p', '127.0.0.1::6688')
        sh('docker', 'run', '-d', '--platform', 'linux/amd64', '--name', self.name, *net, '-v', f'{self.dir}:/chainlink', IMAGE,
           'node', '-config', '/chainlink/config.toml', '-secrets', '/chainlink/secrets.toml', 'start', '-a', '/chainlink/.api')
        self.wait()

    def wait(self):
        self.url = f'http://127.0.0.1:{self.port}' if HOSTNET else 'http://' + sh('docker', 'port', self.name, '6688/tcp').stdout.strip().split('\n')[0]
        for _ in range(900 if EMULATED else 180):
            try:
                self.login()
                return
            except Exception:
                time.sleep(1)
        print(sh('docker', 'logs', '--tail', '60', self.name, check=False).stderr[-4000:])
        raise RuntimeError(f'{self.name} did not come up')

    def restart(self):
        sh('docker', 'restart', self.name)
        self.wait()

    def login(self):
        req = urllib.request.Request(self.url + '/sessions', json.dumps({'email': EMAIL, 'password': PASSWORD}).encode(), {'Content-Type': 'application/json'})
        with urllib.request.urlopen(req, timeout=5) as r:
            self.cookie = r.headers.get('Set-Cookie').split(';')[0]

    def api(self, method, path, body=None, timeout=30):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.url + path, data, {'Content-Type': 'application/json', 'Cookie': self.cookie}, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.status, json.loads(r.read() or b'{}')
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read() or b'{}')

    def effective(self, key='MaxRunDuration'):
        _, d = self.api('GET', '/v2/config')
        text = d['data']['attributes']['config']
        m = re.search(r'^\[JobPipeline\]\n(?:[^\[\n][^\n]*\n)*?%s = \'([^\']*)\'' % key, text, re.M)
        return m.group(1) if m else None

    def tool(self, *args):
        env = {**os.environ, 'VERDIKTA_CHAINLINK_URL': self.url, 'VERDIKTA_CHAINLINK_API_FILE': self.api_path,
               'VERDIKTA_JOB_BACKUP_DIR': os.path.join(self.dir, 'job-backups')}
        r = subprocess.run([TOOL, *args], capture_output=True, text=True, env=env, timeout=300)
        return r.returncode, r.stdout + r.stderr

    def job_by_ext(self, ext):
        _, d = self.api('GET', '/v2/jobs?size=1000')
        return next((j for j in d['data'] if j['attributes']['externalJobID'] == ext), None)

    def add_bridge(self, name, url):
        code, d = self.api('POST', '/v2/bridge_types', {'name': name, 'url': url, 'confirmations': 0, 'minimumContractPayment': '0'})
        if code >= 300:
            raise RuntimeError(f'bridge: {code} {d}')

    def add_job(self, toml):
        code, d = self.api('POST', '/v2/jobs', {'toml': toml})
        if code >= 300:
            raise RuntimeError(f'job: {code} {d}\n{toml}')
        return d['data']

    def runs(self, job_id):
        _, d = self.api('GET', f'/v2/jobs/{job_id}/runs?size=20')
        return d.get('data', [])

    def wait_run(self, job_id, before, seconds):
        """A run that started after `before` and has finished its bridge task, or None."""
        until = time.time() + seconds
        while time.time() < until:
            for run in self.runs(job_id):
                if run['id'] in before:
                    continue
                a = run['attributes']
                if a.get('finishedAt'):
                    return run
                fetch = next((t for t in a.get('taskRuns', []) if t.get('dotId') == 'fetch'), None)
                if fetch and fetch.get('finishedAt'):
                    return run
            time.sleep(1)
        return None

def stamp(text):
    return datetime.datetime.fromisoformat(re.sub(r'(\.\d{6})\d*', r'\1', text).replace('Z', '+00:00')).timestamp()

def fetch_of(run):
    return next(t for t in run['attributes']['taskRuns'] if t['dotId'] == 'fetch')

def run_seconds(run):
    t = fetch_of(run)
    return stamp(t['finishedAt']) - stamp(t['createdAt'])

def webhook_toml(name, max_task, bridge_timeout, path):
    return f'''type = "webhook"
schemaVersion = 1
name = "{name}"
maxTaskDuration = "{max_task}"
observationSource = """
fetch [type="bridge" name="{path}" timeout="{bridge_timeout}" requestData="{{\\\\"data\\\\": {{}}}}"];
"""
'''

def run_webhook(node, job, seconds):
    before = {r['id'] for r in node.runs(job['id'])}
    # The answer comes when the run ends, so the POST is not waited on; the run is read from the list.
    threading.Thread(target=lambda: node.api('POST', f"/v2/jobs/{job['attributes']['externalJobID']}/runs", {}, timeout=seconds + 30), daemon=True).start()
    return node.wait_run(job['id'], before, seconds)

def render_job(node, i, contract, max_task='840s', bridge='840s'):
    text = JOB_TEMPLATE
    text = text.replace('{JOB_NAME}', f'Verdikta AI Arbiter {i}').replace('{FROM_ADDRESS}', node.key).replace('{CONTRACT_ADDRESS}', contract).replace('<CHAIN_ID>', '31337')
    if '{EA_API_TOKEN}' not in text:
        raise RuntimeError('the job template has no {EA_API_TOKEN} placeholder')
    text = text.replace('{EA_API_TOKEN}', EA_TOKEN)
    text = re.sub(r'^maxTaskDuration = "[^"]*"', f'maxTaskDuration = "{max_task}"', text, flags=re.M)
    return re.sub(r'timeout="[^"]*"', f'timeout="{bridge}"', text)

def cast(*args):
    return sh('docker', 'exec', f'{RUN}-anvil', 'cast', *args).stdout.strip()

def send(*args, refused=False):
    # The options first: `--create` takes everything after it as the constructor's.
    r = sh('docker', 'exec', f'{RUN}-anvil', 'cast', 'send', '--rpc-url', 'http://localhost:8545', '--unlocked', '--from', DEV_ACCOUNT, '--json', *args, check=not refused)
    if refused:
        return r.returncode != 0
    return json.loads(r.stdout.strip())

def call(to, signature, *args):
    return cast('call', '--rpc-url', 'http://localhost:8545', to, signature, *args)

# ── The operator of this checkout, and the Foundry suite's stand-ins around it ────────
OUT = os.path.join(work, 'out')
def build_contracts():
    """forge build, in the pinned image, of arbiter-operator/contracts and the suite's stand-ins.
    The checkout is mounted read-only: the artifacts and the cache stay in the container."""
    name = f'{RUN}-forge'
    containers.append(name)
    sh('docker', 'run', '--name', name, '-v', f'{REPO}:/repo:ro', '-w', '/repo', '--entrypoint', 'forge', FOUNDRY,
       'build', '--out', '/tmp/out', '--cache-path', '/tmp/cache', timeout=1500)
    sh('docker', 'cp', f'{name}:/tmp/out', OUT)

def bytecode(source, name):
    return json.load(open(os.path.join(OUT, source, name + '.json')))['bytecode']['object']

def deploy(source, name, constructor=None, *args):
    code = bytecode(source, name)
    if constructor:
        code += cast('abi-encode', constructor, *args)[2:]
    path = os.path.join(work, 'code.hex')
    open(path, 'w').write(code)
    # A contract's bytecode is long for an argument list: it goes in as a file.
    sh('docker', 'cp', path, f'{RUN}-anvil:/tmp/code.hex')
    r = sh('docker', 'exec', f'{RUN}-anvil', 'sh', '-c',
           f'cast send --rpc-url http://localhost:8545 --unlocked --from {DEV_ACCOUNT} --json --create "$(cat /tmp/code.hex)"')
    # EIP-55: a job's contractAddress must carry the checksum.
    return cast('to-check-sum-address', json.loads(r.stdout)['contractAddress'])

CHAIN = {'senders': [], 'nonce': 0}
def deploy_operator():
    """LINK, the operator, a keeper that approves the consumer, and the consumer that asks."""
    CHAIN['link'] = deploy('StandIns.sol', 'LinkTokenStandIn')
    CHAIN['operator'] = deploy('ArbiterOperator.sol', 'ArbiterOperator', 'constructor(address)', CHAIN['link'])
    CHAIN['keeper'] = deploy('StandIns.sol', 'ReputationKeeperStandIn')
    CHAIN['consumer'] = deploy('StandIns.sol', 'ConsumerStandIn', 'constructor(address)', CHAIN['link'])
    approve(True)
    send(CHAIN['operator'], 'addReputationKeeper(address)', CHAIN['keeper'])
    return CHAIN['operator']

def approve(yes):
    send(CHAIN['keeper'], 'setApproved(address,bool)', CHAIN['consumer'], 'true' if yes else 'false')

def authorize_sender(key):
    CHAIN['senders'].append(key)
    send(CHAIN['operator'], 'setAuthorizedSenders(address[])', '[' + ','.join(CHAIN['senders']) + ']')

def fulfillments():
    return int(call(CHAIN['consumer'], 'fulfillments()(uint256)').split()[0])

def wait_fulfillments(count, seconds=60):
    until = time.time() + seconds
    while time.time() < until and fulfillments() < count:
        time.sleep(1)
    return fulfillments()

def cbor_text(s):
    b = s.encode()
    if len(b) < 24:
        return bytes([0x60 + len(b)]) + b
    assert len(b) < 256
    return bytes([0x78, len(b)]) + b

def emit_request(contract, ext, agg='agg1', refused=False, deadline=None, extra=None):
    """A real request: the consumer pays through LINK's transferAndCall, and the operator admits it
    (or, refused=True, is expected to revert) and logs OracleRequest for the job named by ext.
    deadline: the round's deadline (unix seconds) as the v2 aggregator sends it since 2026-12-24, the
    last CBOR parameter, a 4-byte unsigned integer."""
    spec_id = '0x' + ext.replace('-', '').encode().hex()
    tail = b'' if deadline is None else cbor_text('deadline') + bytes([0x1a]) + int(deadline).to_bytes(4, 'big')
    for k, v in (extra or {}).items():
        if v is not None:
            tail += cbor_text(k) + cbor_text(v)
    cbor = (cbor_text('cid') + cbor_text('QmIntegration') + cbor_text('aggId') + cbor_text(agg) + tail).hex()
    CHAIN['nonce'] += 1
    args = (CHAIN['consumer'], 'request(address,uint256,bytes32,uint256,bytes)', contract, '0', spec_id, str(CHAIN['nonce']), '0x' + cbor)
    if refused:
        return send(*args, refused=True)
    receipt = send(*args)
    if receipt.get('status') != '0x1' or not receipt.get('logs'):
        raise RuntimeError(f'the OracleRequest log was not emitted: {receipt}')

def answers(path, agg):
    return [e for e in seen if e['path'] == path and e['body'].get('data', {}).get('aggId') == agg]

def wait_answer(path, agg, seconds=180):
    until = time.time() + seconds
    while time.time() < until and not answers(path, agg):
        time.sleep(1)
    return bool(answers(path, agg))

def answered_twice_after_replace(node, path, contract, ext, agg):
    """A request the old job answered, then the job replaced: does the new one answer it again?"""
    emit_request(contract, ext, agg)
    ok(f'{agg}: the old job answers the request', wait_answer(path, agg))
    rc, out = node.tool('--apply')
    ok(f'{agg}: --apply', rc == 0, f'rc={rc}: {out[-300:]}')
    # Longer than the log broadcaster's backfill (10 blocks) and the template's 20 s head sampling.
    time.sleep(60)
    return len(answers(path, agg))

# ── job-template.cjs on a live node, with an install's own files beside it ───
JOB_TEMPLATE_TOOL = os.path.join(ROOT, 'util', 'job-template.cjs')
INSTALL = os.path.join(work, 'install')
def write_install(operator, job_ids):
    """What the tool reads of an install: the operator and jobs, the network, the adapter's credential, the template."""
    for d in ('installer', 'external-adapter', 'chainlink-node'):
        os.makedirs(os.path.join(INSTALL, d), exist_ok=True)
    lines = [f'OPERATOR_ADDR="{operator}"', f'AGGREGATOR_ADDRESS="{CHAIN["consumer"]}"']
    lines += [f'JOB_ID_{i + 1}_NO_HYPHENS="{ext.replace("-", "")}"' for i, ext in enumerate(job_ids)]
    open(os.path.join(INSTALL, 'installer', '.contracts'), 'w').write('\n'.join(lines) + '\n')
    open(os.path.join(INSTALL, 'installer', '.env'), 'w').write('DEPLOYMENT_NETWORK="base_sepolia"\n')
    open(os.path.join(INSTALL, 'external-adapter', '.env'), 'w').write(f'EA_API_TOKEN={EA_TOKEN}\n')
    open(os.path.join(INSTALL, 'chainlink-node', 'basicJobSpec'), 'w').write(JOB_TEMPLATE)

def job_template(node, mode, *args):
    """The real tool against the real node. The operator's description is given: the tool reads it
    on Base only, and this chain is anvil's (the read itself: job-template.test.cjs and a real keeper)."""
    env = {**os.environ, 'VERDIKTA_CHAINLINK_URL': node.url, 'VERDIKTA_CHAINLINK_API_FILE': node.api_path,
           'VERDIKTA_OPERATOR_MODE_JSON': json.dumps(mode), 'VERDIKTA_JOB_BACKUP_DIR': os.path.join(node.dir, 'replaced')}
    r = subprocess.run(['node', JOB_TEMPLATE_TOOL, *args, '--install-dir', INSTALL], capture_output=True, text=True, env=env, timeout=300)
    return r.returncode, r.stdout + r.stderr

def old_job(node, i, contract):
    """A job as nodes ran it before service authentication and request authorization: no header, no gate."""
    text = render_job(node, i, contract)
    text = re.sub(r'\n    authorize_data \[.*?\n    authorize \[[^\n]*\n', '\n', text, flags=re.S)
    text = re.sub(r'\n    reauthorize_call \[.*?\n    reauthorize \[[^\n]*\n', '\n', text, flags=re.S)
    text = re.sub(r'\n\s*headers="[^\n]*', '', text)
    text = text.replace('decode_log -> authorize_data -> authorize_call -> authorize_result -> authorize -> decode_cbor', 'decode_log -> decode_cbor')
    text = text.replace('encode_tx -> reauthorize_call -> reauthorize_result -> reauthorize -> submit_tx', 'encode_tx -> submit_tx')
    if 'authorize' in text or 'Authorization' in text:
        raise RuntimeError('the old job still holds a gate or a header: the template changed, look at old_job again')
    return text

# ── The run ──────────────────────────────────────────────────────────────────
def main():
    sh('docker', 'network', 'create', RUN)
    sh('docker', 'pull', '--platform', 'linux/amd64', IMAGE, timeout=900)
    containers.append(f'{RUN}-anvil')
    sh('docker', 'run', '-d', '--name', f'{RUN}-anvil', '--network', RUN, *(('-p', '127.0.0.1::8545') if HOSTNET else ()),
       '--entrypoint', 'anvil', FOUNDRY, '--host', '0.0.0.0', '--block-time', '1', '--chain-id', '31337', timeout=600)
    if HOSTNET:
        HOST['anvil'] = sh('docker', 'port', f'{RUN}-anvil', '8545/tcp').stdout.strip().split('\n')[0].rsplit(':', 1)[1]
    for _ in range(60):
        if sh('docker', 'exec', f'{RUN}-anvil', 'cast', 'block-number', '--rpc-url', 'http://localhost:8545', check=False).returncode == 0:
            break
        time.sleep(1)
    build_contracts()
    contract = deploy_operator()
    print(f'operator at {contract}, LINK {CHAIN["link"]}, keeper {CHAIN["keeper"]}, consumer {CHAIN["consumer"]}')
    ok('the operator reports request-authorization v1', call(contract, 'requestAuthorizationVersion()(uint256)').split()[0] == '1')

    if ONLY:
        n = Node('n', render_config())
        n.add_bridge('verdikta-ai', EA_URL + '/n')
        if 'async' in ONLY:
            async_section(n, '/n', contract)
        if 'health' in ONLY:
            health_section(n, '/n')
        if 'deadline' in ONLY:
            deadline_section(contract)
        return

    print('\n== the 10 m default, and a config change at a restart ==')
    a = Node('a', render_config(without_job_pipeline=True))
    ok('no [JobPipeline]: the node runs 10 m', a.effective() == '10m0s', a.effective())
    rc, out = a.tool('--check')
    ok('--check reads it and says below', rc == 1 and '10m0s' in out, f'rc={rc}')
    rc, out = a.tool('--config', a.config_path)
    ok('--config sets it', rc == 0, f'rc={rc}')
    ok('the running node has not changed', a.effective() == '10m0s', a.effective())
    a.restart()
    ok('after a restart it runs 15 m', a.effective() == '15m0s', a.effective())
    rc, out = a.tool('--check')
    ok('--check: nothing stale, no job yet', rc == 0, f'rc={rc}: {out[-300:]}')

    print('\n== the template renders and a stale job is replaced with its id ==')
    a.add_bridge('verdikta-ai', EA_URL + '/a')
    stale = a.add_job(render_job(a, 1, contract, '300s', '300s'))
    fresh = a.add_job(render_job(a, 2, contract))
    ext = stale['attributes']['externalJobID']
    dag_before = stale['attributes']['pipelineSpec']['dotDagSource']
    ok('the job stores what it was created with', stale['attributes']['maxTaskDuration'] == '5m0s', stale['attributes']['maxTaskDuration'])
    ok('the template job stores 840 s', fresh['attributes']['maxTaskDuration'] == '14m0s' and 'timeout="840s"' in fresh['attributes']['pipelineSpec']['dotDagSource'], fresh['attributes']['maxTaskDuration'])
    a.restart()
    again = a.job_by_ext(ext)
    ok('a restart does not reach a job', again['attributes']['maxTaskDuration'] == '5m0s', again['attributes']['maxTaskDuration'])
    rc, out = a.tool('--check')
    ok('--check: the stale job, named', rc == 1 and 'Verdikta AI Arbiter 1' in out and '5m0s' in out, f'rc={rc}')
    ok('--check: not the fresh one', 'Verdikta AI Arbiter 2' not in out)
    # A request answered just before the replace, with another job on the same contract. A replaced
    # job answers it again (run 41600157805 measured 2): the row's consumed logs go with the delete, and
    # the log broadcaster still holds the log. It costs that node an evaluation and a reverted commit.
    count = answered_twice_after_replace(a, '/a', contract, ext, 'beforeA')
    print(f'  measured: {count} answer(s) to the old request after a replace, with a second job on the contract')
    ok('it answered at least once, and not more than twice', 1 <= count <= 2, f'{count} answer(s)')
    after = a.job_by_ext(ext)
    ok('the id is kept', after is not None)
    ok('840 s on the job', after['attributes']['maxTaskDuration'] in ('840s', '14m0s'), after['attributes']['maxTaskDuration'])
    dag = after['attributes']['pipelineSpec']['dotDagSource']
    ok('840 s on the bridge', 'timeout="840s"' in dag)
    ok('the rest of the DAG, byte for byte', dag == re.sub(r'timeout="300s"', 'timeout="840s"', dag_before))
    for key in ('name', 'type', 'schemaVersion', 'directRequestSpec'):
        was, now = stale['attributes'][key], after['attributes'][key]
        if key == 'directRequestSpec':
            was = {k: v for k, v in was.items() if k not in ('createdAt', 'updatedAt', 'initiator')}
            now = {k: v for k, v in now.items() if k not in ('createdAt', 'updatedAt', 'initiator')}
        ok(f'{key} is kept', was == now, f'{was} -> {now}' if was != now else '')
    rc, out = a.tool('--check')
    ok('--check after --apply', rc == 0, f'rc={rc}: {out[-300:]}')

    print('\n== the replaced job answers a real OracleRequest under its id ==')
    emit_request(contract, ext, 'afterA')
    ok('the log reached the bridge', wait_answer('/a', 'afterA'))
    if answers('/a', 'afterA'):
        body = answers('/a', 'afterA')[0]['body']
        ok('the job\'s request, through the replaced job', body.get('data', {}).get('cid') == 'QmIntegration', json.dumps(body)[:200])
        ok('the id it reports is the one kept', body.get('id') == '0x' + ext.replace('-', ''), body.get('id'))

    print('\n== admission: the credential, the answer on chain, and the two gates ==')
    gate_ext = fresh['attributes']['externalJobID']
    had = fulfillments()
    emit_request(contract, gate_ext, 'gateOpen')
    ok('an approved request reaches the bridge', wait_answer('/a', 'gateOpen'))
    if answers('/a', 'gateOpen'):
        sent = answers('/a', 'gateOpen')[0]['auth']
        ok('with the job\'s bearer credential', sent == f'Bearer {EA_TOKEN}',
           '' if sent == f'Bearer {EA_TOKEN}' else 'the Authorization header ' + ('differs' if sent else 'is absent'))
    ok('and its answer lands on chain', wait_fulfillments(had + 1) >= had + 1, f'fulfillments {had} -> {fulfillments()}')
    ok('the consumer holds the scores and the CID', call(CHAIN['consumer'], 'lastCid()(string)').strip('"') == 'QmFakeJustification'
       and '600000' in call(CHAIN['consumer'], 'lastScores()(uint256[])'), call(CHAIN['consumer'], 'lastCid()(string)'))

    approve(False)
    ok('a requester no keeper approves is refused on chain: no log, no job run', emit_request(contract, gate_ext, 'gateShut', refused=True))
    approve(True)
    emit_request(contract, gate_ext, 'gateRevoked')
    approve(False)  # in the next block, before the job's run starts
    ok('revoked between the request and the run: the bridge is not called', not wait_answer('/a', 'gateRevoked', 45))
    approve(True)

    had = fulfillments()
    FakeEA.during['gateMidway'] = lambda: approve(False)
    emit_request(contract, gate_ext, 'gateMidway')
    ok('revoked while the adapter works: the bridge was called', wait_answer('/a', 'gateMidway'))
    time.sleep(20)
    ok('and no answer was sent', fulfillments() == had, f'fulfillments {had} -> {fulfillments()}')
    approve(True)

    # EXPIRYTIME (5 minutes) is when the requester may cancel, not a deadline for the answer:
    # a claim runs up to 780 s. The chain's clock passes it while the adapter works.
    had = fulfillments()
    FakeEA.during['gateLate'] = lambda: cast('rpc', '--rpc-url', 'http://localhost:8545', 'evm_increaseTime', '0x136')
    emit_request(contract, gate_ext, 'gateLate')
    ok('an answer after EXPIRYTIME: the bridge was called', wait_answer('/a', 'gateLate'))
    ok('and it lands on chain', wait_fulfillments(had + 1) >= had + 1, f'fulfillments {had} -> {fulfillments()}')

    print('\n== this release\'s template on live jobs: nothing to do where the jobs are already it ==')
    if shutil.which('node') is None:
        raise RuntimeError('node is required for job-template.cjs')
    write_install(contract, [ext, gate_ext])
    V1 = {'mode': 'v1'}
    rc, out = job_template(a, V1, 'check')
    # Job 2 was created from the template as configure-node.sh creates it, job 1 was replaced by
    # apply-job-timeouts.sh: both must read as this release's, or every upgrade would replace every job.
    ok('a job created from the template and one replaced for its timeouts are this release\'s', rc == 0 and 'All 2 job(s)' in out, f'rc={rc}: {out[-400:]}')
    rc, out = job_template(a, V1, 'apply')
    ok('and apply replaces nothing', rc == 0 and 'Nothing to replace' in out, f'rc={rc}: {out[-300:]}')

    print('\n== an operator from before request authorization: its node before the upgrade ==')
    legacy = deploy('LegacyArbiterOperator.sol', 'LegacyArbiterOperator', 'constructor(address)', CHAIN['link'])
    l = Node('l', render_config())
    send(legacy, 'setAuthorizedSenders(address[])', '[' + l.key + ']')
    l.add_bridge('verdikta-ai', EA_URL + '/l')
    first = l.add_job(old_job(l, 1, legacy))
    second = l.add_job(old_job(l, 2, legacy))
    lext, lext2 = first['attributes']['externalJobID'], second['attributes']['externalJobID']
    ok('the legacy operator has no request authorization', sh('docker', 'exec', f'{RUN}-anvil', 'cast', 'call', '--rpc-url', 'http://localhost:8545',
       legacy, 'requestAuthorizationVersion()(uint256)', check=False).returncode != 0)
    approve(False)
    emit_request(legacy, lext, 'legacyOpen')   # no revert: this contract admits anyone
    ok('before: a requester no keeper approves is admitted on chain and reaches the adapter', wait_answer('/l', 'legacyOpen'))
    if answers('/l', 'legacyOpen'):
        ok('before: with no credential', answers('/l', 'legacyOpen')[0]['auth'] is None)
    approve(True)

    print('\n== the upgrade\'s in-place update: the same job ids, now asking the keeper ==')
    write_install(legacy, [lext, lext2])
    LEGACY = {'mode': 'legacy', 'keeper': CHAIN['keeper']}
    rc, out = job_template(l, LEGACY, 'check')
    ok('check: both jobs are stale, named, for the missing credential', rc == 1 and 'Verdikta AI Arbiter 1' in out and 'Verdikta AI Arbiter 2' in out
       and 'sends no service credential' in out, f'rc={rc}: {out[-400:]}')
    rc, out = job_template(l, LEGACY, 'apply')
    ok('apply: both replaced', rc == 0 and 'Replaced 2 job(s)' in out, f'rc={rc}: {out[-400:]}')
    ok('no line of the tool holds the credential', EA_TOKEN not in out)
    rc, out = job_template(l, LEGACY, 'check')
    ok('check after apply: what the node holds is what the tool expects, byte for byte', rc == 0 and 'All 2 job(s)' in out, f'rc={rc}: {out[-400:]}')
    after = l.job_by_ext(lext)
    ok('the job id is kept', after is not None and l.job_by_ext(lext2) is not None)
    if after is not None:
        dag = after['attributes']['pipelineSpec']['dotDagSource']
        ok('it listens on the same contract', after['attributes']['directRequestSpec']['contractAddress'].lower() == legacy.lower())
        ok('its two reads go to the keeper', dag.count(f'contract="{CHAIN["keeper"]}"') == 2 and 'isContractApproved(address contractAddress)' in dag)
        ok('and its transaction still goes to the operator', f'to="{legacy}"' in dag)
    saved = os.path.join(l.dir, 'replaced')
    ok('the old specs are kept, 0600', os.path.isdir(saved) and len(os.listdir(saved)) == 2
       and all(os.stat(os.path.join(saved, f)).st_mode & 0o777 == 0o600 for f in os.listdir(saved)))

    had = fulfillments()
    emit_request(legacy, lext, 'legacyApproved')
    ok('an approved requester reaches the bridge', wait_answer('/l', 'legacyApproved'))
    if answers('/l', 'legacyApproved'):
        ok('with the job\'s bearer credential', answers('/l', 'legacyApproved')[0]['auth'] == f'Bearer {EA_TOKEN}')
    ok('and its answer lands on chain, through the legacy operator', wait_fulfillments(had + 1) >= had + 1, f'fulfillments {had} -> {fulfillments()}')
    approve(False)
    emit_request(legacy, lext, 'legacyShut')   # still admitted on chain: the contract has not changed
    ok('an unapproved requester is still admitted on chain, and the job stops before the bridge', not wait_answer('/l', 'legacyShut', 45))
    approve(True)
    had = fulfillments()
    FakeEA.during['legacyMidway'] = lambda: approve(False)
    emit_request(legacy, lext2, 'legacyMidway')
    ok('revoked while the adapter works: the bridge was called', wait_answer('/l', 'legacyMidway'))
    time.sleep(20)
    ok('and no answer was sent', fulfillments() == had, f'fulfillments {had} -> {fulfillments()}')
    approve(True)

    print('\n== the migration\'s move: the same jobs on this checkout\'s operator ==')
    write_install(contract, [lext, lext2])
    rc, out = job_template(l, V1, 'apply')
    ok('without --move-to-operator nothing is moved', rc == 1 and 'only by the operator migration' in out
       and l.job_by_ext(lext)['attributes']['directRequestSpec']['contractAddress'].lower() == legacy.lower(), f'rc={rc}: {out[-300:]}')
    rc, out = job_template(l, V1, 'apply', '--move-to-operator')
    ok('with it both jobs move', rc == 0 and 'Replaced 2 job(s)' in out, f'rc={rc}: {out[-400:]}')
    moved = l.job_by_ext(lext)
    ok('under the same job id, on the new operator', moved is not None and moved['attributes']['directRequestSpec']['contractAddress'].lower() == contract.lower())
    rc, out = job_template(l, V1, 'check')
    ok('check after the move', rc == 0 and 'All 2 job(s)' in out, f'rc={rc}: {out[-300:]}')
    had = fulfillments()
    emit_request(contract, lext, 'movedOpen')
    ok('a request to the new operator reaches the bridge through the moved job', wait_answer('/l', 'movedOpen'))
    ok('and its answer lands on chain', wait_fulfillments(had + 1) >= had + 1, f'fulfillments {had} -> {fulfillments()}')
    approve(False)
    ok('and the new operator refuses an unapproved requester on chain', emit_request(contract, lext, 'movedShut', refused=True))
    approve(True)

    print('\n== each limit cuts a run, at a scale of seconds ==')
    b = Node('b', render_config(max_run='15s', default_timeout='2s'))
    b.add_bridge('slow', EA_URL + '/slow')
    FakeEA.delay['/slow'] = 25
    roomy = b.add_job(webhook_toml('roomy', '90s', '90s', 'slow'))
    run = run_webhook(b, roomy, 60)
    ok('MaxRunDuration 15 s cuts a 25 s call, whatever the job says', run is not None and fetch_of(run).get('error') and 13 <= run_seconds(run) <= 20,
       f"{run and run_seconds(run):.1f}s: {run and fetch_of(run).get('error')}" if run else 'no run')
    text = open(b.config_path).read()
    open(b.config_path, 'w').write(re.sub(r'^MaxRunDuration = .*$', 'MaxRunDuration = "60s"', text, flags=re.M))
    ok('a file change does not reach a running node', b.effective() == '15s', b.effective())
    b.restart()
    ok('a restart does', b.effective() == '1m0s', b.effective())
    run = run_webhook(b, roomy, 60)
    ok('the same job now answers at 25 s: DefaultTimeout 2 s does not cap a bridge with a timeout', run is not None and not fetch_of(run).get('error') and 23 <= run_seconds(run) <= 30,
       f"{run and run_seconds(run):.1f}s: {run and fetch_of(run).get('error')}" if run else 'no run')
    short_job = b.add_job(webhook_toml('short-job', '8s', '90s', 'slow'))
    run = run_webhook(b, short_job, 60)
    ok('maxTaskDuration cuts it', run is not None and fetch_of(run).get('error') and 6 <= run_seconds(run) <= 12,
       f"{run and run_seconds(run):.1f}s" if run else 'no run')
    short_bridge = b.add_job(webhook_toml('short-bridge', '90s', '8s', 'slow'))
    run = run_webhook(b, short_bridge, 60)
    ok('the bridge timeout cuts it', run is not None and fetch_of(run).get('error') and 6 <= run_seconds(run) <= 12,
       f"{run and run_seconds(run):.1f}s" if run else 'no run')

    print('\n== a job alone on its contract: the replace drops the subscription and makes it again ==')
    b.add_bridge('verdikta-ai', EA_URL + '/b')
    only = b.add_job(render_job(b, 1, contract, '300s', '300s'))
    only_ext = only['attributes']['externalJobID']
    count = answered_twice_after_replace(b, '/b', contract, only_ext, 'beforeB')
    print(f'  measured: {count} answer(s) to the old request after a replace, on a job alone on its contract')
    ok('it answered at least once, and not more than twice', 1 <= count <= 2, f'{count} answer(s)')
    emit_request(contract, only_ext, 'afterB')
    ok('and it answers a new request', wait_answer('/b', 'afterB'))

    if FULL:
        print('\n== the real scale: a 660 s bridge call, on the default config and on the template ==')
        c = Node('c', render_config(without_job_pipeline=True))
        d = Node('d', render_config())
        FakeEA.delay['/full'] = 660
        ok('the default config runs 10 m', c.effective() == '10m0s', c.effective())
        ok('the template runs 15 m', d.effective() == '15m0s', d.effective())
        jobs = {}
        for node in (c, d):
            node.add_bridge('verdikta-ai', EA_URL + '/full')
            jobs[node] = node.add_job(render_job(node, 1, contract))
        before = {node: {r['id'] for r in node.runs(jobs[node]['id'])} for node in (c, d)}
        emit_request(contract, jobs[c]['attributes']['externalJobID'])
        emit_request(contract, jobs[d]['attributes']['externalJobID'])
        started = time.time()
        results = {}
        threads = [threading.Thread(target=lambda n=n: results.__setitem__(n, n.wait_run(jobs[n]['id'], before[n], 800))) for n in (c, d)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        print(f'  ({time.time() - started:.0f}s of waiting)')
        rc_run, rd_run = results[c], results[d]
        ok('default config: the 840 s job is cut at 600 s', rc_run is not None and fetch_of(rc_run).get('error') and 590 <= run_seconds(rc_run) <= 615,
           f"{run_seconds(rc_run):.0f}s: {fetch_of(rc_run).get('error')}" if rc_run else 'no run')
        ok('template: the 840 s job answers at 660 s, past the old 300 s and the 10 m default', rd_run is not None and not fetch_of(rd_run).get('error') and 655 <= run_seconds(rd_run) <= 680,
           f"{run_seconds(rd_run):.0f}s: {fetch_of(rd_run).get('error')}" if rd_run else 'no run')

    # the last two sections of the default run; JOB_TIMEOUTS_ONLY runs them alone
    async_section(a, '/a', contract)
    health_section(a, '/a')
    deadline_section(contract)

def at(path, agg):
    return answers(path, agg)[0]['at']

def async_section(node, path, contract):
    """One job, two requests at once (review 2026-12-01). A direct-request job handles one log at a
    time and waits for its pipeline, so a synchronous bridge call makes the job deaf for as long as
    an evaluation runs: a reveal for another round waits behind it. The template's bridge task is
    async: the adapter answers a commit "pending", the run is suspended, the job goes on, and the
    adapter resumes the run when the evaluation is done."""
    print('\n== one job, two requests at once: synchronous, then the template\'s async bridge task ==')
    WORK = 20
    FakeEA.delay[path] = WORK
    if not HOSTNET:
        FakeEA.resume_base[path] = node.url        # the node's own address is not this host's
    ok('the template\'s bridge task is async', 'async="true"' in JOB_TEMPLATE)
    ok('the config template gives the node its resume address', re.search(r'^BridgeResponseURL=', CONFIG_TEMPLATE, re.M) is not None)

    sync = node.add_job(render_job(node, 21, contract).replace('async="true"', ''))
    ext = sync['attributes']['externalJobID']
    had = fulfillments()
    emit_request(contract, ext, 'sync1')
    emit_request(contract, ext, 'sync2')
    ok('synchronous: both requests reach the adapter', wait_answer(path, 'sync1', 120) and wait_answer(path, 'sync2', 120))
    if answers(path, 'sync1') and answers(path, 'sync2'):
        gap = at(path, 'sync2') - at(path, 'sync1')
        print(f'  measured: synchronous, the second request reached the adapter {gap:.1f} s after the first (the work takes {WORK} s)')
        ok('synchronous: the second waits for the first', gap >= WORK - 2, f'{gap:.1f} s')
        ok('synchronous: no resume address is sent', 'responseURL' not in answers(path, 'sync1')[0]['body'])
    ok('synchronous: both land on chain', wait_fulfillments(had + 2, 120) >= had + 2, f'fulfillments {had} -> {fulfillments()}')

    FakeEA.pending.add(path)
    job = node.add_job(render_job(node, 22, contract))
    ext = job['attributes']['externalJobID']
    had = fulfillments()
    emit_request(contract, ext, 'async1')
    emit_request(contract, ext, 'async2')
    ok('async: both requests reach the adapter', wait_answer(path, 'async1', 120) and wait_answer(path, 'async2', 120))
    if answers(path, 'async1') and answers(path, 'async2'):
        gap = at(path, 'async2') - at(path, 'async1')
        print(f'  measured: async, the second request reached the adapter {gap:.1f} s after the first (the work takes {WORK} s)')
        ok('async: the second does not wait for the first', gap < WORK / 2, f'{gap:.1f} s')
        url = answers(path, 'async1')[0]['body'].get('responseURL', '')
        ok('async: the node gives its resume address and the task id', re.search(r'^http://[^/]+/v2/resume/[0-9a-f-]{36}$', url) is not None, url)
    ok('async: both runs are resumed', wait_fulfillments(had + 2, 150) >= had + 2 or len([r for r in resumes if r['agg'] in ('async1', 'async2')]) == 2,
       json.dumps(resumes)[:400])
    mine = [r for r in resumes if r['agg'] in ('async1', 'async2')]
    ok('async: the node accepts each resume', len(mine) == 2 and all(r['status'] == 200 for r in mine), json.dumps(mine)[:400])
    ok('async: both answers land on chain', wait_fulfillments(had + 2, 150) >= had + 2, f'fulfillments {had} -> {fulfillments()}')
    ok('async: the consumer holds the scores and the CID of the resumed answer', call(CHAIN['consumer'], 'lastCid()(string)').strip('"') == 'QmFakeJustification'
       and '600000' in call(CHAIN['consumer'], 'lastScores()(uint256[])'), call(CHAIN['consumer'], 'lastCid()(string)'))

    # A reveal, a health call or an older adapter: an async task answered in place.
    FakeEA.pending.discard(path)
    FakeEA.delay[path] = 0
    had = fulfillments()
    emit_request(contract, ext, 'asyncInPlace')
    ok('async task, answered in place (a reveal): the bridge is called', wait_answer(path, 'asyncInPlace', 120))
    ok('and its answer lands on chain', wait_fulfillments(had + 1, 120) >= had + 1, f'fulfillments {had} -> {fulfillments()}')

    # A commit running in the background does not hold a reveal up.
    FakeEA.pending.add(path)
    FakeEA.delay[path] = 40
    emit_request(contract, ext, 'slowCommit')
    ok('a slow commit is taken', wait_answer(path, 'slowCommit', 120))
    FakeEA.pending.discard(path)
    FakeEA.delay[path] = 0
    had = fulfillments()
    t0 = time.time()
    emit_request(contract, ext, 'revealMeanwhile')
    ok('a reveal for the same job reaches the adapter while the commit still runs', wait_answer(path, 'revealMeanwhile', 30), f'{time.time() - t0:.1f} s')
    ok('and lands on chain before the commit is done', wait_fulfillments(had + 1, 30) >= had + 1 and not [r for r in resumes if r['agg'] == 'slowCommit'],
       f'fulfillments {had} -> {fulfillments()}')
    ok('the slow commit lands when it is done', wait_fulfillments(had + 2, 120) >= had + 2, f'fulfillments {had} -> {fulfillments()}')
    FakeEA.delay.pop(path, None)

def deadline_section(contract):
    """A round longer than the job's limits (dispatcher TODO item 16). A commit is answered "pending"
    and its run is suspended; measured here: a suspended run is not cut by the job's maxTaskDuration,
    by the bridge timeout or by the node's MaxRunDuration, so those limits bound the bridge call and
    not the evaluation, and the adapter's own deadline is what ends one. And the round's deadline,
    which the aggregator sends as a CBOR parameter, reaches the adapter as a number; a request from
    an aggregator that sends none is served as before."""
    print('\n== a suspended run outlives every limit of the job and the node; the deadline reaches the adapter ==')
    WORK = 45
    s = Node('s', render_config(max_run='15s'))
    s.add_bridge('verdikta-ai', EA_URL + '/s')
    if not HOSTNET:
        FakeEA.resume_base['/s'] = s.url
    ok('the node runs 15 s at most', s.effective() == '15s', s.effective())
    job = s.add_job(render_job(s, 31, contract, '8s', '8s'))
    ext = job['attributes']['externalJobID']
    FakeEA.pending.add('/s')
    FakeEA.delay['/s'] = WORK
    had = fulfillments()
    due = int(time.time()) + 3600
    emit_request(contract, ext, 'longRound', deadline=due)
    ok('the request reaches the adapter', wait_answer('/s', 'longRound', 120))
    data = answers('/s', 'longRound')[0]['body'].get('data', {}) if answers('/s', 'longRound') else {}
    print(f'  measured: the adapter is sent {json.dumps(data)}')
    ok('with the deadline, as a number, among the request\'s own parameters', data.get('request', {}).get('deadline') == due, json.dumps(data))
    ok('and the cid and the round id as before', data.get('cid') == 'QmIntegration' and data.get('aggId') == 'longRound', json.dumps(data))
    ok(f'the run is resumed {WORK} s later: past maxTaskDuration 8 s, the bridge timeout 8 s and MaxRunDuration 15 s',
       wait_fulfillments(had + 1, WORK + 90) >= had + 1, f'fulfillments {had} -> {fulfillments()}; {json.dumps([r for r in resumes if r["agg"] == "longRound"])[:300]}')
    mine = [r for r in resumes if r['agg'] == 'longRound']
    ok('the node accepts the resume', len(mine) == 1 and mine[0]['status'] == 200, json.dumps(mine)[:300])
    FakeEA.delay['/s'] = 5     # not at once: a resume can reach the node before it has stored the suspended run
    had = fulfillments()
    emit_request(contract, ext, 'noDeadline')
    ok('a request without a deadline reaches the adapter', wait_answer('/s', 'noDeadline', 120))
    data = answers('/s', 'noDeadline')[0]['body'].get('data', {}) if answers('/s', 'noDeadline') else {}
    ok('with no deadline in it', 'deadline' not in data.get('request', {}) and data.get('aggId') == 'noDeadline', json.dumps(data))
    ok('and its answer lands on chain', wait_fulfillments(had + 1, 120) >= had + 1, f'fulfillments {had} -> {fulfillments()}')
    # A requester's own parameters stay inside data.request: one named healthKey does not make the
    # commit a health call (the adapter tells a health call by data.healthKey).
    had = fulfillments()
    emit_request(contract, ext, 'extraKeys', extra={'healthKey': '0x' + '5e' * 32})
    ok('a request with a parameter named healthKey reaches the adapter', wait_answer('/s', 'extraKeys', 120))
    data = answers('/s', 'extraKeys')[0]['body'].get('data', {}) if answers('/s', 'extraKeys') else {}
    ok('as a commit: healthKey is not beside the cid', 'healthKey' not in data and data.get('request', {}).get('healthKey') == '0x' + '5e' * 32, json.dumps(data))
    ok('and its answer lands on chain', wait_fulfillments(had + 1, 120) >= had + 1, f'fulfillments {had} -> {fulfillments()}')
    FakeEA.pending.discard('/s')
    FakeEA.delay.pop('/s', None)

def health_section(node, path):
    """The health job on the real node (review 2026-12-01, the finding that froze every arbiter):
    what `head`, a bytes32 from ethabidecode, looks like in the bridge request, and the answer on chain."""
    print('\n== the health job: what the adapter is sent as the head, and rotateChain on chain ==')
    head = '0x' + ''.join(f'{(7 * i + 3) & 0xff:02x}' for i in range(32))
    key = '0x' + '5e' * 32
    keeper = deploy('StandIns.sol', 'HealthKeeperStandIn', 'constructor(bytes32)', head)
    text = (HEALTH_TEMPLATE.replace('{JOB_NAME}', 'Verdikta arbiter it').replace('{KEEPER_ADDRESS}', keeper)
            .replace('{ARBITER_KEY}', key).replace('<CHAIN_ID>', '31337').replace('{EA_API_TOKEN}', EA_TOKEN))
    ok('the template is fully rendered', re.search(r'\{[A-Z_]+\}|<[A-Z_]+>', text) is None)
    node.add_job(text)
    until = time.time() + 90
    calls = []
    while time.time() < until and not calls:
        calls = [e for e in seen if e['path'] == path and 'healthKey' in e['body'].get('data', {})]
        time.sleep(1)
    ok('the health job calls the bridge while a call is pending', bool(calls))
    if calls:
        sent = calls[0]['body']['data']
        print(f'  measured: the node sends head as {json.dumps(sent.get("head"))[:120]}')
        as_hex = None
        if isinstance(sent.get('head'), list) and len(sent['head']) == 32:
            as_hex = '0x' + ''.join(f'{b:02x}' for b in sent['head'])
        elif isinstance(sent.get('head'), str):
            as_hex = sent['head'].lower()
        ok('the head is the keeper\'s, as 32 byte values or as hex (the adapter takes both)', as_hex == head, json.dumps(sent.get('head'))[:160])
        ok('the key is the job\'s', sent.get('healthKey') == key, str(sent.get('healthKey')))
        ok('with the job\'s bearer credential', calls[0]['auth'] == f'Bearer {EA_TOKEN}')
    until = time.time() + 90
    while time.time() < until and call(keeper, 'rotations()(uint256)').split()[0] == '0':
        time.sleep(1)
    ok('rotateChain lands on chain', call(keeper, 'rotations()(uint256)').split()[0] == '1', call(keeper, 'rotations()(uint256)'))
    ok('with the key, the preimage and the new head the adapter gave', call(keeper, 'lastKey()(bytes32)') == key
       and call(keeper, 'lastPreimage()(bytes32)') == HEALTH_PREIMAGE and call(keeper, 'lastNewHead()(bytes32)') == HEALTH_NEW_HEAD,
       call(keeper, 'lastPreimage()(bytes32)'))
    time.sleep(25)
    ok('with no call pending the job sends nothing more', call(keeper, 'rotations()(uint256)').split()[0] == '1')

try:
    main()
except Exception as e:  # any setup failure is a failure of this test, never a skip
    failed += 1
    print(f'FAIL setup: {e}')
    for name in containers:
        logs = sh('docker', 'logs', '--tail', '25', name, check=False)
        print(f'--- {name}\n{logs.stdout[-1500:]}{logs.stderr[-1500:]}')
finally:
    cleanup()
print(f'\npass={passed} fail={failed}')
sys.exit(0 if failed == 0 and passed > 0 else 1)
PY
