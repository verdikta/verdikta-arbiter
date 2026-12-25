/**
 * Commit evaluations answered asynchronously, so a job is not deaf while one runs.
 *
 * A Chainlink direct-request job handles one OracleRequest at a time: its listener calls the
 * pipeline and waits for it (core/services/directrequest/delegate.go, v2.23.0). With the bridge
 * call synchronous, the job could take no other request for as long as an evaluation ran (one to
 * four minutes for text, up to 13 for code review), so a reveal request for another round waited
 * behind it and missed its 120 s window (-200, or -500 in a failed round), and a job with several
 * seats in one round answered them one after another, the later ones past the round's deadline.
 *
 * The job's bridge task is `async="true"` (chainlink-node/basicJobSpec). The node then adds a
 * `responseURL` to the request (its [WebServer] BridgeResponseURL plus /v2/resume/<task id>). For a
 * commit (mode 1) this adapter answers `{"pending": true}` at once, which suspends the run and
 * frees the job, evaluates in the background, and resumes the run with a PATCH to that URL:
 * `{"value": <the answer it would have returned>}` or `{"error": "..."}`. A reveal (mode 2), a
 * health call, and any request without a responseURL (a node without BridgeResponseURL, an older
 * job) are answered synchronously, as before.
 *
 * Evaluations no longer queue in the node, so they queue here: at most EA_MAX_CONCURRENT_EVALUATIONS
 * (10 by default: a node has up to 10 jobs, and before this each ran its own evaluation) run at once,
 * the rest wait in arrival order. Review 2026-12-01 on the queue:
 *  - A request is stamped with its arrival time, which the handler takes as its start: the
 *    code-review deadline runs from receipt, not from when a slot came free.
 *  - A request that has waited longer than EA_MAX_QUEUE_WAIT_MS (120 s by default) is not evaluated:
 *    its run is resumed with an error. The adapter is not told a round's deadline, but the shortest
 *    round is 300 s and an evaluation takes one to four minutes, so a commit started that late lands
 *    after its round; evaluating it would spend model calls for nothing and hold a slot that a
 *    fresh request could use.
 *  - At most EA_MAX_QUEUED_EVALUATIONS (10 x the concurrency by default: 100) wait. Past that a
 *    commit is refused at once (the caller answers 503, the run fails), so a requester sending many
 *    rounds cannot grow this process's memory. It is a bound on memory, not the judge of what can
 *    still be in time: that is EA_MAX_QUEUE_WAIT_MS, which knows how fast the slots turn over. The
 *    default was 3 x until the testnet run of 2026-12-14: eight rounds at once put 48 commits on
 *    one node's ten jobs, the 8 past 10 running + 30 waiting were refused, and two rounds failed,
 *    while the 40 taken were all answered within 21 s (about 5 s an evaluation). A refused seat
 *    and one that waited too long cost the arbiter the same, so a queue place is never the worse
 *    choice; a waiting request holds only its small JSON body.
 *  - An evaluation has EA_MAX_EVALUATION_MS (900 s by default, counted from the request's arrival;
 *    0 = no limit) to answer. The longest honest one is a code review, 780 s. Past that its run is
 *    resumed with an error and its slot is freed (review 2026-12-02: a manifest that keeps the
 *    adapter fetching held a slot for hours, and ten of them stopped every commit). The work itself
 *    cannot be interrupted, so it is told its deadline and starts no further download after it
 *    (services/cidFetchCache.js); whatever it returns later is dropped.
 *  - Since 2026-12-24 the aggregator sends a round's deadline with each request (data.request.deadline, unix
 *    seconds; dispatcher TODO item 16). An evaluation is given up at that deadline at the latest,
 *    and a code review's own deadline follows it (codeReview/time.js deadlineMsFor): shorter when
 *    the round leaves less than 780 s, longer, up to CODE_REVIEW_MAX_DEADLINE_MS, when it leaves
 *    more. A suspended run is cut by no limit of the job or the node (measured on the 2.23.0 binary,
 *    installer/tests/job-timeouts.integration.sh), so nothing else has to change for a long round.
 *    For such a request the limit above is at least that ceiling plus the commit reserve and a
 *    minute; a request without a deadline keeps EA_MAX_EVALUATION_MS.
 */

