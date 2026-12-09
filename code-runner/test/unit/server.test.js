'use strict';

// Acceptance: a Node service on 127.0.0.1 or a Unix socket with a shared
// bearer token; refuses other binds unless configured.
// Acceptance: GET /health (version, runtime, Docker reachability, free
// data-root bytes); POST /v1/runs validates the full request.
// Acceptance: class hard limits are applied whatever the spec says; a spec
// above them is a requester error before any work.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createServer } = require('../../src/server');
const { RUNNER_VERSION } = require('../../src/version');
const { fakeDocker, healthyDaemon } = require('../helpers/fakeDocker');
const { testConfig, request, TOKEN } = require('../helpers/http');
const { runRequest, spec } = require('../helpers/requests');

const silent = { info() {}, warn() {}, error() {}, debug() {} };
const statfs = async () => ({ bavail: 1000, bsize: 4096 });
/** Memory admission (A1b) sees a host with room to spare unless a test says otherwise. */
const meminfo = async () => ({ availableMb: 1e6, error: null });

// The engine with no claim steps unless a test passes its own; the default
// pipeline (the forge claim steps) has its own test below.
async function start({ docker = fakeDocker(healthyDaemon()), config = testConfig(), stepsFor = () => [], disk = statfs } = {}) {
  const runner = createServer({ config, docker, log: silent, statfs: disk, meminfo, stepsFor });
  const address = await runner.listen();
  const target = address.socketPath ? { socketPath: address.socketPath } : { host: address.host, port: address.port };
  return { runner, target, docker, config };
}

test('every route needs the bearer token; nothing reaches Docker without it', async (t) => {
  const { runner, target, docker } = await start();
  t.after(() => runner.close());
  const routes = [['GET', '/health'], ['POST', '/v1/runs'], ['GET', '/nope']];
  const badTokens = [null, 'wrong-token'.padEnd(48, 'y'), TOKEN.slice(0, -1)];
  for (const [method, urlPath] of routes) {
    for (const token of badTokens) {
      const res = await request(target, { method, path: urlPath, token, body: method === 'POST' ? runRequest() : undefined });
      assert.equal(res.status, 401, `${method} ${urlPath} token=${token}`);
      assert.equal(res.headers['www-authenticate'], 'Bearer');
    }
    // A scheme other than Bearer is refused too.
    const basic = await request(target, { method, path: urlPath, token: null, headers: { authorization: `Basic ${TOKEN}` } });
    assert.equal(basic.status, 401);
  }
  assert.equal(docker.calls.length, 0);
});

test('GET /health reports version, runtime, Docker reachability and free data-root bytes', async (t) => {
  const { runner, target } = await start();
  t.after(() => runner.close());
  const res = await request(target, { path: '/health' });
  assert.equal(res.status, 200);
  assert.equal(res.body.ok, true);
  assert.equal(res.body.service, 'verdikta-code-runner');
  assert.equal(res.body.version, RUNNER_VERSION);
  assert.equal(res.body.runtime, 'runc');
  assert.equal(res.body.runtimeAvailable, true);
  assert.equal(res.body.docker.reachable, true);
  assert.equal(res.body.docker.serverVersion, '28.0.4');
  assert.equal(res.body.dataRoot.path, '/var/lib/docker');
  assert.equal(res.body.dataRoot.freeBytes, 4096000);
  assert.equal(res.body.maintenance, false);
  assert.equal(res.body.limits.cpus, 2);
});

test('GET /health is 503 when Docker is unreachable', async (t) => {
  const docker = fakeDocker(healthyDaemon({
    info: () => ({ exitCode: 1, stderr: 'Cannot connect to the Docker daemon at unix:///nope.sock. Is the docker daemon running?' })
  }));
  const { runner, target } = await start({ docker });
  t.after(() => runner.close());
  const res = await request(target, { path: '/health' });
  assert.equal(res.status, 503);
  assert.equal(res.body.ok, false);
  assert.equal(res.body.docker.reachable, false);
  assert.equal(res.body.dataRoot.freeBytes, null);
});

