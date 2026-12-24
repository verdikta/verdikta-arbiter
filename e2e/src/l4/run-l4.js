'use strict';

const { ethers } = require('ethers');
const chalk = require('chalk');
const A = require('../assertions');
const { fetchJustificationJson, justificationRetry } = require('../ipfs');
const { resolveL4Claim } = require('../scenario-loader');
const { claimVerdictChecks, revealChecks, revealsAreComplete, abstainChecks, observedRound, settleVector, EXPECTED, VERDICT_BY_SOURCE } = require('./claim-checks');
const { validMassPoints, summarize, metricChecks } = require('./metrics');
const {
  gasLimitFor,
  isCanaryOnly,
  resolveRunClass,
  assertCanaryChain,
  assertVersionsNamed,
  resolveFaultSwitch,
  splitJustificationCids,
  arbiterVersion,
  releaseCommit,
  versionChecks,
  pdfInputChecks,
} = require('./helpers');

const {
  V1_ABI,
  resolveProtocol,
  resolveAggregatorAddress,
  checkJury,
  abiFor,
  assertSpeaks,
  parseAggId,
  createClient,
  revertReason,
} = require('./aggregator');

// The v1 ABI, as before v2 (tests and tools import it from here).
const AGGREGATOR_ABI = V1_ABI;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/**
 * Poll getEvaluation until the result exists, the request fails, or we time out. With
 * `tolerateReadErrors` a read that fails is a poll that saw nothing: a claim's round goes on for
 * up to 15 minutes, and one refused read of a public RPC does not end it. A text scenario's throws.
 */
async function pollEvaluation(client, aggId, { pollIntervalMs, timeoutMs, tolerateReadErrors = false }, onTick) {
  const deadline = Date.now() + timeoutMs;
  let readError = null;
  // v2: the poll is what moves the round (it sends the step that is due, aggregator.js), so one
  // refused read must not end it: an abandoned round is never drawn or promoted, and its prepay stays.
  const tolerate = tolerateReadErrors || client.protocol === 'v2';
  while (Date.now() < deadline) {
    let state = null;
    try {
      const read = await client.poll(aggId);
      if (read.status === 'fulfilled') return { status: 'fulfilled', scores: read.scores, justificationCID: read.justificationCID };
      if (read.status === 'failed') return { status: 'failed', detail: read.detail, scores: [], justificationCID: '' };
      state = read.state || null;
      readError = null;
    } catch (err) {
      if (!tolerate) throw err;
      readError = err.shortMessage || err.message;
      console.log(chalk.yellow(`[l4]   a read failed: ${readError}`));
    }
    if (onTick) onTick(Math.max(0, deadline - Date.now()));
    await sleep(Math.min(client.nextPollMs(state, pollIntervalMs), Math.max(0, deadline - Date.now())));
  }
  return { status: 'timeout', scores: [], justificationCID: '', readError };
}

/** The status line of a poll's end: what it was, and why where the protocol says. */
function statusDetail(result) {
  return `status=${result.status}${result.detail && result.detail !== result.status ? ` (${result.detail})` : ''}${result.readError ? `, last read: ${result.readError}` : ''}`;
}

/** v2: what the request costs and how much of it the wallet's aggregator credit pays. */
function creditNote({ required, credit }) {
  if (required === undefined) return '';
  return `; required=${ethers.formatEther(required)} ETH, credit=${ethers.formatEther(credit)} ETH`;
}

/** v2: one check per step L4 sent for the round (drawJury, closeCommits, promote): each must have been mined. */
function stepChecks(client, aggId) {
  if (!client.stepsOf || !aggId) return [];
  return client.stepsOf(aggId).map((step) => A.assert(`round.${step.name}`, step.ok, step.detail));
}

