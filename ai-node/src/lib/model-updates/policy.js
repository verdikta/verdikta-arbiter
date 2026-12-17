'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { quote, validate, verify, digest } = require('./catalog');
const { providerFor, select } = require('./transport');

const read = file => JSON.parse(fs.readFileSync(file, 'utf8'));

// Match both running services to the installer's policy without exposing its
// path, spending limits, job list or provider credentials on the health API.
function policyHealth() {
  const file = process.env.VERDIKTA_MODEL_POLICY;
  if (!file) return {};
  try {
    loadPolicy(file);
    return { modelPolicyHash: require('node:crypto').createHash('sha256').update(fs.readFileSync(file)).digest('hex') };
  } catch {
    return { modelPolicyHash: null };
  }
}

function write(file, data) {
  const tmp = file + '.' + process.pid + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n', { mode: 0o600, flag: 'wx' });
  fs.renameSync(tmp, file);
}

function positive(n) {
  return Number.isSafeInteger(n) && n > 0;
}

function loadPolicy(file) {
  const p = read(file);
  if (!path.isAbsolute(file) || !positive(p.capMicros) || !positive(p.dailyMicros) ||
      !Array.isArray(p.jobs) || !p.jobs.length || !p.jobs.every(j => /^0x[0-9a-f]{64}$/.test(j)) ||
      new Set(p.jobs).size !== p.jobs.length || !/^0x[0-9a-f]{40}$/.test(p.operator) ||
      !p.publisher || !positive(p.chainId) || !positive(p.classId) ||
      (p.classId === 5555 && p.chainId !== 84532)) throw new Error('Invalid operator policy');
  return { ...p, dir: path.dirname(file) };
}

function candidate(envelope, p, now) {
  const r = validate(verify(envelope, p.publisher, 'verdikta-candidate-v1'));
  if (p.chainId !== r.chainId || p.classId !== r.classId || r.announcedAt > now ||
      now >= r.expiresAt || r.capMicros > p.capMicros) throw new Error('Release outside policy');
  return r;
}

// Conservative accounting. Debit the full bound even on an uncertain timeout.
// The lock covers the read/replace only, never a provider call. A crashed lock
// fails closed until the operator confirms the previous process is gone.
function reserve(dir, amount, limit, bucket, now, identity) {
  if (!positive(amount) || !positive(limit)) throw new Error('Invalid spending limit');
  const file = path.join(dir, bucket + '-' + new Date(now).toISOString().slice(0, 10) + '.json');
  const lock = file + '.lock';
  fs.mkdirSync(lock);
  try {
    const ledger = fs.existsSync(file) ? read(file) : { spent: 0, seen: [] };
    if (identity && ledger.seen.includes(identity)) throw new Error('Assignment already reserved');
    if (!Number.isSafeInteger(ledger.spent) || ledger.spent < 0 ||
        ledger.spent + amount > limit) throw new Error('Daily model budget exhausted');
    if (identity) ledger.seen.push(identity);
    ledger.spent += amount;
    write(file, ledger);
  } finally {
    fs.rmdirSync(lock);
  }
}

function admit(body, file = process.env.VERDIKTA_MODEL_POLICY, now = Date.now()) {
  if (!file) return null;
  const p = loadPolicy(file);
  const ctx = body.arbiterAssignment;
  if (!ctx || !ctx.job || p.operator !== ctx.operator) throw new Error('Missing assignment');
  if (!p.jobs.includes(ctx.job)) return null;
  // The dedicated testnet class shares jobs with public services. Scope it
  // using the adapter's measured direct transaction, never archive metadata.
  if (p.classId === 5555 && !ctx.canary) return null;
  const jury = {
    ITERATIONS: body.iterations,
    AI_NODES: body.models.map(m => ({
      AI_PROVIDER: m.provider, AI_MODEL: m.model, NO_COUNTS: m.count, WEIGHT: m.weight
    }))
  };
  const cache = read(path.join(p.dir, 'ready.json'));
  // Retain old exact model IDs until their signed support deadline. Never
  // combine parts of two revisions into a jury that neither authorized.
  const available = cache.releases.filter(e => now < e.data.expiresAt)
    .map(e => candidate(e, p, now));
  const r = available.find(release => jury.AI_NODES.every(n => release.models.some(m =>
    m.provider === n.AI_PROVIDER.toLowerCase() && m.model === n.AI_MODEL)));
  if (!r) throw new Error('No supported model release');
  const amount = quote(r, jury);
  const receipt = [];
  const selected = body.models.map(n => r.models.find(m =>
    m.provider === n.provider.toLowerCase() && m.model === n.model));
  for (const model of [...selected, r.justifier]) select(model);
  reserve(p.dir, amount, p.dailyMicros, 'usage', now,
    ctx.aggregation ? digest([ctx.job, ctx.aggregation]) : null);
  return {
    metadata: { revision: r.revision, hash: digest(r), reservedMicros: amount, calls: receipt },
    juror: index => providerFor(selected[index], receipt),
    justifier: r.justifier,
    explain: () => providerFor(r.justifier, receipt)
  };
}

module.exports = { admit, loadPolicy, reserve, candidate, read, write, policyHealth };
