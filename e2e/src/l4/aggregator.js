'use strict';

/**
 * The aggregator L4 talks to, in either protocol, behind one client.
 *
 * v1 (verdikta-dispatcher main, Base Sepolia 0xe8a3…): the request selects its oracles and sends the
 * commit requests itself; the arbiters' answers finish the round. L4 sends the request and reads.
 *
 * v2 (verdikta-dispatcher beacon, AGENTS.md §3): the request only escrows. Every later step is a
 * transaction that anyone may send, and nothing happens until someone does: drawJury from block B+2
 * (the requester earns the draw reward in the first 30 s), closeCommits once T+ has passed with at least
 * M commits and the M+-th has not come, promote from block C+2. L4 is the requester and nobody else is
 * bound to send them, so it drives its own round: at each poll it reads getRoundInfo and sends the one
 * step that is due, estimating first, so a step someone else already sent (or one not due yet) costs
 * nothing. It never sends settle: that applies the round's outcomes to the arbiters' scores, and the
 * next request settles due rounds anyway (the run prints the command). isFailed is true only once a
 * round is settled, so a round past its deadline without a result counts as failed here.
 *
 * The protocol is named (config.l4.protocol, L4_PROTOCOL, --protocol) and the aggregator must answer
 * that interface's maxTotalFee before anything is sent: an address of the other protocol is refused,
 * not half-used. The repository secret AGGREGATOR_ADDRESS predates v2 and names v1's: only a v1 run
 * reads it.
 */

const { ethers } = require('ethers');
const { requestArgs } = require('./helpers');
const { readReveals, readRevealsV2 } = require('./reveals');

const PROTOCOLS = Object.freeze(['v1', 'v2']);

// Matches verdikta-dispatcher main reputationBasedAggregator/contracts/ReputationAggregator.sol (v1).
const V1_ABI = Object.freeze([
  'function requestAIEvaluationWithApproval(string[] cids, string addendumText, uint256 alpha, uint256 maxOracleFee, uint256 estimatedBaseCost, uint256 maxFeeScaling, uint64 requestedClass) payable returns (bytes32)',
  'function getEvaluation(bytes32 aggRequestId) view returns (uint256[] scores, string justificationCID, bool exists)',
  'function isFailed(bytes32 aggRequestId) view returns (bool)',
  'function maxTotalFee(uint256 requestedMaxOracleFee) view returns (uint256)',
  'function responseTimeoutSeconds() view returns (uint256)',
  'function getAggregationStatus(bytes32 aggId) view returns (bool isComplete, bool failed, bool commitPhaseComplete, uint256 commitExpected, uint256 commitReceived, uint256 responseCount, uint256 requiredN, uint256 clusterP, address requester, uint256 startTimestamp)',
  'event RequestAIEvaluation(bytes32 indexed aggRequestId, string[] cids)',
  'event NewOracleResponseRecorded(bytes32 requestId, uint256 pollIndex, bytes32 indexed aggRequestId, address operator)',
]);

// Matches verdikta-dispatcher beacon reputationBasedAggregator/contracts/ReputationAggregator.sol (v2);
// every selector and event here was found in the bytecode deployed at 0x6EC2…2033 (2026-12-19).
const V2_ABI = Object.freeze([
  'function requestAIEvaluationWithApproval(string[] cids, string addendumText, uint256 alpha, uint256 maxFee, uint256 minFee, uint256 estimatedBaseCost, uint256 maxFeeBasedScalingFactor, uint64 requestedClass, bool withBeacons, (uint8 K, uint8 M, uint8 N, uint8 P, uint40 timeout) jury) payable returns (bytes32)',
  'function maxTotalFee(uint256 maxFee, uint256 minFee, bool withBeacons, uint8 K, uint8 P) view returns (uint256)',
  'function ethOwed(address payee) view returns (uint256)',
  'function drawJury(bytes32 aggId)',
  'function closeCommits(bytes32 aggId)',
  'function promote(bytes32 aggId)',
  'function getEvaluation(bytes32 aggId) view returns (uint256[] scores, string justificationCID, bool exists)',
  'function getRoundInfo(bytes32 aggId) view returns (uint8 phase, uint256 requestBlock, bytes32 sealedHash, uint256 closeBlock, uint256 received, uint256 baseFees, uint256 bonuses, uint256 rewards, uint256 deadline, uint256 windowEnd, uint256 commits, uint256 requestTime)',
  'function getJury(bytes32 aggId) view returns (uint8 K, uint8 M, uint8 N, uint8 P, uint40 timeout)',
  'function getSlot(bytes32 aggId, uint256 i) view returns ((address oracle, uint96 fee, bytes32 key, address payee, uint40 committedAt, uint8 flags, uint8 qcode, bytes32 commitHash) v)',
  'function isFailed(bytes32 aggId) view returns (bool)',
  'event RequestAIEvaluation(bytes32 indexed aggRequestId, string[] cids)',
  'event RevealReceived(bytes32 indexed aggRequestId, uint256 pollIndex, bool late, uint8 qcode)',
  // so a revert reads as its name (BadJury, TooEarly, …), not as "unknown custom error"
  ...['BadInput', 'BadJury', 'KeeperNotSet', 'InsufficientPayment', 'BadSelectionCount', 'UnknownRequest', 'NotDue', 'WrongPhase',
    'TooEarly', 'SeedExpired', 'DrawExpired', 'OutOfGas', 'EnforcedPause'].map((name) => `error ${name}()`),
]);

