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
  if (p.registrations !== undefined || p.classIds !== undefined) {
    const valid = ids => Array.isArray(ids) && ids.length && ids.every(positive) &&
      new Set(ids).size === ids.length;
    if (!valid(p.classIds) || p.classId !== p.classIds[0] || p.classIds.includes(5555) ||
        !/^0x[0-9a-f]{40}$/i.test(p.aggregator) || !p.registrations ||
        !p.jobs.every(job => valid(p.registrations[job]) &&
          p.registrations[job].some(id => p.classIds.includes(id))) ||
        !p.classIds.every(id => p.jobs.some(job => p.registrations[job].includes(id)))) {
      throw new Error('Invalid shared job registrations');
    }
  }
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

// One key and one spending ledger per installation. Each signed class has
// its own release history and reports only its own registered jobs.
function classPolicy(p, classId) {
  if (!p.classIds) return p;
  if (!p.classIds.includes(classId)) throw new Error('Unconfigured class');
  return { ...p, classId, jobs:p.jobs.filter(job => p.registrations[job].includes(classId)) };
}

function readyFile(p) {
  return path.join(p.dir, p.classIds ? 'ready-' + p.classId + '.json' : 'ready.json');
}

function assignedClasses(p, ctx) {
  if (!ctx || !ctx.job || p.operator !== ctx.operator) throw new Error('Missing assignment');
  if (!p.jobs.includes(ctx.job)) return [];
  if (!p.classIds) return p.classId === 5555 && !ctx.canary ? [] : [p.classId];
  const registered = p.registrations[ctx.job];
  if (ctx.verifiedClass != null) {
    if (!registered.includes(ctx.verifiedClass)) throw new Error('Class outside job registration');
    return p.classIds.includes(ctx.verifiedClass) ? [ctx.verifiedClass] : [];
  }
  return p.classIds.filter(id => registered.includes(id));
}

function admit(body, file = process.env.VERDIKTA_MODEL_POLICY, now = Date.now()) {
  if (!file) {
    if (body.arbiterAssignment?.managed) throw new Error('Missing model policy');
    return null;
  }
  const p = loadPolicy(file);
  const ctx = body.arbiterAssignment;
  const ids = assignedClasses(p,ctx);
  if (typeof ctx.managed === 'boolean' && ctx.managed !== (ids.length > 0)) {
    throw new Error('Services disagree on model policy');
  }
  if (!ids.length) return null;
  const jury = {
    ITERATIONS: body.iterations,
    AI_NODES: body.models.map(m => ({
      AI_PROVIDER: m.provider, AI_MODEL: m.model, NO_COUNTS: m.count, WEIGHT: m.weight
    }))
  };
  // For contract-mediated requests the original class may be unknowable.
  // Never construct a jury from the union of two classes, let an archive
  // select a higher limit, or choose between different execution settings.
  const matches = [];
  let limit = p.capMicros;
  for (const id of ids) {
    const scope = classPolicy(p,id);
    const available = read(readyFile(scope)).releases.filter(e => now < e.data.expiresAt)
      .map(e => candidate(e,scope,now));
    if (!available.length) throw new Error('No supported model release');
    if (ids.length > 1) limit = Math.min(limit,...available.map(r=>r.capMicros));
    for (const r of available) {
      const selected = body.models.map(n => r.models.find(m =>
        m.provider === n.provider.toLowerCase() && m.model === n.model));
      if (selected.some(m => !m)) continue;
      const amount = quote(r,jury);
      if (matches.length && digest([selected,r.justifier]) !== matches[0].settings) {
        throw new Error('Ambiguous class execution settings');
      }
      matches.push({r,selected,amount,settings:digest([selected,r.justifier])});
      break;
    }
  }
  if (!matches.length) throw new Error('No supported model release');
  const {r,selected,amount} = matches[0];
  if (amount > limit) throw new Error('Jury exceeds shared job limit');
  const receipt = [];
  for (const model of [...selected, r.justifier]) select(model);
  reserve(p.dir, amount, p.dailyMicros, 'usage', now,
    ctx.aggregation ? digest([ctx.job, ctx.aggregation]) : null);
  return {
    metadata: { revision: r.revision, hash: digest(r), reservedMicros: amount, calls: receipt,
      ...(p.classIds && { verifiedClass: ctx.verifiedClass ?? null,
        matchingReleases: matches.map(({r})=>({classId:r.classId,hash:digest(r)})) }) },
    juror: index => providerFor(selected[index], receipt),
    justifier: r.justifier,
    explain: () => providerFor(r.justifier, receipt)
  };
}

module.exports = { admit, loadPolicy, reserve, candidate, read, write, policyHealth, classPolicy, readyFile, assignedClasses };