/** The client of a context: the run's, or (a test's context) one made for its aggregator and config. */
function clientOf(ctx) {
  if (!ctx.client) {
    ctx.client = createClient({
      protocol: ctx.l4.protocol === 'v2' ? 'v2' : 'v1',
      contract: ctx.aggregator,
      provider: ctx.provider,
      wallet: ctx.aggregator.runner,
      l4: ctx.l4,
      log: (line) => console.log(chalk.gray(`[l4]   ${line}`)),
    });
  }
  return ctx.client;
}

/**
 * Checks on the aggregator's justificationCID (a comma-separated list, one CID
 * per revealing arbiter): the first must be a valid, fetchable justification
 * (as before), and every arbiter's self-reported version is collected — and
 * asserted when `expect.expectCommon` / `expect.expectRelease` are given.
 *
 * @returns {Promise<{ checks: Array, reports: Array<{cid, version, json}> }>}
 */
async function justificationChecks(cfg, justificationCID, expect) {
  const cids = splitJustificationCids(justificationCID);
  const first = cids[0] || '';
  const checks = [A.cidAssertion('justificationCid.valid', first)];
  if (!A.isLikelyCid(first)) return { checks, reports: [] };

  const reports = [];
  for (const cid of cids) {
    const { json, gateway, errors, attempt } = await fetchJustificationJson(
      cfg.ipfs.gateways, cid, cfg.timeouts.ipfsFetchMs, justificationRetry(cfg)
    );
    if (cid === first) {
      checks.push(json
        ? A.assert('justification.fetchableJson', true, `gateway=${gateway}, attempt=${attempt}, keys=${Object.keys(json).join(',')}`)
        : A.assert('justification.fetchableJson', false, `all gateways failed on ${attempt} attempt(s) — ${errors.join('; ')}`));
    }
    reports.push({ cid, version: json ? arbiterVersion(json) : null, json });
  }
  checks.push(...versionChecks(reports, expect));
  return { checks, reports };
}

/**
 * The request's transaction, as a claim sends it: never on a failed estimate, since that means
 * selection would revert. A throw means the request did not start. Once it is broadcast this no
 * longer throws, so a round that started always leaves a measurement.
 */
async function sendClaimRequest(ctx, scenario, request) {
  const { aggregator, l4 } = ctx;
  const client = clientOf(ctx);
  const payment = await client.value();
  const { value } = payment;
  const args = client.args(request);
  let estimate;
  try {
    estimate = await aggregator.requestAIEvaluationWithApproval.estimateGas(...args, { value });
  } catch (err) {
    throw new Error(`gas estimation failed (${revertReason(err)}): the request was not sent`);
  }
  const gasLimit = gasLimitFor(estimate, l4.gasLimit);
  console.log(chalk.gray(`[l4] ${scenario.id}: submitting ${args[0].length} CID(s) (value=${ethers.formatEther(value)} ETH${creditNote(payment)}, gasLimit=${gasLimit}, estimate=${estimate})…`));
  const tx = await aggregator.requestAIEvaluationWithApproval(...args, { value, gasLimit });
  try {
    const receipt = await tx.wait(1);
    const aggId = parseAggId(aggregator, receipt);
    return {
      aggId,
      block: receipt.blockNumber,
      checks: [
        A.assert('tx.mined', receipt.status === 1, `tx=${tx.hash}`),
        A.assert('event.RequestAIEvaluation', !!aggId, aggId ? `aggId=${aggId}` : 'RequestAIEvaluation not found'),
      ],
    };
  } catch (err) {
    return { aggId: null, block: null, checks: [A.assert('tx.mined', false, `tx=${tx.hash}: ${err.shortMessage || err.message}`)] };
  }
}

/**
 * One request to its verdict, judged over every recorded reveal (reveals.js): getEvaluation's
 * list is only the cluster. L4's clock runs from before the transaction to the poll that saw the
 * result, so a latency is at most one poll late and never early.
 *
 * A round that finished records `settled`, what getEvaluation's vector settles (settleVector):
 * that vector is the aggregator's result after its filter, where σ is taken over every reveal
 * before it. `expectedClass` is the scenario's label, when it declares one, for the exact-class rate.
 *
 * @returns {Promise<{ checks: Array, round: object|null, vector: number[]|null }>}
 */