/** v2 round phases (ReputationAggregator PH_*). */
const PHASE = Object.freeze({ DRAW: 1, BEACON: 2, COMMIT: 3, CLOSING: 4, REVEAL: 5, FINAL: 6, SETTLED: 7, FAILED: 8, CANCELLED: 9 });
const PHASE_NAME = Object.freeze(Object.fromEntries(Object.entries(PHASE).map(([name, n]) => [n, name.toLowerCase()])));

/** A promoted arbiter always has revealWindow (120 s) and a late close 30 s more: draw + timeout + 150 s. */
const ROUND_TAIL_SECONDS = 150;
/** Polls while a step is due within seconds (the draw from B+2 or once the beacons are in, promote from C+2). */
const STEP_POLL_MS = 3000;

/** Why a call reverted: the contract's own error name where the ABI knows it, else the node's words. */
function revertReason(err) {
  const name = err && err.revert && err.revert.name;
  if (name && name !== 'Error' && name !== 'Panic') return name;
  return (err && (err.shortMessage || err.message)) || String(err);
}

/**
 * --protocol, then L4_PROTOCOL, then config.l4.protocol, then v1 (a config that names none is from
 * before v2).
 * @returns {'v1'|'v2'}
 */
function resolveProtocol({ cli, env, config }) {
  const raw = [cli, env, config].find((v) => v !== undefined && v !== null && String(v).trim() !== '');
  const protocol = raw === undefined ? 'v1' : String(raw).trim().toLowerCase();
  if (!PROTOCOLS.includes(protocol)) throw new Error(`Unknown aggregator protocol '${raw}': name v1 or v2 (--protocol, L4_PROTOCOL, config.l4.protocol).`);
  return protocol;
}

/**
 * The aggregator's address: --aggregator, then L4_AGGREGATOR_ADDRESS (the workflow's dispatch input),
 * then, for a v1 run only, AGGREGATOR_ADDRESS (the repository secret, which names v1's), then the
 * config's for this protocol.
 */
function resolveAggregatorAddress({ cli, input, secret, l4, protocol }) {
  const byProtocol = (l4.aggregatorAddresses || {})[protocol];
  const candidates = protocol === 'v1' ? [cli, input, secret, byProtocol || l4.aggregatorAddress] : [cli, input, byProtocol];
  const found = candidates.find((v) => typeof v === 'string' && v.trim() !== '');
  return found === undefined ? undefined : found.trim();
}

/**
 * The jury a v2 request asks for, checked as AggregatorLib.checkJury does what it can see without the
 * chain (the aggregator's own limits are read at the request): K >= M >= N >= P >= 1, P >= 2 unless
 * N == 1, N <= 40, 2M > K, and a timeout of at least 900 s and at most a day.
 * @returns {{ K: number, M: number, N: number, P: number, timeout: number }}
 */
