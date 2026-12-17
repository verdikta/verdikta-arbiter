'use strict';

// Called from the installed tree. Keep all mutable state outside the two
// service directories, including the key, reports and budget ledgers.
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { spawnSync } = require('node:child_process');
const { ethers } = require('ethers');
const { parse } = require('dotenv');
const { sign, stage, source } = require('./index');
const { jobIdBytes32 } = require('../../src/canaryFault/measure');
const { CANARY_AGGREGATOR } = require('../../src/canaryFault/constants');
const lib = '../../../ai-node/src/lib/model-updates/';
const { read, write, loadPolicy, candidate } = require(lib + 'policy');
const { verify, digest, callCost } = require(lib + 'catalog');
const { select } = require(lib + 'transport');

const HOURS = 3600000;
class SetupError extends Error {}
function check(ok, message) {
  if (!ok) throw new SetupError(message);
}
function micros(input) {
  check(/^[0-9]{1,9}(\.\d{1,6})?$/.test(input), 'Use a positive USD amount with up to six decimal places.');
  const [whole, fraction = ''] = input.split('.');
  const n = Number(whole) * 1000000 + Number(fraction.padEnd(6, '0'));
  check(n > 0, 'Budget must be positive.');
  return n;
}
function usd(n) { return (n / 1000000).toFixed(6); }

function profile(file) {
  const p = read(file);
  for (const endpoint of [p.currentUrl, p.candidateUrl ?? p.currentUrl, p.reportUrl]) {
    const url = new URL(endpoint);
    check(url.protocol === 'https:' && !url.username && !url.password && !url.hash,
      'The model profile needs HTTPS feed and reporting URLs.');
  }
  check(typeof p.publisher === 'string' && p.publisher.startsWith('-----BEGIN PUBLIC KEY-----') &&
    crypto.createPublicKey(p.publisher).asymmetricKeyType === 'ed25519', 'Expected a public Ed25519 publisher key.');
  check([8453, 84532].includes(p.chainId) && Number.isSafeInteger(p.classId) && p.classId > 0 &&
    ethers.utils.isAddress(p.aggregator), 'Invalid model network, class or aggregator.');
  if (p.classId === 5555) check(p.chainId === 84532 && p.aggregator.toLowerCase() === CANARY_AGGREGATOR.toLowerCase(),
    'Class 5555 requires the Base Sepolia canary aggregator.');
  return p;
}