async function verdictRound(ctx, scenario, request, { kind, statementCid = null, timeoutMs, expectedClass }) {
  const { cfg, l4, expect, opts, faultSwitch } = ctx;
  const client = clientOf(ctx);
  const start = Date.now();
  const expected = EXPECTED[kind];
  let aggId = null;
  const expectedRound = (latencyMs) => ({ id: scenario.id, aggId, kind, verdict: VERDICT_BY_SOURCE[expected.source], fault: Boolean(expected.fault), latencyMs, ...(expectedClass ? { expectedClass } : {}) });
  const unfinished = () => ({ ...expectedRound(Date.now() - start), unfinished: true, validMass: [] });

  const sent = await sendClaimRequest(ctx, scenario, request);
  ({ aggId } = sent);
  const checks = [...sent.checks];
  if (!sent.aggId) return { checks, round: unfinished(), vector: null };

  console.log(chalk.gray(`[l4] ${scenario.id}: aggId=${sent.aggId}, polling getEvaluation…`));
  const result = await pollEvaluation(client, sent.aggId, {
    pollIntervalMs: l4.pollIntervalMs, timeoutMs: timeoutMs || client.roundTimeoutMs(), tolerateReadErrors: true,
  }, (remainMs) => console.log(chalk.gray(`[l4]   waiting… ${Math.round(remainMs / 1000)}s left`)));
  const latencyMs = Date.now() - start;
  checks.push(...stepChecks(client, sent.aggId));
  checks.push(A.assert('evaluation.fulfilled', result.status === 'fulfilled', statusDetail(result)));
  if (result.status !== 'fulfilled') return { checks, round: unfinished(), vector: null };

  const vector = [...result.scores].map(Number);
  const settled = settleVector(vector);
  try {
    checks.push(...A.structuralScoreAssertions(result.scores, {
      minOutcomes: scenario.minOutcomes || 2,
      scoreSumTarget: cfg.tolerances.scoreSumTarget,
      scoreSumSlack: cfg.tolerances.scoreSumSlack,
    }));
    const { reveals, responseCount, error } = await client.readReveals(sent.aggId, sent.block);
    const { checks: jChecks, reports } = await justificationChecks(cfg, reveals.map((r) => r.cid).join(','), expect);
    const combinedCids = splitJustificationCids(result.justificationCID);
    checks.push(...jChecks);
    checks.push(...revealChecks({ reveals, responseCount, error, reports, combinedCids }));
    checks.push(...claimVerdictChecks({
      kind,
      scores: [...result.scores],
      reports,
      cids: request.cids,
      assertWinner: opts.assertWinner,
      faultSwitch,
      statementCid,
    }));
    console.log(chalk.gray(`[l4] ${scenario.id}: fulfilled in ${Math.round(latencyMs / 1000)}s; ${reveals.length} recorded reveal(s), ${combinedCids.length} in the cluster`));
    for (const r of reports) {
      const v = r.version;
      console.log(chalk.gray(`[l4]   ${r.cid}: ${v ? `common=${v.verdiktaCommon || '?'} adapter=${v.adapter || '?'} aiNode=${v.aiNode || '?'} release=${releaseCommit(v.release) || '?'} faultSwitch=${v.canaryFault ? v.canaryFault.state : '?'}` : 'justification fetch failed'}`));
    }
    // What the uploads say happened, not what the scenario hoped: a wrong path fails its checks, and must not count as a sample of the right one.
    const seen = observedRound(reports);
    const round = {
      ...expectedRound(latencyMs),
      settled,
      verdict: seen.verdict,
      fault: Boolean(expected.fault) || seen.faultSeen,
      runReused: seen.runReused,
      validMass: revealsAreComplete({ reveals, responseCount, error }) ? reveals.map((r) => validMassPoints(r.scores)) : [],
      ...(expected.cold ? { image: reports.map((r) => (r.json && r.json.metadata ? r.json.metadata.runner_image : null)) } : {}),
    };
    return { checks, round, vector };
  } catch (err) {
    checks.push(A.assert('round.observed', false, `the round finished and could not be read: ${err.message}`));
    return { checks, round: { ...expectedRound(latencyMs), settled, verdict: 'unreadable', validMass: [] }, vector };
  }
}

