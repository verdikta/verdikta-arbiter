/**
 * @fileoverview Whether this arbiter can evaluate right now, and what it does about it when it
 * cannot (verdikta-dispatcher TODO, next iteration, item 6).
 *
 * The health job answers the keeper's calls from the hash chain alone, so an arbiter whose AI side is
 * gone used to stay selectable: it was drawn, failed its commits and was charged for each seat. With
 * this state the adapter stops answering health calls while it cannot evaluate. The keeper then
 * freezes the arbiter 60 s after its next call: it is no longer drawn, and a seat it held without a
 * commit is not scored. It answers again once it can evaluate.
 *
 * What "can evaluate" means here:
 *   1. The AI Node answers GET /api/health. Asked every READINESS_PROBE_SECONDS (30). Free.
 *   2. Only when READINESS_CLASSES names the classes this arbiter is registered in: the models of
 *      those classes (@verdikta/common's class map) answer a small real request (the AI Node's POST
 *      /api/probe), asked every READINESS_MODEL_PROBE_SECONDS (300) while all answer and every
 *      READINESS_PROBE_SECONDS while one does not. A model costs a few tokens per probe.
 *      Not ready: every model of one provider in one of those classes is down (the provider is
 *      lost). One model missing among others of its provider is reported and stays ready: the AI
 *      Node goes on with the models that answer, down to its own minimum. READINESS_STRICT=1 makes
 *      any model down count.
 * A signal is lost after READINESS_FAILS (3) failures in a row and regained after
 * READINESS_RECOVERIES (3) successes in a row: each change of state costs the arbiter a freeze and a
 * transaction, so one slow answer must not cause it.
 *
 * Nothing a requester sends changes this state. A failed evaluation only brings the next model
 * probe forward (evaluationFailed): a request that names a model nobody has would otherwise let a
 * requester take arbiters out of selection.
 *
 * Coming back. An arbiter that unfreezes before the deadline of a round in which it holds a seat
 * without a commit is scored for that seat. So a commit that failed is remembered with its round's
 * deadline (commitFailed), and the arbiter is not ready again before the last such deadline.
 *
 * READINESS=off turns all of it off: always ready, no probes.
 */

const DEFAULTS = Object.freeze({
  probeSeconds: 30,
  modelProbeSeconds: 300,
  fails: 3,
  recoveries: 3,
  probeTimeoutMs: 5_000,
  modelTimeoutMs: 20_000,
  maxHoldMs: 3 * 60 * 60 * 1000,   // no round is longer (maxTimeout 7,200 s and its reveal window)
});

const posInt = (v, fallback, min = 1) => {
  const n = Number.parseInt(v, 10);
  return Number.isInteger(n) && n >= min ? n : fallback;
};

/** READINESS_CLASSES: "128, 131" -> ["128", "131"]; anything that is not a number is an error. */
function parseClasses(text) {
  const parts = String(text ?? '').split(',').map((s) => s.trim()).filter(Boolean);
  const bad = parts.find((p) => !/^[0-9]{1,20}$/.test(p));
  if (bad !== undefined) throw new Error(`READINESS_CLASSES: "${bad}" is not a class id`);
  return [...new Set(parts)];
}

function settingsFromEnv(env = process.env) {
  return {
    enabled: String(env.READINESS ?? 'on').trim().toLowerCase() !== 'off',
    classes: parseClasses(env.READINESS_CLASSES),
    strict: String(env.READINESS_STRICT ?? '').trim() === '1',
    probeSeconds: posInt(env.READINESS_PROBE_SECONDS, DEFAULTS.probeSeconds, 5),
    modelProbeSeconds: posInt(env.READINESS_MODEL_PROBE_SECONDS, DEFAULTS.modelProbeSeconds, 30),
    fails: posInt(env.READINESS_FAILS, DEFAULTS.fails),
    recoveries: posInt(env.READINESS_RECOVERIES, DEFAULTS.recoveries),
  };
}

const modelKey = (m) => `${m.provider}:${m.model}`;

