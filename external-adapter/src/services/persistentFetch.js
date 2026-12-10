/**
 * Keep trying an IPFS fetch for a while before giving up.
 *
 * @verdikta/common's fetch gives up after a few fast sweeps of the gateways: with every gateway
 * answering at once (429, 503, 404) that is 3 to 5 seconds. The adapter then declined the round
 * ("unreachable"), which uses up the seat for good; and since a node's jobs share one fetch, all of
 * its seats declined together. A four-second gateway blip could so end a round, and with blame 2
 * fail a hunter's submission for good (review 2026-12-01). A decline is for what will not get better
 * by retrying within the round (utils/decline.js), so the fetch is retried here, with backoff, until
 * EA_FETCH_PERSIST_MS (60 s by default) has passed since its first attempt. What retrying cannot
 * change is not retried: content proven too large, and a request the gateways call malformed.
 *
 * The wait is inside the shared fetch (services/cidFetchCache.js), so jobs asking for one CID wait
 * together and send one request stream.
 */

const DEFAULT_PERSIST_MS = 60_000;
const FIRST_DELAY_MS = 2_000;
const MAX_DELAY_MS = 10_000;

function persistMsFromEnv(env = process.env) {
  const raw = env.EA_FETCH_PERSIST_MS;
  if (raw === undefined || raw === null || String(raw).trim() === '') return DEFAULT_PERSIST_MS;
  const n = Number(raw);
  return Number.isInteger(n) && n >= 0 ? n : DEFAULT_PERSIST_MS;
}

/** An error no later attempt can change (looked for down the cause chain). */
function isFinal(error) {
  for (let e = error, depth = 0; e && depth < 4; e = e.cause, depth++) {
    if (e.code === 'IPFS_TOO_LARGE' || e.deterministic === true || e.proven === true) return true;
    if (e.name === 'UnsafeEvidenceError') return true;
  }
  return false;
}

/**
 * Was the fetch stopped by the gateways themselves being busy or broken (429, 5xx), not by the
 * content being absent? After such a failure nothing is known about the content.
 */
function isGatewayTrouble(error) {
  for (let e = error, depth = 0; e && depth < 4; e = e.cause, depth++) {
    const m = typeof e.message === 'string' ? e.message : '';
    if (/status:? ?(429|5\d\d)\b|too many requests|rate.?limit/i.test(m)) return true;
  }
  return false;
}

/** What one gateway said, in the fewest words: `{ host, status }` for an HTTP answer, else `{ host, code }`. */
function gatewayOutcome(gateway, error) {
  let host = String(gateway).slice(0, 200);
  try { host = new URL(String(gateway)).host; } catch { /* not a URL: the text as it is */ }
  const message = error && typeof error.message === 'string' ? error.message : '';
  const status = /^HTTP error! status: (\d{3})$/.exec(message);
  if (status) return { host, status: Number(status[1]) };
  if (error && error.name === 'AbortError') return { host, code: 'TIMEOUT' };
  return { host, code: error && typeof error.code === 'string' ? error.code.slice(0, 40) : 'ERROR' };
}

/**
 * Record what every gateway answered while a persistent fetch runs (review 2026-12-09, second
 * round). @verdikta/common 1.10.0-beacon.1's fetch error carries only the LAST gateway's error of
 * its last sweep, so "dweb.link said 410" looked the same whether the other gateways had said 404
 * too or had been rate-limited, and a decline blamed the submission on one gateway's word
 * (utils/decline.js). The client's `_tryGateway` (one gateway, one CID) is wrapped on the instance:
 * the adapter pins common exactly, and where the method is not there nothing is recorded and
 * decline.js keeps its older rule. From 1.10.0-beacon.2 the error carries `gateways` itself.
 *
 * Per CID the LATEST outcome of each gateway is kept: a gateway that was rate-limited and then
 * skipped while it cooled down still counts as rate-limited.
 * @returns {{ begin(cid: string): void, end(cid: string): Array<{host: string, status?: number, code?: string}>|null }|null}
 */
function recordGatewayOutcomes(client) {
  if (!client || typeof client._tryGateway !== 'function') return null;
  const running = new Map(); // cid -> Map(host -> outcome)
  const original = client._tryGateway;
  client._tryGateway = async function recordedTryGateway(args) {
    const record = (error) => {
      const byHost = args && running.get(String(args.cid));
      if (!byHost) return;
      const outcome = gatewayOutcome(args.gateway, error);
      byHost.delete(outcome.host);
      byHost.set(outcome.host, outcome);
    };
    let result;
    try {
      result = await original.apply(this, arguments);
    } catch (error) {
      record(error);
      throw error;
    }
    if (result && !result.buffer && result.error) record(result.error);
    return result;
  };
  return {
    begin(cid) { running.set(String(cid), new Map()); },
    end(cid) {
      const byHost = running.get(String(cid));
      running.delete(String(cid));
      return byHost ? [...byHost.values()] : null;
    }
  };
}

function attachGatewayOutcomes(error, outcomes) {
  // Nothing recorded means the fetch never reached `_tryGateway` (another client, a refusal before
  // any gateway was asked): not known, so nothing is attached and decline.js keeps its older rule.
  if (!outcomes || outcomes.length === 0 || !error || typeof error !== 'object') return;
  try {
    Object.defineProperty(error, 'gatewayOutcomes', { value: outcomes, enumerable: false, configurable: true });
  } catch { /* a frozen error: nothing is attached, and decline.js keeps its older rule */ }
}

/**
 * @param {(cid: string) => Promise<any>} fetcher
 * @param {object} [o]
 * @param {number} [o.persistMs] how long to keep trying, from the first attempt (0: one attempt)
 * @param {object} [o.logger]
 * @param {() => number} [o.now]
 * @param {(ms: number) => Promise<void>} [o.sleep]
 * @param {object|null} [o.recorder] from recordGatewayOutcomes: the error this gives up with then
 *   carries `gatewayOutcomes`, each gateway's latest answer over all the attempts
 * @returns {(cid: string) => Promise<any>}
 */
function persistentFetch(fetcher, { persistMs = persistMsFromEnv(), logger = null, now = Date.now, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), recorder = null } = {}) {
  return async function fetchPersistently(cid) {
    const start = now();
    let delay = FIRST_DELAY_MS;
    if (recorder) recorder.begin(cid);
    for (let attempt = 1; ; attempt++) {
      try {
        const content = await fetcher(cid);
        if (recorder) recorder.end(cid);
        return content;
      } catch (error) {
        const left = persistMs - (now() - start);
        if (isFinal(error) || left <= 0) {
          if (recorder) attachGatewayOutcomes(error, recorder.end(cid));
          throw error;
        }
        const wait = Math.min(delay, left);
        if (logger && logger.warn) {
          logger.warn(`IPFS fetch of ${String(cid).slice(0, 80)} failed (try ${attempt}): ${String(error && error.message).slice(0, 160)}; trying again in ${wait} ms, for up to ${Math.round(left / 1000)} s more`);
        }
        await sleep(wait);
        delay = Math.min(delay * 2, MAX_DELAY_MS);
      }
    }
  };
}

module.exports = { persistentFetch, persistMsFromEnv, isFinal, isGatewayTrouble, recordGatewayOutcomes, gatewayOutcome, DEFAULT_PERSIST_MS };