const { COMMIT_RESERVE_MS, roundDeadlineAt, maxDeadlineFromEnv } = require('../codeReview/time');

/** What the 900 s default has over the 780 s deadline and its 60 s commit reserve. */
const EVALUATION_MARGIN_MS = 60_000;
const RESUME_PATH = /^\/(?:.*\/)?v2\/resume\/[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$/;
const DEFAULT_MAX_CONCURRENT = 10;
const DEFAULT_MAX_QUEUE_WAIT_MS = 120_000;
const DEFAULT_MAX_EVALUATION_MS = 900_000;
const QUEUE_FACTOR = 10;
const RESUME_TRIES = 6;
const GIVEN_UP = Symbol('given up');

function maxConcurrentFromEnv(env = process.env) {
  const n = Number(env.EA_MAX_CONCURRENT_EVALUATIONS);
  return Number.isInteger(n) && n >= 1 ? n : DEFAULT_MAX_CONCURRENT;
}

/** How long a queued commit may wait for a slot before it is given up, in ms (0 = no limit). */
function maxQueueWaitFromEnv(env = process.env) {
  if (env.EA_MAX_QUEUE_WAIT_MS === undefined || env.EA_MAX_QUEUE_WAIT_MS === '') return DEFAULT_MAX_QUEUE_WAIT_MS;
  const n = Number(env.EA_MAX_QUEUE_WAIT_MS);
  return Number.isInteger(n) && n >= 0 ? n : DEFAULT_MAX_QUEUE_WAIT_MS;
}

/** How long an evaluation may take from its request's arrival before it is given up, in ms (0 = no limit). */
function maxEvaluationFromEnv(env = process.env) {
  const unset = env.EA_MAX_EVALUATION_MS === undefined || env.EA_MAX_EVALUATION_MS === '';
  const n = Number(env.EA_MAX_EVALUATION_MS);
  const limit = !unset && Number.isInteger(n) && n >= 0 ? n : DEFAULT_MAX_EVALUATION_MS;
  return limit;
}

/**
 * The same limit for a request that carries its round's deadline: never below what a code review
 * may take in a long round (CODE_REVIEW_MAX_DEADLINE_MS, 7,140 s by default), plus the commit
 * reserve and the margin the 900 s has over the 780 s deadline. The round's own deadline ends such
 * an evaluation sooner in any case; a request without one keeps EA_MAX_EVALUATION_MS, since nothing
 * else bounds it. 0 = no limit, as there.
 */
function maxRoundEvaluationFromEnv(env = process.env, maxEvaluationMs = maxEvaluationFromEnv(env)) {
  if (maxEvaluationMs === 0) return 0;
  return Math.max(maxEvaluationMs, maxDeadlineFromEnv(env, 0) + COMMIT_RESERVE_MS + EVALUATION_MARGIN_MS);
}

/** How many commits may wait for a slot. */
function maxQueuedFromEnv(env = process.env, maxConcurrent = maxConcurrentFromEnv(env)) {
  const n = Number(env.EA_MAX_QUEUED_EVALUATIONS);
  return Number.isInteger(n) && n >= 0 && env.EA_MAX_QUEUED_EVALUATIONS !== '' ? n : QUEUE_FACTOR * maxConcurrent;
}

/** The URL to resume a run at, or null when `value` is not one this adapter will call. */
function resumeUrl(value, env = process.env) {
  if (typeof value !== 'string' || value.trim() === '') return null;
  let url;
  try { url = new URL(value); } catch { return null; }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') return null;
  if (!RESUME_PATH.test(url.pathname) || url.search || url.hash || url.username || url.password) return null;
  // EA_CHAINLINK_URL: where this adapter reaches its node, when that is not the address the node
  // gives for itself (BridgeResponseURL). Only the run's path is then taken from the request.
  const base = env.EA_CHAINLINK_URL;
  if (base) {
    try {
      const b = new URL(base);
      b.pathname = b.pathname.replace(/\/+$/, '') + url.pathname.slice(url.pathname.indexOf('/v2/resume/'));
      return b.toString();
    } catch { return null; }
  }
  return url.toString();
}

/**
 * @param {object} o
 * @param {(body: object, options: {receivedAt: number}) => Promise<object>} o.evaluate  the evaluate handler
 * @param {object} [o.logger]
 * @param {number} [o.maxConcurrent]
 * @param {number} [o.maxQueueWaitMs]  0 = a queued request never expires
 * @param {number} [o.maxQueued]
 * @param {number} [o.maxEvaluationMs]  0 = an evaluation is never given up
 * @param {() => number} [o.now]
 * @param {typeof fetch} [o.fetchImpl]
 * @param {(ms: number) => Promise<void>} [o.sleep]
 */
function createAsyncRuns({ evaluate, logger = null, env = process.env, maxConcurrent = maxConcurrentFromEnv(env), maxQueueWaitMs = maxQueueWaitFromEnv(env),
  maxQueued = maxQueuedFromEnv(env, maxConcurrent), maxEvaluationMs = maxEvaluationFromEnv(env), maxRoundEvaluationMs = maxRoundEvaluationFromEnv(env, maxEvaluationMs), fetchImpl = (...a) => fetch(...a), sleep = (ms) => new Promise((r) => setTimeout(r, ms)), now = () => Date.now() }) {
  const waiting = [];
  let running = 0;
  const counters = { deferred: 0, resumed: 0, resumeFailed: 0, maxQueued: 0, expired: 0, refused: 0, timedOut: 0 };
  const log = (level, message) => { if (logger && logger[level]) logger[level](message); };

  /** Is this a commit request the node asked to be answered asynchronously? */
  function shouldDefer(body) {
    if (env.EA_ASYNC_COMMITS === '0') return false;       // an operator's switch: always synchronous
    const cid = body && body.data && body.data.cid;
    return typeof cid === 'string' && cid.startsWith('1:') && resumeUrl(body.responseURL, env) !== null;
  }

  async function resume(url, payload, id) {
    for (let attempt = 1; attempt <= RESUME_TRIES; attempt++) {
      try {
        const res = await fetchImpl(url, { method: 'PATCH', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload), signal: AbortSignal.timeout(15_000) });
        if (res.ok) { counters.resumed++; return true; }
        // 4xx/5xx from the node: the run is unknown or already finished (a restart, a cancelled
        // run), or the node is not ready yet. Only the latter is worth another try.
        const text = await res.text().catch(() => '');
        log('warn', `[async ${id}] the node answered ${res.status} to the resume (try ${attempt}): ${text.slice(0, 200)}`);
        if (res.status >= 400 && res.status < 500 && res.status !== 408 && res.status !== 429) break;
      } catch (error) {
        log('warn', `[async ${id}] could not reach the node to resume the run (try ${attempt}): ${String(error && error.message).slice(0, 160)}`);
      }
      if (attempt < RESUME_TRIES) await sleep(Math.min(1000 * 2 ** (attempt - 1), 15_000));
    }
    counters.resumeFailed++;
    log('error', `[async ${id}] the run was not resumed: its answer is lost (no commit for this seat)`);
    return false;
  }

  async function work(body, url, receivedAt) {
    const id = (body && body.id) || 'unknown';
    let payload;
    try {
      const { responseURL, ...request } = body;          // the handler sees the request as a synchronous one
      let result;
      if (maxEvaluationMs > 0) {
        // Nothing counts after the round's deadline, when the request carries one: the evaluation is
        // given up there at the latest.
        const roundAt = roundDeadlineAt(request.data, receivedAt);
        const deadlineAt = roundAt === null ? receivedAt + maxEvaluationMs : Math.min(receivedAt + Math.max(maxEvaluationMs, maxRoundEvaluationMs), roundAt);
        // Downloads keep the shorter limit, long round or not: after it no further download starts
        // (services/cidFetchCache.js), so a manifest that keeps the adapter fetching (review
        // 2026-12-02) holds its slot no longer in a long round than in a short one. What a long round
        // adds is time for the runner and the jury, which have their own deadlines.
        const fetchDeadlineAt = Math.min(receivedAt + maxEvaluationMs, deadlineAt);
        const evaluation = evaluate(request, { receivedAt, deadlineAt: fetchDeadlineAt, deferred: true });   // an async function: it does not throw here
        Promise.resolve(evaluation).catch(() => {});        // a late failure of a given-up evaluation is not unhandled
        let timer;
        const late = new Promise((resolve) => { timer = setTimeout(() => resolve(GIVEN_UP), Math.max(0, deadlineAt - now())); });
        try { result = await Promise.race([evaluation, late]); } finally { clearTimeout(timer); }
        if (result === GIVEN_UP) {
          counters.timedOut++;
          log('error', deadlineAt === roundAt
            ? `[async ${id}] no answer by the round's deadline, ${Math.round((roundAt - receivedAt) / 1000)} s after the request arrived: given up, its slot is freed (no commit for this seat)`
            : `[async ${id}] no answer ${Math.round(maxEvaluationMs / 1000)} s after the request arrived (EA_MAX_EVALUATION_MS): given up, its slot is freed (no commit for this seat)`);
          await resume(url, { error: 'The evaluation took too long' }, id);
          return;
        }
      } else {
        result = await evaluate(request, { receivedAt, deferred: true });
      }
      // what a synchronous answer with an error status does to the run: the bridge task fails
      if (result && (result.statusCode || 200) >= 400) payload = { error: String(result.error || `the adapter answered ${result.statusCode}`).slice(0, 500) };
      else payload = { value: result };
    } catch (error) {
      payload = { error: 'Evaluation failed' };
    }
    await resume(url, payload, id);
  }

  function pump() {
    while (running < maxConcurrent && waiting.length > 0) {
      const job = waiting.shift();
      const waited = now() - job.receivedAt;
      if (maxQueueWaitMs > 0 && waited > maxQueueWaitMs) {
        // too late to be worth evaluating: fail the run instead (it does not take a slot)
        const id = (job.body && job.body.id) || 'unknown';
        counters.expired++;
        log('warn', `[async ${id}] waited ${Math.round(waited / 1000)} s for a slot, over the ${Math.round(maxQueueWaitMs / 1000)} s limit: not evaluated (no commit for this seat). Raise EA_MAX_CONCURRENT_EVALUATIONS if this node has the capacity.`);
        resume(job.url, { error: 'The arbiter was busy: the request waited too long to be evaluated' }, id).catch(() => {});
        continue;
      }
      running++;
      work(job.body, job.url, job.receivedAt).catch(() => {}).finally(() => { running--; pump(); });
    }
  }

  /**
   * Take a commit request for background evaluation. The caller answers `{pending: true}`, or, when
   * this returns null (every slot is busy and the queue is full), an error: the request is not taken.
   */
  function defer(body) {
    const url = resumeUrl(body.responseURL, env);
    if (!url) throw new Error('not an asynchronous request');
    if (running >= maxConcurrent && waiting.length >= maxQueued) {
      counters.refused++;
      log('warn', `[async ${(body && body.id) || 'unknown'}] refused: ${running} evaluations are running and ${waiting.length} are waiting (EA_MAX_QUEUED_EVALUATIONS=${maxQueued})`);
      return null;
    }
    counters.deferred++;
    waiting.push({ body, url, receivedAt: now() });
    counters.maxQueued = Math.max(counters.maxQueued, waiting.length);
    if (waiting.length > maxConcurrent) log('warn', `[async] ${waiting.length} evaluations are waiting behind ${running} running (EA_MAX_CONCURRENT_EVALUATIONS=${maxConcurrent})`);
    pump();
    return { jobRunID: (body && body.id) || 'unknown', pending: true };
  }

  return { shouldDefer, defer, stats: () => ({ ...counters, running, queued: waiting.length, maxConcurrent, queueLimit: maxQueued, maxQueueWaitMs, maxEvaluationMs }) };
}

module.exports = { createAsyncRuns, resumeUrl, maxConcurrentFromEnv, maxQueueWaitFromEnv, maxQueuedFromEnv, maxEvaluationFromEnv, maxRoundEvaluationFromEnv, DEFAULT_MAX_EVALUATION_MS, DEFAULT_MAX_CONCURRENT, DEFAULT_MAX_QUEUE_WAIT_MS };