function checkJury(jury) {
  if (!jury || typeof jury !== 'object') throw new Error('config.l4.jury is required for a v2 request: { K, M, N, P, timeout }.');
  const { K, M, N, P, timeout } = jury;
  for (const [name, v] of Object.entries({ K, M, N, P, timeout })) {
    if (!Number.isInteger(v) || v < 1) throw new Error(`config.l4.jury.${name} must be a positive integer (got ${v}).`);
  }
  const problems = [];
  if (!(K >= M && M >= N && N >= P)) problems.push('K >= M >= N >= P');
  if (P < 2 && N !== 1) problems.push('P >= 2 unless N = 1');
  if (N > 40) problems.push('N <= 40');
  if (K > 255) problems.push('K <= 255');
  if (2 * M <= K) problems.push('2M > K');
  if (timeout < 900 || timeout > 86400) problems.push('900 <= timeout <= 86400');
  if (problems.length) throw new Error(`config.l4.jury ${JSON.stringify(jury)} breaks ${problems.join(', ')}.`);
  return { K, M, N, P, timeout };
}

/** The ABI for a protocol. */
function abiFor(protocol) {
  return protocol === 'v2' ? V2_ABI : V1_ABI;
}

/**
 * The address answers this protocol's maxTotalFee, or nothing is sent. A revert there means the
 * address is the other protocol's aggregator (or none at all).
 */
async function assertSpeaks(contract, protocol, l4) {
  try {
    if (protocol === 'v2') {
      const { K, P } = l4.jury;
      await contract.maxTotalFee(l4.fees.maxOracleFee, l4.fees.minFee || 0, Boolean(l4.withBeacons), K, P);
    } else {
      await contract.maxTotalFee(l4.fees.maxOracleFee);
    }
  } catch (err) {
    const other = protocol === 'v2' ? 'v1' : 'v2';
    throw new Error(`Refused: the aggregator at ${l4.aggregatorAddress} does not answer the ${protocol} maxTotalFee `
      + `(${revertReason(err)}). Is it a ${other} aggregator? Name the ${protocol} one `
      + '(--aggregator, or the workflow\'s aggregator input), or the protocol it speaks (--protocol / L4_PROTOCOL). Nothing was sent.');
  }
}

/** The aggId of a request, from its receipt's RequestAIEvaluation. */
function parseAggId(contract, receipt) {
  for (const log of receipt.logs) {
    try {
      const parsed = contract.interface.parseLog(log);
      if (parsed && parsed.name === 'RequestAIEvaluation') return parsed.args.aggRequestId;
    } catch (_) { /* not from the aggregator */ }
  }
  return null;
}

/** v1: the request selects; there is nothing to drive. Reads exactly what L4 read before v2. */
function v1Client({ contract, provider, l4 }) {
  return {
    protocol: 'v1',
    contract,
    async value() {
      return { value: await contract.maxTotalFee(l4.fees.maxOracleFee) };
    },
    args(request) {
      return requestArgs(request, l4.fees, l4.classId);
    },
    roundTimeoutMs() {
      return l4.timeoutMs;
    },
    async poll(aggId) {
      const [scores, justificationCID, exists] = await contract.getEvaluation(aggId);
      if (exists && scores.length > 0) return { status: 'fulfilled', scores, justificationCID };
      if (await contract.isFailed(aggId)) return { status: 'failed', scores: [], justificationCID: '' };
      return { status: 'pending' };
    },
    async watch(aggId) {
      const read = await contract.getAggregationStatus(aggId);
      const commitReceived = Number(read.commitReceived);
      const [scores, , exists] = await contract.getEvaluation(aggId);
      let status = 'timeout';
      if (exists && scores.length > 0) status = 'fulfilled';
      else if (read.failed) status = 'failed';
      return { status, commitReceived };
    },
    nextPollMs(_state, pollIntervalMs) {
      return pollIntervalMs;
    },
    readReveals(aggId, fromBlock) {
      return readReveals(provider, contract, aggId, fromBlock);
    },
    leftOpenHint(aggId) {
      return `left unfinalized. Once responseTimeoutSeconds has passed, anyone can reclaim the prepay, at a cost to the polled oracles' reputations: cast send ${l4.aggregatorAddress} 'finalizeEvaluationTimeout(bytes32)' ${aggId}`;
    },
    async describeTimeout() {
      const timeout = await contract.responseTimeoutSeconds().catch(() => 'unreadable');
      return `aggregator responseTimeoutSeconds=${timeout} (design §11: 900 once G2 has set it)`;
    },
    async unsettled() {
      return [];
    },
  };
}

