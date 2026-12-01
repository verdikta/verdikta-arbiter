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

/**
 * @param {(cid: string) => Promise<any>} fetcher
 * @param {object} [o]
 * @param {number} [o.persistMs] how long to keep trying, from the first attempt (0: one attempt)
 * @param {object} [o.logger]
 * @param {() => number} [o.now]
 * @param {(ms: number) => Promise<void>} [o.sleep]
 * @returns {(cid: string) => Promise<any>}
 */
function persistentFetch(fetcher, { persistMs = persistMsFromEnv(), logger = null, now = Date.now, sleep = (ms) => new Promise((r) => setTimeout(r, ms)) } = {}) {
  return async function fetchPersistently(cid) {
    const start = now();
    let delay = FIRST_DELAY_MS;
    for (let attempt = 1; ; attempt++) {
      try {
        return await fetcher(cid);
      } catch (error) {
        const left = persistMs - (now() - start);
        if (isFinal(error) || left <= 0) throw error;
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

module.exports = { persistentFetch, persistMsFromEnv, isFinal, isGatewayTrouble, DEFAULT_PERSIST_MS };