test('POST /v1/runs accepts the full request and answers with a definitive result', async (t) => {
  const { runner, target, docker } = await start();
  t.after(() => runner.close());
  const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(res.status, 200, res.raw);
  assert.equal(res.body.outcome, 'definitive');
  assert.match(res.body.runId, /^[0-9a-f]{16}$/);
  assert.equal(res.body.runner.version, RUNNER_VERSION);
  assert.equal(res.body.runner.runtime, 'runc');
  assert.equal(res.body.runner.platform, 'linux/amd64');
  assert.equal(res.body.abstain, null);
  assert.deepEqual(res.body.steps, []);
  assert.equal(res.body.report, null);
  assert.equal(res.body.reportSha256, null);
  assert.equal(res.body.contextPack, null);
  assert.deepEqual(res.body.limits, {
    cpus: 2, memoryMb: 4096, pids: 4096, buildSeconds: 90, testSeconds: 180, runSeconds: 360,
    maxPatchBytes: 2000000, patchExpansionBytes: 50000000, platform: 'linux/amd64'
  });
  // The sandbox was started and torn down.
  assert.ok(docker.callsOf('create').length === 1);
  assert.ok(docker.callsOf('rm').length >= 1);
});

test('POST /v1/runs: every field is required and typed', async (t) => {
  const { runner, target, docker } = await start();
  t.after(() => runner.close());
  const fields = ['listingCid', 'bcid', 'spec', 'attestation', 'pocPatch', 'baseline', 'finding', 'report',
    'knownIssues', 'priorFindings', 'eaGates', 'deadline'];
  for (const field of fields) {
    const body = runRequest();
    delete body[field];
    const res = await request(target, { method: 'POST', path: '/v1/runs', body });
    assert.equal(res.status, 400, field);
    assert.equal(res.body.outcome, 'requester_error');
    assert.ok(res.body.issues.some((i) => i.path === `/${field}`), `${field}: ${JSON.stringify(res.body.issues)}`);
  }
  const wrong = {
    listingCid: 'not-a-cid', bcid: 42, spec: [], attestation: 'x', pocPatch: '***', fixPatch: 7, baseline: null,
    finding: [], report: {}, knownIssues: {}, priorFindings: new Array(9).fill({}), eaGates: { disclosure: 'maybe' },
    deadline: 0
  };
  for (const [field, value] of Object.entries(wrong)) {
    const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ [field]: value }) });
    assert.equal(res.status, 400, field);
    assert.ok(res.body.issues.some((i) => i.path.startsWith(`/${field}`)), `${field}: ${JSON.stringify(res.body.issues)}`);
  }
  const extra = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ runtime: 'runc' }) });
  assert.equal(extra.status, 400);
  assert.ok(extra.body.issues.some((i) => i.code === 'UNKNOWN_FIELD' && i.path === '/runtime'));
  // fixPatch may be absent or null; a base64 patch is fine too.
  const noFix = runRequest();
  delete noFix.fixPatch;
  assert.equal((await request(target, { method: 'POST', path: '/v1/runs', body: noFix })).status, 200);
  const withFix = runRequest({ fixPatch: Buffer.from('diff --git a/src/A.sol b/src/A.sol\n').toString('base64') });
  assert.equal((await request(target, { method: 'POST', path: '/v1/runs', body: withFix })).status, 200);
  assert.equal(docker.callsOf('create').length, 2);
});

test('a spec above the class hard limits is a requester error before any work', async (t) => {
  const { runner, target, docker } = await start();
  t.after(() => runner.close());
  const cases = [
    [{ limits: { cpus: 64 } }, '/spec/limits/cpus', 'LIMIT_ABOVE_CLASS_MAX'],
    [{ limits: { memoryMb: 65536 } }, '/spec/limits/memoryMb', 'LIMIT_ABOVE_CLASS_MAX'],
    [{ limits: { runSeconds: 3600 } }, '/spec/limits/runSeconds', 'LIMIT_ABOVE_CLASS_MAX'],
    [{ limits: { pids: 100000 } }, '/spec/limits/pids', 'UNKNOWN_FIELD'],
    [{ env: { ...spec().env, unpackedBytes: 7000000000 } }, '/spec/env/unpackedBytes', 'IMAGE_ABOVE_CLASS_MAX'],
    [{ env: { ...spec().env, platform: 'linux/arm64' } }, '/spec/env/platform', 'PLATFORM_NOT_ALLOWED']
  ];
  for (const [over, issuePath, code] of cases) {
    const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ spec: spec(over) }) });
    assert.equal(res.status, 400, issuePath);
    assert.equal(res.body.outcome, 'requester_error');
    assert.ok(res.body.issues.some((i) => i.path === issuePath && i.code === code), `${issuePath}: ${JSON.stringify(res.body.issues)}`);
  }
  assert.equal(docker.calls.length, 0, 'no Docker call before the limits pass');
});