/** The step a v2 round's state makes due, if any: the contract's own conditions (ReputationAggregator.sol). */
function dueStep(s, jury) {
  if (s.phase === PHASE.DRAW && s.block >= s.requestBlock + 2) return 'drawJury';
  if (s.phase === PHASE.BEACON) return 'drawJury';   // TooEarly until the quorum is in or the beacon deadline has passed
  if (s.phase === PHASE.COMMIT && s.windowEnd > 0 && s.now > s.windowEnd && s.commits >= jury.M && s.now <= s.deadline) return 'closeCommits';
  if (s.phase === PHASE.CLOSING && s.block >= s.closeBlock + 2 && s.now <= s.deadline) return 'promote';
  return null;
}

/** Why a v2 round's state means no result will come, or null while one still can. */
function failedReason(s) {
  if (s.phase === PHASE.FAILED || s.phase === PHASE.CANCELLED) return s.deadline > 0 ? 'failed' : 'failed (no jury was drawn)';
  // phases 3 to 5 past the deadline can no longer finish: settle makes them FAILED
  if (s.phase >= PHASE.COMMIT && s.phase <= PHASE.REVEAL && s.now > s.deadline) return `failed (${PHASE_NAME[s.phase]} at the deadline)`;
  return null;
}

/**
 * v2: L4 sends the request and then each step of the round that is due (module comment). `log` gets
 * one line per step sent or skipped; each sent step is kept, with its transaction, for the run's checks.
 */