/**
 * Watch for a commit or a verdict until `watchMs` is up. A round already gone to either ends the watch:
 * the answer is known. v2: the watch draws the jury too (nothing is sent to an arbiter before the draw),
 * and says whether it was drawn: no commit from a jury never drawn proves nothing.
 */
async function watchRound(client, aggId, { pollIntervalMs, watchMs }) {
  const end = Date.now() + watchMs;
  let status = 'timeout';
  let commitReceived = null;
  let drawn;
  let state = null;
  for (;;) {
    try {
      const read = await client.watch(aggId);
      ({ status, commitReceived, drawn } = read);
      state = read.state || null;
    } catch (err) {
      commitReceived = null;
      console.log(chalk.yellow(`[l4]   the round's status could not be read: ${err.shortMessage || err.message}`));
    }
    const left = end - Date.now();
    if (commitReceived > 0 || status !== 'timeout' || left <= 0) return { status, commitReceived, drawn };
    await sleep(Math.min(client.nextPollMs(state, pollIntervalMs), left));
  }
}

/** v2: an abstention counts only from a jury that was drawn (watchRound). v1 draws at the request. */
function drawnChecks(client, watched, prefix) {
  if (client.protocol !== 'v2') return [];
  return [A.assert(`${prefix}.juryDrawn`, watched.drawn === true, watched.drawn ? 'the jury was drawn' : 'no jury was drawn: nobody was asked, so no commit proves nothing')];
}

/**
 * Nobody commits (design §12), and an abstaining arbiter uploads nothing, so canaries that are
 * down, or a runner or a provider that is, would look the same. So controls follow: claims that
 * must settle, each ruling out another reason for the silence (scenario-loader.js).
 */
async function abstainRound(ctx, scenario) {
  const { l4 } = ctx;
  const client = clientOf(ctx);
  const watchMs = scenario.watchSeconds * 1000;
  const sent = await sendClaimRequest(ctx, scenario, scenario);
  const checks = [...sent.checks];
  const rounds = [];
  if (!sent.aggId) return { checks };
  console.log(chalk.gray(`[l4] ${scenario.id}: aggId=${sent.aggId}, watching ${scenario.watchSeconds}s for a commit, which must not come…`));
  const watched = await watchRound(client, sent.aggId, { pollIntervalMs: l4.pollIntervalMs, watchMs });
  checks.push(...stepChecks(client, sent.aggId));
  checks.push(...abstainChecks(watched), ...drawnChecks(client, watched, 'claim'));
  // v1: a finalize applies the timeliness penalty to each polled oracle (§12): an owner's call, not this run's.
  console.log(chalk.gray(`[l4] ${scenario.id}: ${client.leftOpenHint(sent.aggId)}`));
  for (const control of scenario.controls) {
    const prefix = `control.${control.kind}`;
    try {
      const { checks: seen, round } = await verdictRound(ctx, scenario, control, { kind: control.kind, timeoutMs: client.controlTimeoutMs(watchMs) });
      checks.push(...seen.map((check) => ({ ...check, name: `${prefix}.${check.name}` })));
      rounds.push(round);
    } catch (err) {
      checks.push(A.assert(`${prefix}.started`, false, err.message));
    }
  }
  return { checks, metrics: { rounds } };
}

/**
 * A claim round, then the dispute round ClaimLogic.dispute composes: the listing's dispute archive
 * (its panel is the only difference) and the claim, the disclosure line and the statement by CID.
 * The contract is deployed after this gate, so L4 plays its part, as for reveal. A flip is the contract's Overturned: the outcome differs. Real jurors
 * decide that, so it is recorded and not asserted. Only a valid first outcome may be disputed.
 */