test('the body is capped, must be JSON, and must parse', async (t) => {
  const config = testConfig();
  config.maxBodyBytes = 4096;
  const { runner, target, docker } = await start({ config });
  t.after(() => runner.close());
  const big = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ report: 'x'.repeat(8192) }) });
  assert.equal(big.status, 413);
  const text = await request(target, { method: 'POST', path: '/v1/runs', body: 'hello', headers: { 'content-type': 'text/plain' } });
  assert.equal(text.status, 415);
  const broken = await request(target, { method: 'POST', path: '/v1/runs', body: '{"listingCid":' });
  assert.equal(broken.status, 400);
  assert.equal(broken.body.outcome, 'requester_error');
  assert.equal(docker.calls.length, 0);
});

test('unknown routes are 404 and wrong methods 405 (after auth)', async (t) => {
  const { runner, target } = await start();
  t.after(() => runner.close());
  assert.equal((await request(target, { path: '/v1/nope' })).status, 404);
  assert.equal((await request(target, { method: 'POST', path: '/health', body: {} })).status, 405);
  assert.equal((await request(target, { method: 'GET', path: '/v1/runs' })).status, 405);
});

test('listens on a Unix socket readable only by its owner', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vcr-sock-'));
  const socketPath = path.join(dir, 'runner.sock');
  const config = testConfig({ CODE_RUNNER_SOCKET: socketPath });
  const { runner, target } = await start({ config });
  t.after(() => runner.close());
  assert.equal(target.socketPath, socketPath);
  assert.equal(fs.statSync(socketPath).mode & 0o777, 0o600);
  const res = await request(target, { path: '/health' });
  assert.equal(res.status, 200);
  assert.equal((await request(target, { path: '/health', token: null })).status, 401);
});

test('listen() itself refuses a non-loopback bind the config did not allow', async () => {
  const config = testConfig();
  config.listen = { host: '0.0.0.0', port: 0 };
  const runner = createServer({ config, docker: fakeDocker(healthyDaemon()), log: silent, statfs });
  await assert.rejects(runner.listen(), /loopback/);
  config.allowRemoteBind = true;
  const allowed = createServer({ config, docker: fakeDocker(healthyDaemon()), log: silent, statfs });
  await allowed.listen();
  await allowed.close();
});

test('the maintenance lock refuses runs (503, abstain: admission_refused) and shows in /health', async (t) => {
  const config = testConfig();
  fs.mkdirSync(path.dirname(config.maintenanceFile), { recursive: true });
  fs.writeFileSync(config.maintenanceFile, 'upgrade\n');
  const { runner, target, docker } = await start({ config });
  t.after(() => runner.close());
  const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(res.status, 503);
  assert.equal(res.body.outcome, 'abstain');
  assert.equal(res.body.abstain.cause, 'admission_refused');
  assert.match(res.body.abstain.detail, /maintenance/);
  assert.equal(docker.callsOf('create').length, 0);
  const health = await request(target, { path: '/health' });
  assert.equal(health.body.maintenance, true);
  assert.equal(health.status, 503);
});

test('a deadline the run cannot meet is refused at admission', async (t) => {
  const { runner, target, docker } = await start();
  t.after(() => runner.close());
  // runSeconds 360 cannot fit in 100 s.
  const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ deadline: 100000 }) });
  assert.equal(res.status, 503);
  assert.equal(res.body.abstain.cause, 'admission_refused');
  assert.match(res.body.abstain.detail, /deadline/);
  assert.equal(docker.callsOf('create').length, 0);
});

test('a 6 MB patch is validated without a regex blow-up (its size is the applies gate\'s business)', async (t) => {
  const { runner, target } = await start();
  t.after(() => runner.close());
  const big = Buffer.alloc(6 * 1024 * 1024, 0x61).toString('base64');
  const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ pocPatch: big }) });
  assert.equal(res.status, 200, res.raw.slice(0, 300));
  // Non-canonical base64 is refused.
  const bad = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ pocPatch: 'YQ' }) });
  assert.equal(bad.status, 400);
  assert.ok(bad.body.issues.some((i) => i.path === '/pocPatch'));
});

