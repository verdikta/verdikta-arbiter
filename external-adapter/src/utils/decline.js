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
  UNREACHABLE: 1, // every gateway asked answered that the content is not there (404, 410), after the adapter kept trying (60 s by default)
  TOO_LARGE: 2    // the CID's own root block declares a file over the IPFS byte cap (proven)
});
// Until 2026-12-06 mode 1 was every fetch failure that was not a 429 or 5xx, timeouts and refused
// connections included, and mode 2 any download over the cap. A decline that blames the submission
// costs a hunter the round's unspent prepay and the submission itself, and arbiters share their
// default gateways: one outage could reach the half-of-K quorum with nobody at fault. So a decline
// now needs evidence about the CONTENT: a gateway saying it is absent, or the CID proving its size.
// A timeout, a refused or reset connection, a body that could not be verified, a download that
// merely passed the cap: none of these says the content is absent or too large. The run stays
// errored, the round may fail for want of commits, and the hunter may run it again. The price is
// that content which is truly absent usually shows as a timeout or a 504 on IPFS and is then not
// declined: it costs the round its base fees and is not held against the submission. The numbers
// keep their meaning (narrower), so an arbiter on the older rule only declines more often.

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

/** Proven by the CID itself (@verdikta/common sets `proven` only from a verified root block). */
function isProvenTooLarge(error) {
  for (let e = error, depth = 0; e && depth < 4; e = e.cause, depth++) {
    if (e.code === 'IPFS_TOO_LARGE' && e.proven === true) return true;
  }
  return false;
}

/** Did a gateway answer that the content is not there? */
function isNotFound(error) {
  for (let e = error, depth = 0; e && depth < 4; e = e.cause, depth++) {
    const m = typeof e.message === 'string' ? e.message : '';
    if (/status:? ?(404|410)\b/i.test(m)) return true;
  }
  return false;
}

/**
 * What each gateway answered, when the failed fetch says so: `gatewayOutcomes` (recorded by
 * services/persistentFetch.js over all its attempts, each gateway's latest answer) or, from
 * @verdikta/common 1.10.0-beacon.2, the fetch error's own `gateways`. Null when neither is there.
 */
function gatewayAnswers(error) {
  for (let e = error, depth = 0; e && depth < 4; e = e.cause, depth++) {
    if (Array.isArray(e.gatewayOutcomes)) return e.gatewayOutcomes;
  }
  for (let e = error, depth = 0; e && depth < 4; e = e.cause, depth++) {
    if (Array.isArray(e.gateways)) return e.gateways;
  }
  return null;
}

/**
 * Review 2026-12-09, second round: the cause chain holds only the LAST gateway's error
 * (@verdikta/common's sweep keeps no other), so one gateway answering 410 after the others had been
 * rate-limited or had timed out was "the content is not there", and the same answers in another
 * order were not. Gateway trouble is never evidence (above), wherever in the sweep it was. So when
 * the per-gateway answers are known, a decline needs not-found (404, 410) as the latest answer of
 * EVERY gateway that was asked, and at least one gateway asked. This only narrows: it is checked
 * after the two tests on the cause chain, never in their place.
 *
 * The limit that remains: when the answers are not known (a fetch that did not go through the
 * adapter's recording wrapper, a client without `_tryGateway`), the last gateway's error decides,
 * as before.
 */
function everyAskedGatewaySaysNotFound(error) {
  const answers = gatewayAnswers(error);
  if (answers === null) return true; // not known: the older rule stands
  return answers.length > 0 && answers.every((answer) => answer && (answer.status === 404 || answer.status === 410));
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
  if (isProvenTooLarge(error)) return [blame, MODE.TOO_LARGE];
  // Gateways that are rate-limiting or failing (429, 5xx) say nothing about the content: it may be
  // there. That is this arbiter's side of the wire, a provider outage, so the run stays errored
  // (the rule above) and nobody is blamed, whatever another gateway said.
  if (isGatewayTrouble(error)) return null;
  // "Unreachable" is for content a gateway looked for and said it does not have, after the
  // adapter kept trying (services/persistentFetch.js). Anything else is not evidence (above).
  return isNotFound(error) && everyAskedGatewaySaysNotFound(error) ? [blame, MODE.UNREACHABLE] : null;
}

module.exports = { BLAME, MODE, markFetchFailure, declineFor };
