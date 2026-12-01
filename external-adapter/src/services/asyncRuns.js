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
 * (6 by default) run at once, the rest wait in arrival order.
 */

const RESUME_PATH = /^\/(?:.*\/)?v2\/resume\/[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$/;
const DEFAULT_MAX_CONCURRENT = 6;
const RESUME_TRIES = 6;

function maxConcurrentFromEnv(env = process.env) {
  const n = Number(env.EA_MAX_CONCURRENT_EVALUATIONS);
  return Number.isInteger(n) && n >= 1 ? n : DEFAULT_MAX_CONCURRENT;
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
 * @param {(body: object) => Promise<object>} o.evaluate  the evaluate handler
 * @param {object} [o.logger]
 * @param {number} [o.maxConcurrent]
 * @param {typeof fetch} [o.fetchImpl]
 * @param {(ms: number) => Promise<void>} [o.sleep]
 */
function createAsyncRuns({ evaluate, logger = null, maxConcurrent = maxConcurrentFromEnv(), fetchImpl = (...a) => fetch(...a), sleep = (ms) => new Promise((r) => setTimeout(r, ms)), env = process.env }) {
  const waiting = [];
  let running = 0;
  const counters = { deferred: 0, resumed: 0, resumeFailed: 0, maxQueued: 0 };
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

  async function work(body, url) {
    const id = (body && body.id) || 'unknown';
    let payload;
    try {
      const { responseURL, ...request } = body;          // the handler sees the request as a synchronous one
      const result = await evaluate(request);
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
      running++;
      work(job.body, job.url).catch(() => {}).finally(() => { running--; pump(); });
    }
  }

  /** Take a commit request for background evaluation. The caller answers `{pending: true}`. */
  function defer(body) {
    const url = resumeUrl(body.responseURL, env);
    if (!url) throw new Error('not an asynchronous request');
    counters.deferred++;
    waiting.push({ body, url });
    counters.maxQueued = Math.max(counters.maxQueued, waiting.length);
    if (waiting.length > maxConcurrent) log('warn', `[async] ${waiting.length} evaluations are waiting behind ${running} running (EA_MAX_CONCURRENT_EVALUATIONS=${maxConcurrent})`);
    pump();
    return { jobRunID: (body && body.id) || 'unknown', pending: true };
  }

  return { shouldDefer, defer, stats: () => ({ ...counters, running, queued: waiting.length, maxConcurrent }) };
}

module.exports = { createAsyncRuns, resumeUrl, maxConcurrentFromEnv, DEFAULT_MAX_CONCURRENT };