async function disputeRounds(ctx, scenario) {
  const allHold = (checks) => checks.every((check) => check.ok);
  // The claim is the same in both rounds, and the statement should not move it: one label for both.
  const { expectedClass } = scenario;
  const first = await verdictRound(ctx, scenario, scenario, { kind: 'valid', expectedClass });
  const rounds = [first.round];
  if (!first.vector) return { checks: first.checks, metrics: { rounds } };
  const before = settleVector(first.vector);
  if (before.error) return { checks: [...first.checks, A.assert('dispute.firstSettles', false, before.error)], metrics: { rounds } };
  if (!before.valid) {
    console.log(chalk.yellow(`[l4] ${scenario.id}: the first round settled ${before.outcome}, not a valid outcome: the contract would refuse a dispute, so there is no second round and no sample`));
    return { checks: first.checks, metrics: { rounds, dispute: { aggId: first.round.aggId, countable: false, before: before.outcome } } };
  }
  let second;
  try {
    second = await verdictRound(ctx, scenario, scenario.disputeRound, { kind: 'dispute', statementCid: scenario.disputeRound.statementCid, expectedClass });
  } catch (err) {
    // The first round happened: its measurement stays.
    return { checks: [...first.checks, A.assert('dispute.started', false, err.message)], metrics: { rounds } };
  }
  const checks = [...first.checks, ...second.checks.map((check) => ({ ...check, name: `dispute.${check.name}` }))];
  rounds.push(second.round);
  if (!second.vector) return { checks, metrics: { rounds } };
  const after = settleVector(second.vector);
  if (after.error) return { checks: [...checks, A.assert('dispute.secondSettles', false, after.error)], metrics: { rounds } };
  // A flip counts only when both rounds were what they should be: real juries, on the statement.
  const countable = allHold(first.checks) && allHold(second.checks) && first.round.verdict === 'jury' && second.round.verdict === 'jury';
  const flipped = before.outcome !== after.outcome;
  console.log(chalk.gray(`[l4] ${scenario.id}: ${before.outcome} then ${after.outcome}: ${flipped ? 'flipped' : 'held'}${countable ? '' : ' (not counted: a check failed)'}`));
  return { checks, metrics: { rounds, dispute: { aggId: second.round.aggId, countable, before: before.outcome, after: after.outcome, flipped } } };
}

/** One L4 claim scenario, by its kind. */
async function runClaimScenario(ctx, scenario) {
  if (scenario.controls) return abstainRound(ctx, scenario);
  if (scenario.claim === 'dispute') return disputeRounds(ctx, scenario);
  const { checks, round } = await verdictRound(ctx, scenario, scenario, { kind: scenario.claim, expectedClass: scenario.expectedClass });
  return { checks, metrics: { rounds: [round] } };
}

/**
 * One text request to its result, and the checks on it. A throw means the request did not start
 * or could not be followed. `strictEstimate`: never send on a failed gas estimate, as for a claim.
 * `timeoutMs`: how long to wait for the result, when not the configured time.
 *
 * @returns {Promise<Array>} the checks
 */
