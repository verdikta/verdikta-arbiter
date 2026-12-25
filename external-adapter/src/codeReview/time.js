/**
 * @fileoverview The single deadline of a code-review evaluation (design §11).
 *
 * The Chainlink job gives the adapter 840 s. The adapter keeps 60 s of that
 * for the commit, so its deadline is receipt + 780 s, and everything it calls
 * is told the time remaining when the call is sent: `deadline` to the runner,
 * `deadlineMs` to the AI Node. Nothing is retried once the jury could no longer
 * finish, and nothing is committed past the deadline.
 */

const { CodeReviewAbstain } = require('./errors');

/** The 840 s bridge timeout less the commit reserve. */
const DEFAULT_DEADLINE_MS = 780000;
/** Kept after the deadline for the commit: the response, the transaction. */
const COMMIT_RESERVE_MS = 60000;
/** The AI Node's own reserve for the justifier (ai-node/src/lib/code-review/deadline.ts). */
const JUSTIFIER_RESERVE_MS = 45000;
/** The least jury time worth a provider's bill. The AI Node refuses below 10 s; a juror with a full pack at effort high needs far more. */
const JUROR_FLOOR_MS = 60000;

/** The longest round the aggregator's fixed bound allows (AggregatorLib.MAX_TIMEOUT, one day). */
const MAX_ROUND_MS = 86400000;
/** A deadline further ahead than the longest round, plus this, is not a round's: it is ignored. */
const ROUND_DEADLINE_SLACK_MS = 3600000;

/**
 * The round's deadline, as the aggregator sends it with a request since 2026-12-24 (the CBOR
 * parameter `deadline`, unix seconds): the time after which an answer on chain is ignored. The job
 * passes the request's parameters on whole as data.request, beside the cid and aggId it names
 * (chainlink-node/basicJobSpec): a job cannot name a parameter that an older aggregator does not
 * send, and nothing a requester adds to its parameters may land where the adapter looks for anything
 * else (data.healthKey makes a request a health call). This reads data.request.deadline and nothing
 * more of it. Epoch ms, or null when the request carries none (an
 * aggregator from before that) or the value is not a plausible deadline: then the adapter works to
 * its own fixed deadline, as before. A deadline already past is returned as it is: that round is over.
 *
 * @param {object} data - the bridge request's data
 * @param {number} [now] - epoch ms
 * @returns {number|null}
 */
function roundDeadlineAt(data, now = Date.now()) {
  const request = data && data.request;
  const raw = request !== null && typeof request === 'object' && !Array.isArray(request) ? request.deadline : undefined;
  let seconds = null;
  if (typeof raw === 'number') seconds = raw;
  else if (typeof raw === 'string' && /^[0-9]{1,12}$/.test(raw)) seconds = Number(raw);
  if (!Number.isSafeInteger(seconds) || seconds < 1) return null;
  const at = seconds * 1000;
  return at > now + MAX_ROUND_MS + ROUND_DEADLINE_SLACK_MS ? null : at;
}

/**
 * The ceiling on one code-review commit when its round says there is time
 * (CODE_REVIEW_MAX_DEADLINE_MS, from receipt). By default the longest round the aggregator's
 * maxTimeout allows (7,200 s) less the commit reserve, so an arbiter serves a long round without
 * its operator doing anything (owner, 2026-12-24); an operator may set it lower, down to the fixed
 * deadline, or higher, up to one day less the commit reserve. Unset, or not such a number: the
 * default, and never below `floorMs`.
 */
const DEFAULT_MAX_DEADLINE_MS = 7200000 - COMMIT_RESERVE_MS;
function maxDeadlineFromEnv(env, floorMs = DEFAULT_DEADLINE_MS) {
  const fallback = Math.max(floorMs, DEFAULT_MAX_DEADLINE_MS);
  const text = env && typeof env.CODE_REVIEW_MAX_DEADLINE_MS === 'string' ? env.CODE_REVIEW_MAX_DEADLINE_MS.trim() : '';
  if (!/^[0-9]{1,8}$/.test(text)) return fallback;
  const value = Number(text);
  return value >= floorMs && value <= MAX_ROUND_MS - COMMIT_RESERVE_MS ? value : fallback;
}