/** One up/down signal with hysteresis: down after `fails` failures in a row, up after `recoveries` successes. */
function signal(fails, recoveries) {
  return {
    up: true, run: 0, error: null,
    note(ok, error = null) {
      if (ok === this.up) { this.run = 0; if (ok) this.error = null; else this.error = error ?? this.error; return false; }
      this.run += 1;
      if (!ok) this.error = error ?? this.error;
      if (this.run < (ok ? recoveries : fails)) return false;
      this.up = ok; this.run = 0;
      if (ok) this.error = null;
      return true;
    },
  };
}

/**
 * @param {object} options
 * @param {object} [options.settings] as settingsFromEnv gives them
 * @param {() => Promise<void>} options.checkAiNode rejects when the AI Node does not answer
 * @param {(models: {provider,model}[]) => Promise<{provider,model,ok,error?}[]>} options.probeModels
 * @param {(classId: string) => {provider,model}[]|null} options.classModels null for an unknown class
 * @param {() => number} [options.now]
 * @param {object} [options.logger]
 */
function createReadiness(options = {}) {
  const settings = { ...settingsFromEnv({}), ...(options.settings || {}) };
  const now = options.now || Date.now;
  const logger = options.logger || { info() {}, warn() {}, error() {} };
  const aiNode = signal(settings.fails, settings.recoveries);
  const models = new Map();          // "provider:model" -> { provider, model, sig }
  const classes = [];                // { id, models: [key] }
  const unknownClasses = [];
  for (const id of settings.enabled ? settings.classes : []) {
    const list = options.classModels ? options.classModels(id) : null;
    if (!list || !list.length) { unknownClasses.push(id); continue; }
    const keys = [];
    for (const m of list) {
      const key = modelKey(m);
      if (!models.has(key)) models.set(key, { provider: m.provider, model: m.model, sig: signal(settings.fails, settings.recoveries) });
      keys.push(key);
    }
    classes.push({ id, models: keys });
  }
  if (unknownClasses.length) logger.warn(`[readiness] READINESS_CLASSES names ${unknownClasses.join(', ')}, which the class map does not hold or holds without models: not probed`);

  let lost = false;                  // not ready at the last look: coming back waits for holdUntil
  let holdUntil = 0;
  let lastReason = null;
  let lastModelProbe = -Infinity;
  let wantModelProbe = false;
  let timer = null;
  let running = null;

  /** Why the models do not allow an evaluation, or null. */
  function modelsProblem() {
    for (const c of classes) {
      const down = c.models.filter((k) => !models.get(k).sig.up);
      if (!down.length) continue;
      if (settings.strict) return `class ${c.id}: ${down.join(', ')} ${down.length === 1 ? 'does' : 'do'} not answer`;
      const byProvider = new Map();
      for (const k of c.models) {
        const m = models.get(k);
        const p = byProvider.get(m.provider) || { all: 0, down: 0 };
        p.all += 1; if (!m.sig.up) p.down += 1;
        byProvider.set(m.provider, p);
      }
      for (const [provider, p] of byProvider) if (p.down === p.all) return `class ${c.id}: no model of ${provider} answers`;
    }
    return null;
  }

  function status() {
    if (!settings.enabled) return { ready: true, enabled: false, reason: null };
    let reason = null;
    if (!aiNode.up) reason = `the AI Node does not answer${aiNode.error ? ` (${aiNode.error})` : ''}`;
    else reason = modelsProblem();
    if (reason) lost = true;
    else if (lost) {
      const left = holdUntil - now();
      if (left > 0) reason = `able to evaluate again, waiting ${Math.ceil(left / 1000)} s for the deadline of a round with a seat that did not commit`;
      else lost = false;
    }
    if (reason !== lastReason) {
      // the waiting text counts seconds down: log the change of kind, not every second
      const kind = (r) => (r === null ? null : r.replace(/[0-9]+ s/, 'N s'));
      if (kind(reason) !== kind(lastReason)) {
        if (reason) logger.warn(`[readiness] NOT READY: ${reason}. Health calls are left unanswered, so the keeper freezes this arbiter and stops drawing it`);
        else logger.info('[readiness] ready: health calls are answered again');
      }
      lastReason = reason;
    }
    return { ready: reason === null, enabled: true, reason };
  }

  /** The state in full, for the operator's own tools (GET /version from this host). */
  function describe() {
    const s = status();
    return {
      ...s,
      aiNode: { up: aiNode.up, error: aiNode.error },
      classes: classes.map((c) => c.id),
      unknownClasses,
      strict: settings.strict,
      modelsDown: [...models.entries()].filter(([, m]) => !m.sig.up).map(([key, m]) => ({ model: key, error: m.sig.error })),
      modelsProbed: models.size,
      holdUntil: lost && holdUntil > now() ? new Date(holdUntil).toISOString() : null,
    };
  }

  async function probeOnce() {
    if (!settings.enabled) return status();
    let aiOk = true, aiError = null;
    try { await options.checkAiNode(); } catch (e) { aiOk = false; aiError = String(e && e.message ? e.message : e).slice(0, 120); }
    aiNode.note(aiOk, aiError);
    // Model probes need the AI Node. One is due at its interval, at once when a model is down or
    // on its way down or back (a run in progress), and when an evaluation has just failed.
    if (aiOk && models.size && options.probeModels) {
      // Every model at the interval or after a failed evaluation. Between those, the models that
      // are down or changing and the other models of their providers: a provider that is going
      // away is then seen whole within a few probes, not at the next interval.
      const all = wantModelProbe || now() - lastModelProbe >= settings.modelProbeSeconds * 1000;
      const watched = new Set([...models.values()].filter((m) => !m.sig.up || m.sig.run > 0).map((m) => m.provider));
      const asked = [...models.values()].filter((m) => all || watched.has(m.provider));
      if (asked.length) {
        if (all) { wantModelProbe = false; lastModelProbe = now(); }
        try {
          const results = await options.probeModels(asked.map(({ provider, model }) => ({ provider, model })));
          const seen = new Set();
          for (const r of Array.isArray(results) ? results : []) {
            const m = models.get(modelKey(r));
            if (!m) continue;
            seen.add(modelKey(r));
            if (m.sig.note(r.ok === true, r.error ? String(r.error).slice(0, 120) : null)) {
              logger[r.ok === true ? 'info' : 'warn'](`[readiness] ${modelKey(r)} ${r.ok === true ? 'answers again' : `does not answer (${m.sig.error || 'no reason given'})`}`);
            }
          }
          // a model the answer leaves out was not probed: that says nothing about it
          if (seen.size < asked.length) logger.warn(`[readiness] the model probe answered for ${seen.size} of ${asked.length} models`);
        } catch (e) {
          // the probe itself failed (an AI Node without the route, a timeout): no model is judged by it
          logger.warn(`[readiness] the model probe failed: ${String(e && e.message ? e.message : e).slice(0, 120)}`);
        }
      }
    }
    return status();
  }

  /** One probe at a time: a slow one is not overtaken by the next tick. */
  function tick() {
    if (!running) running = probeOnce().catch((e) => { logger.error(`[readiness] probe error: ${e.message}`); }).finally(() => { running = null; });
    return running;
  }

  return {
    settings,
    status,
    describe,
    probeOnce,
    /** A failed evaluation: nothing changes but the time of the next model probe. */
    evaluationFailed() { wantModelProbe = true; },
    /** A commit that failed, with its round's deadline (epoch ms, or null when the request gave none). */
    commitFailed(roundDeadlineAt) {
      const t = now();
      if (!Number.isFinite(roundDeadlineAt) || roundDeadlineAt <= t) return;
      holdUntil = Math.max(holdUntil, Math.min(roundDeadlineAt, t + DEFAULTS.maxHoldMs));
    },
    start() {
      if (!settings.enabled || timer) return;
      tick();
      timer = setInterval(tick, settings.probeSeconds * 1000);
      if (timer.unref) timer.unref();
    },
    stop() { if (timer) clearInterval(timer); timer = null; },
  };
}

// The process's one readiness state, set by index.js; null in tests and tools (always ready).
let current = null;
const setCurrent = (r) => { current = r; };
const getCurrent = () => current;

module.exports = { createReadiness, settingsFromEnv, parseClasses, DEFAULTS, setCurrent, getCurrent };