async function textRound(ctx, scenario, { strictEstimate = false, timeoutMs = null } = {}) {
  const { cfg, aggregator, l4, expect, opts } = ctx;
  const client = clientOf(ctx);
  const start = Date.now();
  const payment = await client.value();
  const { value } = payment;
  const args = client.args(scenario);

  // Estimate rather than trust config.l4.gasLimit: selection cost grows with
  // the registry, and an out-of-gas request still pays for the whole limit.
  let estimate = null;
  try {
    estimate = await aggregator.requestAIEvaluationWithApproval.estimateGas(...args, { value });
  } catch (err) {
    // A claim's request is not sent on a guess: a failed estimate here means selection
    // would revert (no job in the class at this fee), and a reverted request still pays gas.
    // v2: the request selects nobody, so its estimate fails only where the transaction would (a jury the
    // aggregator refuses, too little payment, a paused aggregator): never sent on a guess either.
    if (strictEstimate || isCanaryOnly(scenario) || client.protocol === 'v2') throw new Error(`gas estimation failed (${revertReason(err)}): the request was not sent`);
    console.log(chalk.yellow(`[l4] ${scenario.id}: gas estimation failed (${revertReason(err)}); using configured gasLimit=${l4.gasLimit}`));
  }
  const gasLimit = gasLimitFor(estimate, l4.gasLimit);
  console.log(chalk.gray(`[l4] ${scenario.id}: submitting ${args[0].length} CID(s) (value=${ethers.formatEther(value)} ETH${creditNote(payment)}, gasLimit=${gasLimit}${estimate === null ? '' : `, estimate=${estimate}`})…`));

  const tx = await aggregator.requestAIEvaluationWithApproval(...args, { value, gasLimit });
  const receipt = await tx.wait(1);
  const aggId = parseAggId(aggregator, receipt);

  const checks = [];
  checks.push(A.assert('tx.mined', receipt.status === 1, `tx=${tx.hash}`));
  checks.push(A.assert('event.RequestAIEvaluation', !!aggId, aggId ? `aggId=${aggId}` : 'RequestAIEvaluation not found'));
  if (!aggId) return checks;

  console.log(chalk.gray(`[l4] ${scenario.id}: aggId=${aggId}, polling getEvaluation…`));
  const result = await pollEvaluation(client, aggId, {
    pollIntervalMs: l4.pollIntervalMs, timeoutMs: timeoutMs || client.roundTimeoutMs(),
  }, (remainMs) => console.log(chalk.gray(`[l4]   waiting… ${Math.round(remainMs / 1000)}s left`)));

  checks.push(...stepChecks(client, aggId));
  checks.push(A.assert('evaluation.fulfilled', result.status === 'fulfilled', statusDetail(result)));
  if (result.status !== 'fulfilled') return checks;

  checks.push(...A.structuralScoreAssertions(result.scores, {
    minOutcomes: scenario.minOutcomes || 2,
    scoreSumTarget: cfg.tolerances.scoreSumTarget,
    scoreSumSlack: cfg.tolerances.scoreSumSlack,
  }));
  if (opts.assertWinner && Number.isInteger(scenario.expectedWinnerIndex)) {
    checks.push(A.winnerAssertion(result.scores, scenario.expectedWinnerIndex));
  }
  const { checks: jChecks, reports } = await justificationChecks(cfg, result.justificationCID, expect);
  checks.push(...jChecks);
  if (scenario.expectPdfInputs) checks.push(...pdfInputChecks(reports, scenario.expectPdfInputs));
  console.log(chalk.gray(`[l4] ${scenario.id}: fulfilled in ${Math.round((Date.now() - start) / 1000)}s; ${reports.length} revealing arbiter(s)`));
  for (const r of reports) {
    const v = r.version;
    console.log(chalk.gray(`[l4]   ${r.cid}: ${v ? `common=${v.verdiktaCommon || '?'} adapter=${v.adapter || '?'} aiNode=${v.aiNode || '?'} release=${releaseCommit(v.release) || '?'}` : 'justification fetch failed'}`));
  }
  return checks;
}

/**
 * A text request nobody may commit to (scenario.expectNoCommit): its jury cannot be whole, and an
 * arbiter does not answer for a jury it did not run (ai-node/src/utils/juryQuorum.ts). Arbiters
 * that are down are silent too, so the control follows: a request the same arbiters must answer,
 * held to the versions this run names. The watched round is left unfinalized, as a claim's is.
 *
 * @returns {Promise<Array>} the checks
 */