test('an env image that declares volumes is the requester\'s error, found before anything runs in it', async (t) => {
  const docker = fakeDocker(healthyDaemon({ mounts: () => ({ stdout: JSON.stringify([{ Type: 'volume', Destination: '/data' }]) }) }));
  const { runner, target } = await start({ docker });
  t.after(() => runner.close());
  const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(res.status, 400, res.raw);
  assert.equal(res.body.outcome, 'requester_error');
  assert.ok(res.body.issues.some((i) => i.code === 'IMAGE_DECLARES_VOLUMES' && /\/data/.test(i.detail)));
  assert.equal(docker.callsOf('start').length, 0, 'never started');
  const rm = docker.callsOf('rm').map((c) => c.args);
  assert.ok(rm.some((a) => a[1] === '--force' && a[2] === '--volumes'), 'removed with its volume');
});

test('close() admits nothing new and waits for every run to remove its sandbox', async () => {
  let release;
  const docker = fakeDocker(healthyDaemon({ step: () => new Promise((r) => { release = r; }) }));
  const config = testConfig();
  // The host's memory is given, as in start(): on a host with less free than the reserve and the run's limit, the run was
  // refused at admission, no step ever started, and the wait below never ended (the file passed its tests and hung).
  const runner = createServer({ config, docker, log: silent, statfs, meminfo, stepsFor: () => [async (ctx) => { await ctx.exec(['sleep', '100'], { name: 'poc' }); }] });
  const address = await runner.listen();
  const target = { host: address.host, port: address.port };
  const inFlight = request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  // The step is running, so its sandbox exists: a run cancelled in admission has nothing to remove.
  while (!release) {
    // A run that never reached its step has answered: fail here, not by never ending.
    const early = await Promise.race([inFlight, new Promise((r) => setTimeout(r, 10, null))]);
    if (early) assert.fail(`the run answered before its step started: ${early.raw.slice(0, 300)}`);
  }
  const closed = runner.close();
  const res = await inFlight;
  assert.equal(res.status, 503);
  assert.equal(res.body.abstain.cause, 'cancelled');
  await closed;
  assert.equal(runner.runs.size, 0);
  assert.equal(runner.active.size, 0);
  assert.ok(docker.callsOf('rm').length >= 1);
  if (release) release({ exitCode: 0 });
});

test('POST /v1/runs runs the forge claim steps by default: a spec without the commands they need is the requester\'s error', async (t) => {
  const docker = fakeDocker(healthyDaemon());
  const runner = createServer({ config: testConfig(), docker, log: silent, statfs });
  const address = await runner.listen();
  t.after(() => runner.close());
  const res = await request({ host: address.host, port: address.port }, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(res.status, 400, res.raw);
  assert.equal(res.body.outcome, 'requester_error');
  // The shared test request names no testFiles, testIds or baseline tests.
  assert.deepEqual(res.body.issues.map((i) => [i.code, i.path]), [
    ['COMMAND_MISSING', '/spec/commands/testFiles'],
    ['COMMAND_MISSING', '/spec/commands/testIds'],
    ['BASELINE_INVALID', '/baseline/tests']
  ]);
  // No claim step ran: only the launch checks.
  const steps = docker.callsOf('exec').filter((c) => !c.args.includes('vcr-launcher-check') && !c.args.includes('vcr-probe'));
  assert.deepEqual(steps, []);
});

test('the answer carries the facts the steps recorded', async (t) => {
  const { runner, target } = await start({ stepsFor: () => [async (ctx) => { ctx.fact('patch', { bytes: 3 }); }] });
  t.after(() => runner.close());
  const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(res.status, 200, res.raw);
  assert.deepEqual(res.body.facts, { patch: { bytes: 3 } });
});

// ---- A1b ---------------------------------------------------------------

test('A1b: the attestation must name the image, platform and size code_review.json names (400 before any Docker call)', async (t) => {
  const { runner, target, docker } = await start();
  t.after(() => runner.close());
  const base = runRequest();
  const cases = [
    [{ ...base.attestation, env: { ...base.attestation.env, image: `ghcr.io/verdikta/other@sha256:${'b'.repeat(64)}` } }, 'ATTESTATION_IMAGE_MISMATCH', '/attestation/env/image'],
    [{ ...base.attestation, env: { ...base.attestation.env, unpackedBytes: 1 } }, 'ATTESTATION_SIZE_MISMATCH', '/attestation/env/unpackedBytes'],
    [{ ...base.attestation, env: { ...base.attestation.env, platform: 'linux/arm64' } }, 'ATTESTATION_PLATFORM_MISMATCH', '/attestation/env/platform'],
    [{ version: 1 }, 'SCHEMA', '/attestation/env']
  ];
  for (const [attestation, code, where] of cases) {
    const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ attestation }) });
    assert.equal(res.status, 400, res.raw);
    assert.ok(res.body.issues.some((i) => i.code === code && i.path === where), `${code}: ${JSON.stringify(res.body.issues)}`);
  }
  // A reference Docker would not resolve as written is the requester's error too.
  const odd = `a/b:123/c@sha256:${'a'.repeat(64)}`;
  const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ spec: spec({ env: { image: odd, from: 'foundry', platform: 'linux/amd64', unpackedBytes: 1 } }) }) });
  assert.equal(res.status, 400, res.raw);
  assert.ok(res.body.issues.some((i) => i.path === '/spec/env/image'), JSON.stringify(res.body.issues));
  assert.equal(docker.calls.length, 0);
});