function v2Client({ contract, provider, wallet, l4, log = () => {} }) {
  const jury = l4.jury;
  const rounds = new Map();   // aggId -> { steps: [], drawn: boolean }

  const roundOf = (aggId) => {
    if (!rounds.has(aggId)) rounds.set(aggId, { steps: [], drawn: false });
    return rounds.get(aggId);
  };

  const readState = async (aggId) => {
    const [info, block] = await Promise.all([contract.getRoundInfo(aggId), provider.getBlock('latest')]);
    return {
      phase: Number(info.phase),
      requestBlock: Number(info.requestBlock),
      closeBlock: Number(info.closeBlock),
      deadline: Number(info.deadline),
      windowEnd: Number(info.windowEnd),
      commits: Number(info.commits),
      block: Number(block.number),
      now: Number(block.timestamp),
    };
  };

  /**
   * One step, estimated first: a revert there (someone else sent it, or the node answering is a block
   * behind the one that was read) costs nothing and is tried again at the next poll. A step that was
   * mined and reverted is a failed step, unless the round has moved on all the same: then someone else's
   * transaction got there first, and the round is as it should be.
   */
  const notSent = new Set();
  const send = async (aggId, name) => {
    let estimate;
    try {
      estimate = await contract[name].estimateGas(aggId);
    } catch (err) {
      const line = `${name} not sent yet: ${revertReason(err)}`;
      if (!notSent.has(`${aggId} ${line}`)) log(line);
      notSent.add(`${aggId} ${line}`);
      return null;
    }
    const gasLimit = (estimate * 13n) / 10n;
    const tx = await contract[name](aggId, { gasLimit });
    let ok = false;
    let detail = `tx=${tx.hash}`;
    try {
      const receipt = await tx.wait(1);
      ok = receipt.status === 1;
      detail += `, gasUsed=${receipt.gasUsed}`;
    } catch (err) {
      detail += `: ${revertReason(err)}`;
    }
    if (!ok) {
      const after = await readState(aggId).catch(() => null);
      if (after && dueStep(after, jury) !== name) {
        ok = true;
        detail += '; reverted, and the round had moved on: someone else sent it first';
      }
    }
    const step = { name, hash: tx.hash, ok, detail };
    roundOf(aggId).steps.push(step);
    log(`${name} ${ok ? 'sent' : 'FAILED'} (${detail})`);
    return step;
  };

  /** Read the round, send the step that is due, and say where the round is. */
  const advance = async (aggId) => {
    let state = await readState(aggId);
    const step = dueStep(state, jury);
    if (step && (await send(aggId, step))) state = await readState(aggId);
    if (state.deadline > 0) roundOf(aggId).drawn = true;
    return state;
  };

  const leftOpenHint = (aggId) => `left unsettled. After the round's deadline anyone may settle it (or a later request does): cast send ${l4.aggregatorAddress} 'settle(bytes32)' ${aggId}`;

  return {
    protocol: 'v2',
    contract,
    jury,
    async value() {
      const required = await contract.maxTotalFee(l4.fees.maxOracleFee, l4.fees.minFee || 0, Boolean(l4.withBeacons), jury.K, jury.P);
      // The request takes what msg.value does not cover from the wallet's credit (refunds, rewards).
      const credit = await contract.ethOwed(wallet.address);
      return { value: required > credit ? required - credit : 0n, required, credit };
    },
    args(request) {
      const cids = Array.isArray(request.cids) && request.cids.length ? [...request.cids] : [request.cid];
      const { alpha, maxOracleFee, minFee, estimatedBaseCost, maxFeeScaling } = l4.fees;
      return [cids, request.addendum || '', alpha, maxOracleFee, minFee || 0, estimatedBaseCost, maxFeeScaling, l4.classId, Boolean(l4.withBeacons), [jury.K, jury.M, jury.N, jury.P, jury.timeout]];
    },
    /** Long enough for a round that runs to its last second: draw + timeout + 150 s, from before the request. */
    roundTimeoutMs() {
      return Math.max(l4.timeoutMs || 0, (jury.timeout + ROUND_TAIL_SECONDS + 90) * 1000);
    },
    async poll(aggId) {
      const state = await advance(aggId);
      if (state.phase === PHASE.FINAL || state.phase === PHASE.SETTLED) {
        const [scores, justificationCID, exists] = await contract.getEvaluation(aggId);
        if (exists && scores.length > 0) return { status: 'fulfilled', scores, justificationCID, state };
      }
      const failed = failedReason(state);
      if (failed) return { status: 'failed', detail: failed, scores: [], justificationCID: '', state };
      return { status: 'pending', state };
    },
    async watch(aggId) {
      const state = await advance(aggId);
      const [scores, , exists] = await contract.getEvaluation(aggId);
      let status = 'timeout';
      if (exists && scores.length > 0) status = 'fulfilled';
      else if (failedReason(state)) status = 'failed';
      return { status, commitReceived: state.commits, drawn: roundOf(aggId).drawn, state };
    },
    /** Short polls while a step is about to be due, so the requester draws within its 30 s. */
    nextPollMs(state, pollIntervalMs) {
      if (state && [PHASE.DRAW, PHASE.BEACON, PHASE.CLOSING].includes(state.phase)) return Math.min(pollIntervalMs, STEP_POLL_MS);
      return pollIntervalMs;
    },
    readReveals(aggId, fromBlock) {
      return readRevealsV2(provider, contract, aggId, fromBlock);
    },
    stepsOf(aggId) {
      return roundOf(aggId).steps;
    },
    drawn(aggId) {
      return roundOf(aggId).drawn;
    },
    leftOpenHint,
    async describeTimeout() {
      return `jury K=${jury.K} M=${jury.M} N=${jury.N} P=${jury.P}, timeout ${jury.timeout} s from the draw (a result can come up to ${jury.timeout + ROUND_TAIL_SECONDS} s after it)`;
    },
    /**
     * This run's rounds that are not settled yet, each with the command that settles it. L4 sends
     * none: settlement scores the arbiters, and the next request settles due rounds anyway.
     * @returns {Promise<Array<{ aggId: string, deadline: number, phase: number }>>}
     */
    async unsettled() {
      const out = [];
      for (const aggId of rounds.keys()) {
        try {
          const state = await readState(aggId);
          if (state.phase < PHASE.COMMIT || state.phase >= PHASE.SETTLED) continue;
          out.push({ aggId, deadline: state.deadline, phase: state.phase });
          log(`${aggId} is ${PHASE_NAME[state.phase]}, to settle after ${new Date(state.deadline * 1000).toISOString()}: ${leftOpenHint(aggId)}`);
        } catch (err) {
          log(`the round ${aggId} could not be read: ${revertReason(err)}`);
        }
      }
      return out;
    },
  };
}

/**
 * The client for this run's protocol.
 * @param {{ protocol: 'v1'|'v2', contract, provider, wallet, l4, log? }} o
 */
function createClient(o) {
  return o.protocol === 'v2' ? v2Client(o) : v1Client(o);
}

module.exports = {
  PROTOCOLS,
  V1_ABI,
  V2_ABI,
  PHASE,
  PHASE_NAME,
  ROUND_TAIL_SECONDS,
  revertReason,
  dueStep,
  failedReason,
  resolveProtocol,
  resolveAggregatorAddress,
  checkJury,
  abiFor,
  assertSpeaks,
  parseAggId,
  createClient,
};