/**
 * This request's budget from receipt (design §11, and dispatcher TODO item 16): the fixed deadline
 * when the round's is not known; otherwise the time to the round's deadline less the commit reserve,
 * and never more than the fixed deadline (a commit answered in place, which the bridge call waits
 * for) or the operator's ceiling (a commit answered asynchronously: its suspended run is cut by no
 * limit of the job or the node, installer/tests/job-timeouts.integration.sh). Zero when the round
 * leaves no time.
 *
 * @param {object} o
 * @param {number} o.deadlineMs - the fixed deadline (CODE_REVIEW_DEADLINE_MS)
 * @param {number} [o.maxDeadlineMs] - the ceiling (CODE_REVIEW_MAX_DEADLINE_MS)
 * @param {number} o.receivedAt - epoch ms
 * @param {number|null} [o.roundDeadlineAt] - epoch ms
 * @param {boolean} [o.deferred] - answered asynchronously
 * @returns {number}
 */
function deadlineMsFor({ deadlineMs, maxDeadlineMs, receivedAt, roundDeadlineAt: roundAt = null, deferred = false }) {
  if (roundAt === null || roundAt === undefined) return deadlineMs;
  const ceiling = deferred && Number.isFinite(maxDeadlineMs) ? Math.max(deadlineMs, maxDeadlineMs) : deadlineMs;
  return Math.max(0, Math.min(ceiling, Math.floor(roundAt - COMMIT_RESERVE_MS - receivedAt)));
}

/** Is an AI call worth making with this much left? Strictly more than the justifier's reserve and the floor. */
function juryWorthCalling(remainingMs) {
  return remainingMs > JUSTIFIER_RESERVE_MS + JUROR_FLOOR_MS;
}

/**
 * @param {object} o
 * @param {number} o.receivedAt - when the request reached the adapter, epoch ms
 * @param {number} o.deadlineMs - the budget from receipt
 * @param {() => number} [o.now]
 */
function createDeadline({ receivedAt, deadlineMs, now = Date.now }) {
  const at = receivedAt + deadlineMs;
  /** Whole milliseconds left: never below zero, and never above the budget if the clock steps back. */
  const remaining = () => Math.max(0, Math.min(deadlineMs, Math.floor(at - now())));
  const passed = () => now() > at;
  const expired = (what) => new CodeReviewAbstain('CODE_REVIEW_DEADLINE', `the ${deadlineMs} ms deadline passed before the ${what}; the arbiter abstains`);

  return {
    at,
    deadlineMs,
    remaining,
    passed,
    expired,
    assertOpen(what) {
      if (passed()) throw expired(what);
    },
    /**
     * A signal that fires at the deadline, or after `maxMs` when that is
     * sooner (`byDeadline` says which), and what stops it.
     */
    abortAtDeadline({ maxMs = Infinity } = {}) {
      const controller = new AbortController();
      const left = remaining();
      const timer = setTimeout(() => controller.abort(), Math.min(maxMs, left));
      return { signal: controller.signal, byDeadline: left <= maxMs, clear: () => clearTimeout(timer) };
    },
    /**
     * The work's own answer, or the deadline's abstention if it comes first.
     * The work itself is left alone: it may be another job's shared run.
     */
    race(work, what) {
      let timer;
      const limit = new Promise((_resolve, reject) => {
        timer = setTimeout(() => reject(expired(what)), remaining());
      });
      return Promise.race([work, limit]).finally(() => clearTimeout(timer));
    }
  };
}

module.exports = { DEFAULT_DEADLINE_MS, COMMIT_RESERVE_MS, JUSTIFIER_RESERVE_MS, JUROR_FLOOR_MS, MAX_ROUND_MS, DEFAULT_MAX_DEADLINE_MS, juryWorthCalling, createDeadline,
  roundDeadlineAt, maxDeadlineFromEnv, deadlineMsFor };
