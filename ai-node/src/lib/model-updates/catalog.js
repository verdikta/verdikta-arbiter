'use strict';

// Standalone copy of @verdikta/common/src/classmap/releases.js. Keep byte-identical
// until the first Common release containing this API is pinned by all arbiter packages.
const crypto = require('node:crypto');

function check(ok, message) {
  if (!ok) throw new Error(message);
}

function encode(value) {
  // JSON objects with deterministic key order. No floats in signed prices or limits.
  if (Array.isArray(value)) return '[' + value.map(encode).join(',') + ']';
  if (value && typeof value === 'object') {
    return '{' + Object.keys(value).sort().map(k => JSON.stringify(k) + ':' + encode(value[k])).join(',') + '}';
  }
  return JSON.stringify(value);
}

function digest(value) {
  return crypto.createHash('sha256').update(encode(value)).digest('hex');
}

function verify(envelope, key, kind) {
  const pub = crypto.createPublicKey(key);
  check(pub.asymmetricKeyType === 'ed25519' && envelope.kind === kind &&
    crypto.verify(null, Buffer.from(kind + ':' + digest(envelope.data)), pub,
      Buffer.from(envelope.signature, 'base64')), 'Invalid model release signature');
  return envelope.data;
}

function positive(n, max = Number.MAX_SAFE_INTEGER) {
  return Number.isSafeInteger(n) && n > 0 && n <= max;
}

function keyOf(provider, model) {
  return provider.toLowerCase() + ':' + model;
}

// Rates in integer micro-USD per million tokens. Round up each call, including
// the gateway premium and fixed charges. Never assume a discount or a cache hit.
function callCost(model) {
  const input = model.inputTokens * model.inputRate;
  const output = model.outputTokens * model.outputRate;
  check(Number.isSafeInteger(input + output), 'Unsafe price');
  const price = Math.ceil((input + output) / 1e6) + (model.fixedMicros ?? 0);
  check(positive(price, 1e10), 'Invalid price');
  return price;
}

function validate(release) {
  const r = release;
  check(r.schema === 1 && positive(r.chainId) && positive(r.classId) && positive(r.revision) &&
    positive(r.announcedAt) && r.announcedAt <= r.activateAt && positive(r.activateAt) &&
    positive(r.expiresAt) && r.expiresAt > r.activateAt && positive(r.capMicros, 1e12) &&
    positive(r.maxJurors, 5) && positive(r.maxRuns, 2) && positive(r.maxIterations, 3) &&
    Array.isArray(r.models) && r.models.length > 0 && r.models.length <= 100, 'Invalid release');
  const seen = new Set();
  for (const [index, m] of [...r.models, r.justifier].entries()) {
    const id = /^[\w./:-]{1,160}$/;
    check(m && ['openai', 'anthropic', 'xai', 'openrouter'].includes(m.provider) &&
      typeof m.model === 'string' && id.test(m.model) && !/(^|[-/:.])(latest|auto|free)([-/:.]|$)/i.test(m.model) &&
      positive(m.inputTokens, 10000000) && positive(m.outputTokens, 1000000) &&
      positive(m.inputRate) && positive(m.outputRate) &&
      (m.fixedMicros === undefined || m.fixedMicros === 0 || positive(m.fixedMicros)) &&
      Array.isArray(m.routes) && m.routes.length > 0, 'Invalid model or prices');
    const backends = new Set();
    for (const route of m.routes) {
      check(['native', 'openrouter'].includes(route.backend) && !backends.has(route.backend) &&
        typeof route.id === 'string' && id.test(route.id) &&
        typeof route.returns === 'string' && id.test(route.returns) &&
        !/(^|[-/:.])(latest|auto|free)([-/:.]|$)/i.test(route.id) &&
        (route.backend === 'native' ? m.provider !== 'openrouter' && route.id === m.model :
          typeof route.upstream === 'string' && id.test(route.upstream) && route.id.includes('/')),
      'Invalid model route');
      const suffix = m.model.match(/-\d{4}-?\d{2}-?\d{2}$/);
      if (suffix) check(route.id.endsWith(suffix[0]), 'Snapshot date lost');
      backends.add(route.backend);
    }
    callCost(m);
    if (index < r.models.length) {
      const key = keyOf(m.provider, m.model);
      check(!seen.has(key), 'Duplicate model');
      seen.add(key);
    }
  }
  check(2 * Math.min(...r.models.map(callCost)) + callCost(r.justifier) <= r.capMicros,
    'Class budget cannot serve a jury');
  return r;
}

function quote(r, jury) {
  validate(r);
  const { AI_NODES: nodes, ITERATIONS: iterations = 1 } = jury;
  check(Array.isArray(nodes) && positive(nodes.length, r.maxJurors) &&
    positive(iterations, r.maxIterations), 'Invalid jury size or iterations');
  let perIteration = 0;
  for (const node of nodes) {
    const count = node.NO_COUNTS === undefined ? 1 : node.NO_COUNTS;
    check(positive(count, r.maxRuns) && Number.isFinite(node.WEIGHT) &&
      node.WEIGHT > 0 && node.WEIGHT <= 1, 'Invalid count or weight');
    const m = r.models.find(x => x.provider === node.AI_PROVIDER.toLowerCase() && x.model === node.AI_MODEL);
    check(m, 'Model outside class');
    perIteration += 2 * callCost(m) * count; // same-model repair permitted once
  }
  const cost = perIteration * iterations + callCost(r.justifier);
  check(cost <= r.capMicros, 'Jury exceeds class budget');
  return cost;
}

// Only an active signed release can be used by a builder. Supply persisted state
// to reject old or equivocal revisions even after a process restart.
function openRelease(envelope, { publicKey, chainId, classId, previous, now = Date.now() }) {
  const { release, publishedAt, minFeeCeilingWei } = verify(envelope, publicKey, 'verdikta-active-v1');
  const r = validate(release);
  const deadline = Math.min(r.expiresAt, publishedAt + 86400000);
  check(positive(publishedAt) && publishedAt <= now && now < deadline &&
    /^[1-9][0-9]*$/.test(minFeeCeilingWei), 'Expired or invalid coverage');
  const hash = digest(r);
  check(r.classId === classId && r.chainId === chainId && r.activateAt <= now && now < r.expiresAt,
    'Wrong network, class or effective date');
  check(!previous || r.revision > previous.revision ||
    (r.revision === previous.revision && hash === previous.hash && publishedAt >= previous.publishedAt), 'Stale or conflicting release');
  const state = { revision: r.revision, hash, publishedAt };
  // Copy data out. A UI changing the displayed list must not change admission.
  const copy = JSON.parse(JSON.stringify(r));
  return {
    state,
    deadline,
    models: copy.models.map(({ provider, model }) => ({ provider, model })),
    minFeeCeilingWei,
    prepare(juryParameters, maxOracleFeeWei) {
      check(Date.now() < deadline, 'Expired coverage');
      check(/^[1-9][0-9]*$/.test(maxOracleFeeWei) &&
        BigInt(maxOracleFeeWei) >= BigInt(minFeeCeilingWei), 'Insufficient fee ceiling');
      const costMicros = quote(copy, juryParameters);
      return { requestedClass: classId, juryParameters, costMicros };
    }
  };
}

module.exports = { openRelease, quote, validate, verify, digest, callCost, keyOf };