async function registeredJobs(root, p, connect = url => new ethers.providers.StaticJsonRpcProvider({url,timeout:10000})) {
  const env = parse(fs.readFileSync(path.join(root, 'installer/.env')));
  const ids = parse(fs.readFileSync(path.join(root, 'installer/.contracts')));
  const ea = parse(fs.readFileSync(path.join(root, 'external-adapter/.env')));
  const network = p.chainId === 8453 ? 'base_mainnet' : 'base_sepolia';
  const name = network.toUpperCase();
  const operator = ids.OPERATOR_ADDR?.toLowerCase();
  check((ids.DEPLOYMENT_NETWORK || env.DEPLOYMENT_NETWORK) === network &&
    ids.AGGREGATOR_ADDRESS?.toLowerCase() === p.aggregator.toLowerCase() &&
    ethers.utils.isAddress(operator) && ea.OPERATOR_ADDR?.toLowerCase() === operator,
  'Check the selected network, registration, aggregator and adapter operator address.');
  const rpc = (env[name + '_RPC_URL'] || env[name + '_RPC_HTTP_URLS'] || '').split(/[;,]/)[0].trim();
  check(/^https?:\/\//.test(rpc), 'No installed RPC for this network.');
  const provider = connect(rpc);
  check(Number(await provider.send('eth_chainId', [])) === p.chainId, 'Wrong RPC network.');
  const at = {blockTag: await provider.getBlockNumber()};
  const agg = new ethers.Contract(p.aggregator, ['function reputationKeeper() view returns (address)'], provider);
  const keeper = new ethers.Contract(await agg.reputationKeeper(at),
    ['function getOracleClassesByKey(address,bytes32) view returns (uint64[])'], provider);
  const numbered = Object.keys(ids).filter(k => /^JOB_ID_\d+_NO_HYPHENS$/.test(k));
  const keys = numbered.length ? numbered : ['JOB_ID_NO_HYPHENS'];
  const jobs = [];
  for (const k of keys) {
    const job = jobIdBytes32(ids[k]);
    check(job && !jobs.includes(job), 'Check the installed Chainlink job IDs.');
    const classes = (await keeper.getOracleClassesByKey(operator, job, at)).map(Number);
    check(classes.includes(p.classId) && (classes.length === 1 || p.classId === 5555),
      'Automatic setup needs registered jobs dedicated to the selected class. Review shared jobs separately.');
    jobs.push(job);
  }
  return {operator, jobs: jobs.sort(), rpc};
}

function schedule(root, run = spawnSync) {
  const node = process.execPath;
  const script = path.join(root, 'external-adapter/scripts/model-releases/operator.js');
  check(!/[\r\n'%]/.test(node + script), 'The installation path is unsafe for cron.');
  const id = digest(root).slice(0, 16);
  const marker = '# verdikta-models-' + id;
  const minute = parseInt(id.slice(0, 4), 16) % 60;
  const entry = minute + " */6 * * * '" + node + "' '" + script + "' refresh " + marker;
  const options = {encoding:'utf8',timeout:10000,env:{...process.env,LC_ALL:'C'}};
  const old = run('crontab', ['-l'], options);
  check(old.status === 0 || (old.status === 1 && /^no crontab for /i.test(old.stderr)), 'Cannot read crontab. Check cron access.');
  const lines = old.status === 0 ? old.stdout.split('\n') : [];
  const clean = lines.filter(line => !line.endsWith(marker));
  if (clean.length === lines.length - 1 && lines.includes(entry)) return;
  const input = clean.concat(entry, '').join('\n');
  check(run('crontab', ['-'], {...options,input}).status === 0, 'Could not install the six-hour model check.');
}

function installEnv(files, policyFile, rpc) {
  const originals = new Map();
  const replace = (file, text) => {
    const tmp = file + '.models.' + process.pid;
    fs.writeFileSync(tmp, text, {mode:0o600,flag:'wx'});
    fs.renameSync(tmp, file);
  };
  try {
    for (const [i,file] of files.entries()) {
      check(fs.lstatSync(file).isFile(), 'Expected regular service environment files.');
      const raw = fs.readFileSync(file, 'utf8');
      const env = parse(raw);
      let text = raw;
      for (const [key,value] of Object.entries({VERDIKTA_MODEL_POLICY:policyFile,
        ...(i === 1 && rpc ? {VERDIKTA_MODEL_TESTNET_RPC:rpc} : {})})) {
        check(!env[key] || env[key] === value, 'An existing model policy or RPC differs. Review it before enabling.');
        check(!/[\r\n'\$]/.test(value), 'Unsupported characters in policy path or RPC.');
        if (env[key] !== value) text += "\n" + key + "='" + value + "'\n";
      }
      if (text !== raw) {
        replace(file,text);
        originals.set(file,raw);
      }
    }
  } catch (error) {
    for (const [file,raw] of originals) replace(file,raw);
    throw error;
  }
}

function probeKey(dir, existing) {
  const file = path.join(dir,'probe.pem');
  if (!fs.existsSync(file)) {
    check(!existing && !fs.existsSync(path.join(dir,'probe.pub')), 'Restore the existing probe key before resuming.');
    const keys = crypto.generateKeyPairSync('ed25519');
    fs.writeFileSync(file, keys.privateKey.export({format:'pem',type:'pkcs8'}), {mode:0o600,flag:'wx'});
  }
  check(fs.lstatSync(file).isFile(), 'Expected a local probe key.');
  fs.chmodSync(file,0o600);
  const key = crypto.createPrivateKey(fs.readFileSync(file));
  const publicKey = crypto.createPublicKey(key).export({format:'pem',type:'spki'});
  const pub = path.join(dir,'probe.pub');
  if (!fs.existsSync(pub)) fs.writeFileSync(pub,publicKey,{mode:0o600,flag:'wx'});
  check(key.asymmetricKeyType === 'ed25519' && fs.readFileSync(pub,'utf8') === publicKey, 'Probe key mismatch.');
  return {key,publicKey};
}

async function healthy(file, get) {
  const hash = crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
  for (const address of ['3000/api/health','8080/health']) {
    const res = await get('http://127.0.0.1:' + address,{redirect:'error',signal:AbortSignal.timeout(5000)});
    const health = await res.json();
    check(res.ok && health.status === 'ok' && health.modelPolicyHash === hash,
      'Both services must be running with the installed policy. No readiness sent.');
  }
}

async function probe(policy, envelope, keys, get, reuse) {
  const hash = digest(candidate(envelope,policy,Date.now()));
  const file = path.join(policy.dir,hash + '.json');
  const cache = path.join(policy.dir,'ready.json');
  const staged = fs.existsSync(cache) ? read(cache).releases : [];
  const present = staged.find(e => digest(e.data) === hash);
  if (present) candidate(present,policy,Date.now());
  if (reuse && present && fs.existsSync(file)) {
    const saved = read(file);
    const data = verify(saved,keys.publicKey,'verdikta-ready-v1');
    if (data.hash === hash && data.pass && data.operator === policy.operator &&
      digest(data.jobs) === digest(policy.jobs) && data.at <= Date.now() && Date.now()-data.at < 6*HOURS) return saved;
  }
  const result = await stage(policy,envelope,get,!!present);
  const report = sign('verdikta-ready-v1',result.data,keys.key);
  write(file,report);
  return report;
}

async function deliver(p, report, keys, get) {
  // The public key assists enrollment only. The publisher must independently
  // match the signer to a delegate approved by the operator owner.
  const res = await get(p.reportUrl,{method:'POST',redirect:'error',signal:AbortSignal.timeout(15000),
    headers:{'Content-Type':'application/json'},body:JSON.stringify({...report,publicKey:keys.publicKey})});
  await res.body?.cancel();
  check(res.ok, 'Readiness delivery failed. Check the publisher inbox and enrollment.');
  if (res.status === 202) {
    console.log('Enrollment pending. Confirm this SHA-256 fingerprint of model-policy/probe.pub with the publisher: ' +
      crypto.createHash('sha256').update(keys.publicKey).digest('hex'));
    console.log('Reports will count only after approval. The scheduled check will retry automatically.');
    return false;
  }
  return true;
}

async function operator(root, command, args, {get=fetch, lookup=registeredJobs, cron=schedule}={}) {
  const dir = path.join(root,'model-policy');
  const policyFile = path.join(dir,'policy.json');
  const savedProfile = path.join(dir,'profile.json');
  const pending = path.join(dir,'setup.json');
  const verification = path.join(dir,'verify-pending');
  const existing = fs.existsSync(savedProfile);
  const p = profile(existing ? savedProfile : args[0]);
  const identity = await lookup(root,p);
  const {jobs,operator} = identity;
  const base = {dir,chainId:p.chainId,classId:p.classId,publisher:p.publisher,jobs,operator};
  const setup = command === 'setup';
  if (command === 'preview') {
    const r = candidate(await source(p.currentUrl,get),{...base,capMicros:1e12},Date.now());
    const cost = [...r.models,r.justifier].reduce((n,m)=>n+callCost(m),0);
    console.error('Class ' + p.classId + ', ' + jobs.length + ' jobs. Current evaluation cap $' +
      usd(r.capMicros) + '. One readiness check reserves $' + usd(cost) + ' at most.');
    console.error('Send signed results and the public probe key to ' + new URL(p.reportUrl).origin + '.');
    console.log(usd(r.capMicros),usd(8*cost));
    return;
  }
  check(setup || (existing && ['finish','refresh'].includes(command)), 'Unknown action or missing model setup.');
  if (!existing) {
    check(!fs.existsSync(dir) || fs.existsSync(pending) ||
      !fs.readdirSync(dir).some(f=>['ready.json','policy.json','probe.pem'].includes(f)),
      'Existing model state found. Review it before enabling automatic setup.');
    fs.mkdirSync(dir,{recursive:true,mode:0o700});
  }
  check(fs.lstatSync(dir).isDirectory(), 'Expected a private model directory.');
  fs.chmodSync(dir,0o700);
  const lock = path.join(dir,'sync.lock');
  fs.mkdirSync(lock);
  try {
    if (!existing) {
      // A failed first probe can be retried with the same key and ledger.
      const binding = digest({profile:p,jobs,operator});
      if (fs.existsSync(pending)) check(read(pending).binding === binding,'Unfinished setup belongs to another profile or registration.');
      else write(pending,{binding});
    }
    const policy = existing ? loadPolicy(policyFile) : {...base,
      capMicros:micros(args[1]),dailyMicros:micros(args[2]),probeDailyMicros:micros(args[3])};
    check(Object.keys(base).every(k=>digest(base[k])===digest(policy[k])),
      'Network, owner, class or jobs changed. Review the saved policy before resuming.');
    check(policy.dailyMicros >= policy.capMicros, 'Daily evaluation budget must cover one class cap.');
    const files = ['ai-node/.env.local','external-adapter/.env'].map(x=>path.join(root,x));
    if (setup) {
      for (const f of files) {
        const current = parse(fs.readFileSync(f)).VERDIKTA_MODEL_POLICY;
        check(!current || (fs.existsSync(policyFile) && current === policyFile), 'Keep the manually configured policy or remove it before automatic setup.');
      }
    } else {
      await healthy(policyFile,get);
    }
    if (existing && setup) {
      probeKey(dir,true);
      cron(root);
      write(verification,{at:Date.now()});
      installEnv(files,policyFile,p.classId===5555 && identity.rpc);
      console.log('Preserved model budgets, signing key and schedule. Verification follows startup.');
      return;
    }
    const current = await source(p.currentUrl,get);
    const release = candidate(current,{...policy, capMicros:1e12},Date.now());
    check(release.capMicros <= policy.capMicros, 'The class cap exceeds the configured evaluation limit.');
    if (setup) {
      for (const m of [...release.models, release.justifier]) {
        try { select(m); } catch { throw new SetupError('No configured route for ' + m.provider + ' ' + m.model); }
      }
    }
    const keys = probeKey(dir,existing);
    const report = await probe(policy,current,keys,get,command==='finish');
    if (setup) {
      check(report.data.pass,'Initial access check failed. Check model access and provider keys.');
      const {dir:ignored,...settings} = policy;
      write(policyFile,settings);
      cron(root);
      write(verification,{at:Date.now()});
      installEnv(files,policyFile,p.classId===5555 && identity.rpc);
      write(savedProfile,p);
      fs.unlinkSync(pending);
      console.log('Models staged. The first start will verify both services and deliver readiness.');
      return;
    }
    const accepted = await deliver(p,report,keys,get);
    const enrollment = path.join(dir,'awaiting-approval');
    if (!accepted) {
      write(enrollment,{at:Date.now()});
      if (fs.existsSync(verification)) fs.unlinkSync(verification);
      return;
    }
    if (fs.existsSync(enrollment)) fs.unlinkSync(enrollment);
    check(report.data.pass,'Model check failed. Sent a negative report and retained the last working list.');
    console.log('Class '+p.classId+' verified on '+jobs.length+' jobs. Signed readiness delivered.');
    // An upcoming release must never delay the normal service start.
    if (command === 'refresh' && p.candidateUrl && p.candidateUrl !== p.currentUrl) {
      const next = await source(p.candidateUrl,get);
      if (digest(next.data) !== digest(current.data)) {
        const nextReport = await probe(policy,next,keys,get,command==='finish');
        check(await deliver(p,nextReport,keys,get),'Upcoming report pending approval.');
        check(nextReport.data.pass,'Upcoming model check failed. Current coverage renewed.');
      }
    }
    if (fs.existsSync(verification)) fs.unlinkSync(verification);
  } finally {
    fs.rmdirSync(lock);
  }
}

if (require.main === module) {
  const root = path.resolve(__dirname,'../../..');
  const [command,...args] = process.argv.slice(2);
  if (command === 'refresh' && fs.existsSync(path.join(root,'.arbiter-stopped'))) process.exit(0);
  require(require.resolve('@next/env',{paths:[path.join(root,'ai-node')]})).loadEnvConfig(path.join(root,'ai-node'));
  operator(root,command,args).catch(err=>{
    console.error('Model setup incomplete. ' + (err instanceof SetupError ? err.message :
      'Check the signed profile, registered jobs, RPC, provider access, budget and sync lock. No credentials logged.'));
    process.exitCode=1;
  });
}
module.exports = {operator,registeredJobs,schedule,micros};