async function noCommitRound(ctx, scenario) {
  const { l4 } = ctx;
  const client = clientOf(ctx);
  const watchMs = scenario.watchSeconds * 1000;
  const sent = await sendClaimRequest(ctx, scenario, scenario);
  const checks = [...sent.checks];
  if (!sent.aggId) return checks;
  console.log(chalk.gray(`[l4] ${scenario.id}: aggId=${sent.aggId}, watching ${scenario.watchSeconds}s for a commit, which must not come…`));
  const watched = await watchRound(client, sent.aggId, { pollIntervalMs: l4.pollIntervalMs, watchMs });
  checks.push(...stepChecks(client, sent.aggId));
  checks.push(...abstainChecks(watched, 'round'), ...drawnChecks(client, watched, 'round'));
  console.log(chalk.gray(`[l4] ${scenario.id}: ${client.leftOpenHint(sent.aggId)}`));

  const control = scenario.controlRequest;
  const prefix = `control.${control.id}`;
  try {
    const seen = await textRound(ctx, control, { strictEstimate: true, timeoutMs: client.controlTimeoutMs(watchMs) });
    checks.push(...seen.map((check) => ({ ...check, name: `${prefix}.${check.name}` })));
  } catch (err) {
    checks.push(A.assert(`${prefix}.started`, false, err.message));
  }
  return checks;
}

function buildL4Config(cfg, scenarios, opts = {}) {
  const l4 = cfg.l4 || {};
  // --class-id, then L4_CLASS_ID, then config; the canary gate requests class 5555. A claim
  // scenario on anything else stops here, before the wallet is read or an RPC is called.
  const classId = resolveRunClass({ cli: opts.classId, env: process.env.L4_CLASS_ID, config: l4.classId, scenarios });
  assertVersionsNamed(scenarios, opts);
  const faultSwitch = resolveFaultSwitch(scenarios, opts);
  // The protocol and a v2 request's jury are config: wrong ones stop here too, before any RPC call.
  const protocol = resolveProtocol({ cli: opts.protocol, env: process.env.L4_PROTOCOL, config: l4.protocol });
  const jury = protocol === 'v2' ? checkJury(l4.jury) : undefined;
  if (protocol === 'v2' && faultSwitch && faultSwitch.ea === 'armed') {
    // external-adapter/src/canaryFault/measure.js reads a v1 request from the v1 aggregator: on v2 it
    // refuses every request, so an armed run could only fail its own checks after spending its fees.
    throw new Error('Refused: the canary fault switch measures a v1 request (external-adapter/src/canaryFault), so an armed run cannot pass on v2 yet. Run it with --protocol v1, or without --expect-fault-switch armed.');
  }
  const rpcUrl = process.env.RPC_URL || l4.rpcUrl;
  const aggregatorAddress = resolveAggregatorAddress({
    cli: opts.aggregator, input: process.env.L4_AGGREGATOR_ADDRESS, secret: process.env.AGGREGATOR_ADDRESS, l4, protocol,
  });
  const privateKey = process.env.E2E_WALLET_PRIVATE_KEY;
  if (!rpcUrl) throw new Error('L4 requires an RPC URL (set RPC_URL or config.l4.rpcUrl).');
  if (!aggregatorAddress) throw new Error(`L4 requires an aggregator address (set --aggregator, L4_AGGREGATOR_ADDRESS${protocol === 'v1' ? ', AGGREGATOR_ADDRESS' : ''} or config.l4.aggregatorAddresses.${protocol}).`);
  if (!privateKey) throw new Error('L4 requires a funded test wallet (set E2E_WALLET_PRIVATE_KEY — use a dedicated testnet key).');
  return { ...l4, protocol, jury, classId, rpcUrl, aggregatorAddress, privateKey, faultSwitch };
}

/**
 * Run the L4 (live testnet) suite.
 * @param {object} cfg - merged config (must include cfg.l4)
 * @param {Array} scenarios
 * @param {object} opts - { reporter, assertWinner, classId?, protocol?, aggregator?, expectCommon?, expectRelease? }
 */