test('A1b: a requester error the claim steps find in the request is a 400 before admission or any pull', async (t) => {
  const docker = fakeDocker(healthyDaemon());
  const runner = createServer({ config: testConfig(), docker, log: silent, statfs });
  const address = await runner.listen();
  t.after(() => runner.close());
  const res = await request({ host: address.host, port: address.port }, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(res.status, 400, res.raw);
  assert.ok(res.body.issues.some((i) => i.code === 'COMMAND_MISSING'));
  assert.deepEqual(docker.commands(), [], 'no Docker call at all');
});

test('A1b: registry-failure (runner half): an image outside the allowlist abstains (503) and is never pulled or run', async (t) => {
  const { runner, target, docker } = await start();
  t.after(() => runner.close());
  const image = `ghcr.io/someone-else/env@sha256:${'c'.repeat(64)}`;
  const env = { image, from: 'foundry', platform: 'linux/amd64', unpackedBytes: 1000 };
  const res = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest({ spec: spec({ env }) }) });
  assert.equal(res.status, 503, res.raw);
  assert.equal(res.body.abstain.cause, 'registry_not_allowed');
  assert.equal(res.body.abstain.step, 'pull');
  assert.deepEqual(docker.commands().filter((c) => c !== 'info'), [], 'only the admission\'s docker info');
});

test('A1b: a run pulls its image through the cache and the answer says how it got it', async (t) => {
  let present = false;
  const docker = fakeDocker(healthyDaemon({ imagePresent: () => present, pull: () => { present = true; return { stdout: '' }; } }));
  const { runner, target } = await start({ docker, disk: async () => ({ bavail: 1e12, bsize: 1 }) });
  t.after(() => runner.close());
  const first = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(first.status, 200, first.raw);
  assert.equal(first.body.image.cache, 'pulled');
  assert.equal(first.body.image.ref, runRequest().spec.env.image);
  assert.deepEqual(docker.callsOf('pull').map((c) => c.args), [['pull', '--quiet', '--platform', 'linux/amd64', runRequest().spec.env.image]]);
  const second = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(second.body.image.cache, 'hit');
  assert.equal(docker.callsOf('pull').length, 1);
  // The pull comes before the sandbox.
  const order = docker.commands();
  assert.ok(order.indexOf('pull') < order.indexOf('create'));
});

test('A1b: one execution slot: a second run while one is in flight abstains admission_refused', async (t) => {
  let release;
  const docker = fakeDocker(healthyDaemon({ step: () => new Promise((r) => { release = r; }) }));
  const { runner, target } = await start({ docker, stepsFor: () => [async (ctx) => { await ctx.exec(['sleep', '100'], { name: 'poc' }); }] });
  t.after(() => runner.close());
  const first = request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  while (!release) await new Promise((r) => setTimeout(r, 10));
  const second = await request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  assert.equal(second.status, 503);
  assert.equal(second.body.abstain.cause, 'admission_refused');
  assert.match(second.body.abstain.detail, /execution slot/);
  const health = await request(target, { path: '/health' });
  assert.deepEqual(health.body.capacity.slots, { total: 1, inUse: 1, waiting: 0 });
  release({ exitCode: 0 });
  assert.equal((await first).status, 200);
  const after = await request(target, { path: '/health' });
  assert.deepEqual(after.body.capacity.slots, { total: 1, inUse: 0, waiting: 0 });
});

