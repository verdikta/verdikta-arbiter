/**
 * Declines: "I cannot evaluate this", answered in place of a commit.
 *
 * In mode 1 (commit) the bridge returns `aggregatedScore: [blame, mode]` with an empty
 * `justificationCid`; the node job submits it as it submits a commit, and ReputationAggregator
 * reads a two-value answer with no CID as a decline. When half of a round's K seats decline
 * with the same blame AND mode, the round ends at once and its requester can read why. With
 * blame 2 the requester's unspent prepay is not refunded and the bounty escrow fails the
 * submission for good, so a hunter cannot keep its work offline whenever it dislikes the
 * seats drawn and try again (jury shopping). Owner decision 2026-11-28.
 *
 * BLAME is fixed by the aggregator. MODE is this code's own: the aggregator only compares it,
 * so a new mode needs no contract change. Rules for adding one:
 *  - keep modes few and coarse, and decide them in a fixed order from the first failing input
 *    in CID order: arbiters that see the same thing must give the same answer, or no quorum forms;
 *  - never reuse or renumber a mode;
 *  - a decline uses up the seat's commit request, so decline only what will not get better by
 *    retrying within the round. A provider outage or an internal error stays an errored run.
 *
 * What is NOT a decline: a submission that is there but malformed or over the work limits
 * (a deterministic zero-score verdict, utils/bcidValidation.js): that is a judgement on the work.
 */
const BLAME = Object.freeze({
  NONE: 0,        // nobody's, or this arbiter's own side
  QUESTION: 1,    // the request's first CID: the question (a bounty creator's evaluation package)
  SUBMISSION: 2   // the request's second CID: the submitted material (a hunter's work)
});

const MODE = Object.freeze({
  UNREACHABLE: 1, // the archive was not found on IPFS, after the adapter kept trying (60 s by default)
  TOO_LARGE: 2    // the download passed the IPFS byte cap (not proven from the root block)
});

const { isGatewayTrouble } = require('../services/persistentFetch');

const FETCH_FAILED = Symbol.for('verdikta.evidenceFetchFailedIndex');

/** Mark `error` as the failed fetch of the request's `index`-th CID (0 = the question). */
function markFetchFailure(error, index) {
  if (error && (typeof error === 'object' || typeof error === 'function')) {
    try {
      Object.defineProperty(error, FETCH_FAILED, { value: index, enumerable: false, configurable: true });
    } catch { /* a frozen error: not declined */ }
  }
  return error;
}

function isTooLarge(error) {
  for (let e = error, depth = 0; e && depth < 3; e = e.cause, depth++) {
    if (e.code === 'IPFS_TOO_LARGE') return true;
  }
  return false;
}

/**
 * The decline for an error of a commit run, or null when the run should stay errored.
 * @returns {[number, number] | null} [blame, mode]
 */
function declineFor(error, env = process.env) {
  if (env.EA_DECLINE === '0') return null;   // an operator's switch: answer nothing, as before
  const index = error && (typeof error === 'object' || typeof error === 'function') ? error[FETCH_FAILED] : undefined;
  if (!Number.isInteger(index) || index < 0) return null;
  // CID 0 is the question and CID 1 the submitted work. Later CIDs are other material (a
  // stake-attestation claim's prior findings): nobody in the round is to blame for those.
  const blame = index === 0 ? BLAME.QUESTION : index === 1 ? BLAME.SUBMISSION : BLAME.NONE;
  if (isTooLarge(error)) return [blame, MODE.TOO_LARGE];
  // Gateways that are rate-limiting or failing (429, 5xx) say nothing about the content: it may be
  // there. That is this arbiter's side of the wire, a provider outage, so the run stays errored
  // (the rule above) and nobody is blamed. "Unreachable" is for content the gateways looked for
  // and did not find, after the adapter kept trying (services/persistentFetch.js).
  if (isGatewayTrouble(error)) return null;
  return [blame, MODE.UNREACHABLE];
}

module.exports = { BLAME, MODE, markFetchFailure, declineFor };