async function runL4(cfg, selected, opts) {
  const { reporter } = opts;
  const l4 = buildL4Config(cfg, selected, opts);
  const scenarios = selected.map(resolveL4Claim);
  const expect = { expectCommon: opts.expectCommon, expectRelease: opts.expectRelease };

  const provider = new ethers.JsonRpcProvider(l4.rpcUrl);
  // v2: a round is three transactions of L4's (request, draw, promote), each waited for. ethers looks
  // for a receipt every 4 s by default, which on Base's 200 ms blocks would add seconds to every round
  // L4 times, and eat into the requester's 30 s draw priority.
  if (l4.protocol === 'v2') provider.pollingInterval = 1000;
  const wallet = new ethers.Wallet(l4.privateKey, provider);
  const aggregator = new ethers.Contract(l4.aggregatorAddress, abiFor(l4.protocol), wallet);
  const client = createClient({
    protocol: l4.protocol, contract: aggregator, provider, wallet, l4,
    log: (line) => console.log(chalk.gray(`[l4]   ${line}`)),
  });

  const net = await provider.getNetwork();
  assertCanaryChain(scenarios, net.chainId);
  // The address must speak the protocol named: nothing is sent to the other one's aggregator.
  await assertSpeaks(aggregator, l4.protocol, l4);
  const balance = await provider.getBalance(wallet.address);
  console.log(chalk.gray(`[l4] network=${l4.network} chainId=${net.chainId} protocol=${l4.protocol} aggregator=${l4.aggregatorAddress} classId=${l4.classId}`));
  if (expect.expectCommon || expect.expectRelease) {
    console.log(chalk.gray(`[l4] expecting every revealing arbiter to report`
      + `${expect.expectCommon ? ` @verdikta/common=${expect.expectCommon}` : ''}`
      + `${expect.expectRelease ? ` release=${expect.expectRelease}` : ''}`));
  }
  console.log(chalk.gray(`[l4] wallet=${wallet.address} balance=${ethers.formatEther(balance)} ETH`));
  if (scenarios.some(isCanaryOnly)) {
    // Measured, not gated: it only says when anyone may force-finalize a stuck request, and §11
    // wants a canary to pass before the timeout changes as well as after. G2 reads this line.
    // v2 has no aggregator timeout: the request names its jury's.
    console.log(chalk.gray(`[l4] ${await client.describeTimeout()}`));
  }

  const claimContext = { cfg, provider, aggregator, client, l4, expect, opts, faultSwitch: l4.faultSwitch };
  const claimRounds = [];
  const claimDisputes = [];

  for (const scenario of scenarios) {
    const start = Date.now();
    if (scenario.suite === 'l4-claim') {
      try {
        const { checks, metrics } = await runClaimScenario(claimContext, scenario);
        if (metrics) {
          claimRounds.push(...metrics.rounds);
          if (metrics.dispute) claimDisputes.push(metrics.dispute);
        }
        reporter.addCase({ id: scenario.id, mode: 'l4', durationMs: Date.now() - start, checks, ...(metrics ? { metrics } : {}) });
      } catch (err) {
        reporter.addCase({ id: scenario.id, mode: 'l4', durationMs: Date.now() - start, error: err.message, checks: [] });
      }
      continue;
    }
    try {
      const checks = scenario.expectNoCommit ? await noCommitRound(claimContext, scenario) : await textRound(claimContext, scenario);
      reporter.addCase({ id: scenario.id, mode: 'l4', durationMs: Date.now() - start, checks });
    } catch (err) {
      reporter.addCase({ id: scenario.id, mode: 'l4', durationMs: Date.now() - start, error: err.message, checks: [] });
    }
  }

  if (scenarios.some((s) => s.suite === 'l4-claim')) {
    reporter.addCase({ id: 'claim-l4-metrics', mode: 'l4', durationMs: 0, checks: metricChecks(summarize(claimRounds, claimDisputes)) });
  }

  // v2: this run's rounds that are not settled yet, with the command that settles each. None is sent.
  await client.unsettled().catch((err) => console.log(chalk.yellow(`[l4] the rounds could not be listed: ${err.shortMessage || err.message}`)));
}

module.exports = { runL4, AGGREGATOR_ABI, justificationChecks, verdictRound };