test('M10: with a wait for the slot, a second run while one is in flight is served when the first is done, and /health shows it waiting', async (t) => {
  const releases = [];
  const docker = fakeDocker(healthyDaemon({ step: () => new Promise((r) => { releases.push(r); }) }));
  const { runner, target } = await start({
    docker, config: testConfig({ CODE_RUNNER_SLOT_WAIT_SECONDS: '60' }), stepsFor: () => [async (ctx) => { await ctx.exec(['sleep', '100'], { name: 'poc' }); }]
  });
  t.after(() => runner.close());
  const first = request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  while (releases.length < 1) await new Promise((r) => setTimeout(r, 10));
  const second = request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  let health;
  do {
    await new Promise((r) => setTimeout(r, 10));
    health = await request(target, { path: '/health' });
  } while (health.body.capacity.slots.waiting < 1);
  assert.deepEqual(health.body.capacity.slots, { total: 1, inUse: 1, waiting: 1 });
  assert.equal(health.status, 200, 'a run that waits is no fault of the host');
  assert.equal(releases.length, 1, 'the second run has started nothing');
  releases[0]({ exitCode: 0 });
  assert.equal((await first).status, 200);
  while (releases.length < 2) await new Promise((r) => setTimeout(r, 10));
  releases[1]({ exitCode: 0 });
  const answer = await second;
  assert.equal(answer.status, 200, answer.raw.slice(0, 300));
  assert.equal(answer.body.outcome, 'definitive');
  const after = await request(target, { path: '/health' });
  assert.deepEqual(after.body.capacity.slots, { total: 1, inUse: 0, waiting: 0 });
});

test('M10: a waiting run whose caller leaves is dropped from the line, and close() does not wait for it', async () => {
  let release;
  const docker = fakeDocker(healthyDaemon({ step: () => new Promise((r) => { release = r; }) }));
  const { runner, target } = await start({
    docker, config: testConfig({ CODE_RUNNER_SLOT_WAIT_SECONDS: '60' }), stepsFor: () => [async (ctx) => { await ctx.exec(['sleep', '100'], { name: 'poc' }); }]
  });
  const first = request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  while (!release) await new Promise((r) => setTimeout(r, 10));
  const second = request(target, { method: 'POST', path: '/v1/runs', body: runRequest() });
  let health;
  do {
    await new Promise((r) => setTimeout(r, 10));
    health = await request(target, { path: '/health' });
  } while (health.body.capacity.slots.waiting < 1);
  // The runner stops: the run in flight is cancelled and removed, the one in line is cancelled where it waits.
  const closed = runner.close();
  const [a, b] = await Promise.all([first, second]);
  assert.equal(a.body.abstain.cause, 'cancelled');
  assert.equal(b.status, 503);
  assert.equal(b.body.abstain.cause, 'cancelled');
  assert.equal(b.body.abstain.step, 'admission');
  await closed;
  assert.equal(runner.runs.size, 0);
  if (release) release({ exitCode: 0 });
});

test('A1b: GET /health reports the slots, the memory reserve and the registry allowlist', async (t) => {
  const config = testConfig({ CODE_RUNNER_REGISTRY_ALLOWLIST: 'ghcr.io/verdikta,127.0.0.1:5000' });
  const runner = createServer({ config, docker: fakeDocker(healthyDaemon()), log: silent, statfs, meminfo: async () => ({ availableMb: 6000, error: null }) });
  const address = await runner.listen();
  t.after(() => runner.close());
  const res = await request({ host: address.host, port: address.port }, { path: '/health' });
  assert.equal(res.status, 200, res.raw);
  assert.deepEqual(res.body.capacity, {
    held: null,
    slots: { total: 1, inUse: 0, waiting: 0 },
    memory: { availableMb: 6000, committedMb: 0, reserveMb: 1280, reserve: { chainlink: 512, postgres: 256, aiNode: 512, localModel: 0 }, error: null }
  });
  assert.deepEqual(res.body.images, {
    allowlist: [{ entry: 'ghcr.io/verdikta', dev: false }, { entry: '127.0.0.1:5000', dev: true }],
    inUse: 0, pullsInFlight: 0, pendingBytes: 0, diskReserveMb: 1024, pullTimeoutMs: 90000
  });
});
