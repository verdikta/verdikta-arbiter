#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const lib = '../../../ai-node/src/lib/model-updates/';
const { read, write, candidate, reserve, loadPolicy, readyFile, classPolicy } = require(lib + 'policy');
const { providerFor } = require(lib + 'transport');
const { validate, digest, verify, callCost } = require(lib + 'catalog');
const { gate, snapshot, DAY, TEST } = require('./rollout');

function sign(kind, data, key) {
  const signature = crypto.sign(null, Buffer.from(kind + ':' + digest(data)), key).toString('base64');
  return { kind, data, signature };
}

async function source(location, get = fetch) {
  if (!location.startsWith('https://')) return read(location);
  const res = await get(location, { redirect: 'error', signal: AbortSignal.timeout(15000) });
  if (!res.ok) {
    await res.body?.cancel();
    throw new Error('Release HTTP ' + res.status);
  }
  // A report mirror is controlled by one operator. Limit decoded bytes
  // during download, including compressed or chunked responses.
  const chunks = [];
  let bytes = 0;
  for await (const chunk of res.body) {
    bytes += chunk.length;
    if (bytes > 1024 * 1024) throw new Error('Oversize release');
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks).toString('utf8'));
}

async function stage(p, envelope, post = fetch, renew = false) {
  const now = Date.now();
  const r = candidate(envelope, p, now);
  const file = readyFile(p);
  const releases = fs.existsSync(file) ? read(file).releases : [];
  const prior = releases[0]?.data;
  const hash = digest(r);
  if (renew && !releases.some(e => digest(e.data) === hash)) {
    throw new Error('Renewal requires the exact staged release');
  }
  if (!renew && prior && (prior.revision > r.revision ||
      (prior.revision === r.revision && digest(prior) !== hash))) throw new Error('Stale or conflicting candidate');
  const data = { hash, operator: p.operator, jobs: p.jobs, at: now, pass: false };
  const models = [...r.models, r.justifier];
  const cost = models.reduce((sum, m) => sum + callCost(m), 0);
  reserve(p.dir, cost, p.probeDailyMicros, 'probe', now);
  const failures = [];
  for (const m of models) {
    try {
      const provider = providerFor(m, [], process.env, post);
      const answer = await provider.generateResponse('Reply only with the number 42.', m.model);
      if (answer.trim() !== '42') throw new Error('Unexpected answer');
    } catch {
      failures.push(m.provider + ':' + m.model);
    }
  }
  if (!failures.length) {
    // Stage before reporting success. Existing commitments can still use
    // the older lists up to their respective signed expiration times.
    const retained = releases.filter(e => e.data.expiresAt > now && e.data.revision < r.revision);
    if (!renew) write(file, { releases: [envelope, ...retained] });
    data.pass = true;
  }
  return { data, failures };
}

async function sync(policy, location, output, renew = false) {
  const policyConfig = loadPolicy(path.resolve(policy));
  const envelope = await source(location);
  const p = classPolicy(policyConfig, envelope.data.classId);
  const key = fs.readFileSync(path.join(p.dir, 'probe.pem'));
  const lock = path.join(p.dir, 'sync.lock');
  fs.mkdirSync(lock);
  try {
    const result = await stage(p, envelope, fetch, renew);
    write(output, sign('verdikta-ready-v1', result.data, key));
    console.log(JSON.stringify(result));
    if (!result.data.pass) process.exitCode = 2;
  } finally {
    fs.rmdirSync(lock);
  }
}

async function publish(configFile, location, output) {
  const conf = read(configFile);
  const key = fs.readFileSync(conf.privateKey);
  const pub = crypto.createPublicKey(key).export({ type: 'spki', format: 'pem' });
  const release = validate(verify(await source(location), pub, 'verdikta-candidate-v1'));
  if (release.chainId !== conf.chainId || release.classId !== conf.classId ||
      !process.env.MODEL_RPC_URL) throw new Error('Publisher configuration mismatch');
  const locations = [...(conf.reports || [])];
  if (conf.reportDirectory) {
    const hash = digest(release);
    for (const operator of Object.keys(conf.delegates)) {
      if (/^0x[a-f0-9]{40}$/.test(operator)) locations.push(path.join(conf.reportDirectory, operator + '-' + hash + '.json'));
    }
  }
  const reports = await Promise.all(locations.map(url => source(url).catch(() => null)));
  const pool = await snapshot(release, conf.aggregator, process.env.MODEL_RPC_URL);
  const result = gate(release, pool, reports, conf.delegates);
  console.log(JSON.stringify(result));
  if (!result.publish) {
    process.exitCode = 2;
    return;
  }
  if (fs.existsSync(output)) {
    const old = verify(read(output), pub, 'verdikta-active-v1').release;
    if (old.revision > release.revision ||
        (old.revision === release.revision && digest(old) !== digest(release))) throw new Error('Rollback');
  }
  write(output, sign('verdikta-active-v1', {
    release, minFeeCeilingWei: result.minFeeCeilingWei, publishedAt: Date.now()
  }, key));
}

async function main([command, a, b, c]) {
  if (command === 'keygen') {
    const pair = crypto.generateKeyPairSync('ed25519');
    fs.writeFileSync(a, pair.privateKey.export({ type: 'pkcs8', format: 'pem' }), { mode: 0o600, flag: 'wx' });
    process.stdout.write(pair.publicKey.export({ type: 'spki', format: 'pem' }));
  } else if (command === 'announce') {
    const r = validate(read(a));
    const now = Date.now();
    if (Math.abs(now - r.announcedAt) > 60000 || (!TEST(r) && r.activateAt - r.announcedAt < 14 * DAY)) {
      throw new Error('Invalid notice period');
    }
    write(c, sign('verdikta-candidate-v1', r, fs.readFileSync(b)));
  } else if (command === 'sync' || command === 'renew') {
    require(require.resolve('@next/env', { paths: [path.resolve(__dirname, '../../../ai-node')] })).loadEnvConfig(path.resolve(__dirname, '../../../ai-node'));
    await sync(a, b, c, command === 'renew');
  } else if (command === 'publish') {
    await publish(a, b, c);
  } else if (command === 'discover') {
    require(require.resolve('@next/env', { paths: [path.resolve(__dirname, '../../../ai-node')] })).loadEnvConfig(path.resolve(__dirname, '../../../ai-node'));
    await require('./inventory').discover(a);
  } else {
    throw new Error('Expected keygen, discover, announce, sync, renew or publish');
  }
}

if (require.main === module) {
  main(process.argv.slice(2)).catch(err => {
    // Network errors can contain RPC credentials. Never print response bodies.
    console.error('Model release command failed:', err.code || err.name);
    process.exitCode = 1;
  });
}
module.exports = { sign, stage, sync, main, source };
