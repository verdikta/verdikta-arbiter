'use strict';

// Node A6b: L4 as the workflow runs it, a process with flags and environment, against a
// stub chain and a local IPFS on loopback. No chain, no provider, no secret: the wallet
// key is made here and means nothing anywhere else.
//
// The stub counts every JSON-RPC call, so a refusal is shown by nothing having been asked
// at all, and what was sent is read back from the raw transaction's calldata.

const { spawn } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { ethers } = require('ethers');
const { codeReview } = require('@verdikta/common');
const { AGGREGATOR_ABI, verdictRound } = require('../l4/run-l4');
const { summarize } = require('../l4/metrics');
const { startLocalIpfs } = require('../l2/claim/local-ipfs');
const F = require('../l2/claim/fixtures');
const repo = require('../../../code-runner/test/docker/forgeFixture');
const { startStubChain } = require('../../test/helpers/stub-chain');
const { startStubChainV2 } = require('../../test/helpers/stub-chain-v2');
const { V2_ABI } = require('../l4/aggregator');

jest.setTimeout(120000);

const E2E = path.join(__dirname, '..', '..');
const INDEX = path.join(E2E, 'src', 'index.js');
const COMMON = '1.10.0-beacon.2';
const RELEASE = 'abc1234def5678';
const IMAGE = `registry.example/vault@sha256:${'b'.repeat(64)}`;
const COLD_IMAGE = `registry.example/vault@sha256:${'e'.repeat(64)}`;
const BASE_COMMIT = 'a'.repeat(40);
const REPORT_HASH = 'c'.repeat(64);
const CLAIM_IDS = ['claim-l4-valid', 'claim-l4-front-gate', 'claim-l4-runner-gate'];
const ALL_CLAIMS = CLAIM_IDS.join(',');

/**
 * What the nightly sends: the project's own archive alone. Class, fees and value are frozen
 * from 2c0e94a (node A6b). Node A27 took out the example-frontend's package, whose jury
 * names a model the provider retired: it runs only when named. Since every juror must
 * answer (ai-node/src/utils/juryQuorum.ts) it is `incomplete-jury`, the request nobody
 * may commit to.
 */
const INCOMPLETE_JURY_CID = 'QmSHXfBcrfFf4pnuRYCbHA8rjKkDh1wjqas3Rpk3a2uAWH';
const NIGHTLY = Object.freeze({
  classId: 128,
  ids: ['canonical-vuln'],
  cids: [[fs.readFileSync(path.join(E2E, 'archives', 'contract-vuln.cid'), 'utf8').trim()]],
  alpha: 500n,
  maxOracleFee: 150000000000000n,
  estimatedBaseCost: 8000000000n,
  maxFeeScaling: 5n,
  value: 1800000000000000n
});

let dir;
let ipfs;
let chain;
let set;
let scenariosFile;
let claimKeyOf;

const arbiter = { adapter: '0.1.0', aiNode: '0.1.0', verdiktaCommon: COMMON, release: `${RELEASE} 2026-11-03T00:00:00Z`, canaryFault: { state: 'off' } };
const armedArbiter = { ...arbiter, canaryFault: { state: 'armed' } };
const JURY_VECTOR = [0n, 0n, 0n, 100000n, 700000n, 200000n];
const INVALID_VECTOR = [1000000n, 0n, 0n, 0n, 0n, 0n];
const evidence = (settlement, listingCid, claimCid, hash = REPORT_HASH) => [
  'Execution evidence v1', `Settlement: ${settlement}`, `Report-SHA256: ${hash}`, `Listing: ${listingCid}`, `Claim: ${claimCid}`, 'End execution evidence'
].join('\n');
const FAULT_RESULTS = [{ provider: 'p', model: 'm', status: 'success', duration_ms: 475500 }];

/** What each claim's scenario expects the arbiters to have uploaded. */
function bodyOf(key, listingCid, claimCid, aiNode) {
  const jury = (metadata = {}, over = {}) => ({
    justification: `${evidence('jury', listingCid, claimCid)}\n\nThe panel.`,
    metadata: { verdict_source: 'code-review-jury', canary_fault_ai_node: aiNode, ...metadata },
    ...over
  });
  const gate = () => ({ justification: 'Verdict: INVALID.\n\nGate: inScope', metadata: { verdict_source: 'code-review-gate', gate: 'inScope', claim: claimCid } });
  const runner = (name) => ({ justification: `${evidence(`INVALID (${name})`, listingCid, claimCid)}\n\nGate: ${name}`, metadata: { verdict_source: 'code-review-runner', gate: name } });
  return {
    valid: () => jury(),
    timeDependent: () => jury(),
    randomnessDependent: () => jury(),
    dispute: () => jury(),
    outOfScope: gate,
    registryControl: gate,
    editsSource: () => runner('testPathsOnly'),
    flaky: () => runner('reproduces'),
    coldCache: () => jury({ runner_image: { cache: 'pulled', durationMs: 21000 } }),
    faultNearLimit: () => jury({ canary_fault: { fault: 'near-limit-juror', attempts: 1, action: 'hold-juror-answer', jurorTimeoutMs: 480000, justifierMs: 3000 } }, { model_results: FAULT_RESULTS }),
    faultProviderTimeout: () => jury({ canary_fault: { fault: 'provider-timeout', attempts: 2, earlierAttempts: [{ action: 'late-juror', errorCode: 'CODE_REVIEW_JUROR_TIMEOUT', deadlineMs: 105000 }], action: null, jurorTimeoutMs: 480000, justifierMs: 3000 } }),
    faultSlowJustifier: () => jury({ canary_fault: { fault: 'slow-justifier', attempts: 1, action: 'hold-justifier-answer', jurorTimeoutMs: 480000, justifierMs: 40500 } })
  }[key];
}

const JURY_KEYS = new Set(['valid', 'timeDependent', 'randomnessDependent', 'dispute', 'coldCache', 'faultNearLimit', 'faultProviderTimeout', 'faultSlowJustifier']);
const ABSTAINING = new Set(['registryFailure', 'faultCancellation', 'incompleteJury']);
/** The text requests a test can change: the jury that cannot be whole, and the project's own archive. */
const TEXT_KEYS = new Map([[INCOMPLETE_JURY_CID, 'incompleteJury'], [NIGHTLY.cids[0][0], 'canonical']]);

/** What the arbiters would have uploaded, on the local IPFS. `change` lets a test say otherwise, per claim. */
async function justificationsFor(request, { reporting = arbiter, aiNode = 'off', change = {} } = {}) {
  const [listingCid, claimCid] = request.cids;
  const key = claimKeyOf.get(claimCid) || (request.cids.length === 1 ? TEXT_KEYS.get(listingCid) : undefined);
  const disputed = /verdikta-dispute: /.test(request.addendum || '');
  const changed = change[key] && change[key]({ disputed });
  if (ABSTAINING.has(key) && !(changed && changed.answer)) return changed && changed.abstain ? changed.abstain : { abstain: true };
  if (changed && changed.abstain) return changed.abstain;
  const vector = (changed && changed.vector) || (JURY_KEYS.has(key) ? JURY_VECTOR : INVALID_VECTOR);
  const build = key ? bodyOf(key, listingCid, claimCid, aiNode) : null;
  const body = build ? build() : { justification: 'A text-mode justification.', metadata: {} };
  if (disputed) body.metadata.dispute_statement = set.claims.dispute.statementCid;
  const json = { arbiter: reporting, ...body, ...(changed && changed.json) };
  const upload = async (nonce, over = {}) => ipfs.put(Buffer.from(JSON.stringify({
    ...json,
    scores: (over.vector || vector).map((score, i) => ({ outcome: String(i), score: Number(score) })),
    nonce,
    ...(over.justification ? { justification: over.justification } : {})
  })));
  const cids = [];
  for (let i = 0; i < 2; i += 1) cids.push(await upload(i));
  // The third recorded reveal is not in the aggregator's list: the cluster is two of three.
  const third = (changed && changed.third) || {};
  const thirdVector = third.revealVector || third.vector || vector;
  const thirdCid = await upload(2, third);
  return {
    scores: vector,
    justificationCid: cids.join(','),
    reveals: [...cids.map((cid) => ({ cid, scores: vector })), { cid: thirdCid, scores: thirdVector }],
    ...(changed && changed.node)
  };
}

/**
 * Justifications must be pinned before the stub answers, and the stub's answer is
 * synchronous, so each is prepared ahead by the request it will be asked about.
 */
const requestKey = (request) => `${request.cids.join(',')}|${/verdikta-dispute: /.test(request.addendum || '')}`;
async function prepareAnswers(requests, options) {
  const answers = new Map();
  for (const request of requests) {
    const normal = Array.isArray(request) ? { cids: request, addendum: '' } : request;
    answers.set(requestKey(normal), await justificationsFor(normal, options));
  }
  return (request) => {
    const found = answers.get(requestKey(request));
    if (!found) throw new Error(`the stub was asked about an unexpected request: ${request.cids.join(',')}`);
    return found;
  };
}

const claimRequests = () => [set.claims.valid, set.claims.outOfScope, set.claims.editsSource].map((c) => [set.listingCid, c.cid]);
const everyRequest = () => [
  ...Object.values(set.claims).map((c) => ({ cids: [c.listingCid || set.listingCid, c.cid], addendum: c.addendum })),
  { cids: [set.claims.dispute.disputeListingCid, set.claims.dispute.cid], addendum: set.claims.dispute.disputeAddendum }
];

async function startChain({ chainId, revertOnEstimate, estimatesBeforeRevert, requests = [], reporting, aiNode, change } = {}) {
  chain = await startStubChain({
    abi: AGGREGATOR_ABI,
    chainId,
    revertOnEstimate,
    estimatesBeforeRevert,
    answer: await prepareAnswers([...everyRequest(), ...NIGHTLY.cids, [INCOMPLETE_JURY_CID], ...requests], { reporting, aiNode, change })
  });
  return chain;
}

/** The same answers on a v2 aggregator (test/helpers/stub-chain-v2.js): L4 has to draw and promote to get them. */
async function startChainV2({ credit, revertOnEstimate, requests = [], reporting, aiNode, change } = {}) {
  chain = await startStubChainV2({
    abi: V2_ABI,
    credit,
    revertOnEstimate,
    answer: await prepareAnswers([...everyRequest(), ...NIGHTLY.cids, [INCOMPLETE_JURY_CID], ...requests], { reporting, aiNode, change })
  });
  return chain;
}

/**
 * node src/index.js l4 …, with the environment the workflow's step gives it and nothing inherited.
 * The stub chain is a v1 aggregator, so these runs name v1 (config.l4.protocol is v2 on beacon);
 * v2's round is tested against a fork of the real contracts (l4-v2-fork.test.js).
 */
function l4(args, env = {}, { cwd = dir } = {}) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [INDEX, 'l4', ...args], {
      cwd,
      env: {
        PATH: process.env.PATH,
        RPC_URL: chain ? chain.url : 'http://127.0.0.1:9',
        AGGREGATOR_ADDRESS: chain ? chain.aggregator : undefined,
        L4_PROTOCOL: 'v1',
        E2E_WALLET_PRIVATE_KEY: ethers.Wallet.createRandom().privateKey,
        IPFS_GATEWAY: ipfs.url,
        ...env
      }
    });
    let out = '';
    child.stdout.on('data', (c) => { out += c; });
    child.stderr.on('data', (c) => { out += c; });
    child.on('close', (code) => resolve({ code, out }));
  });
}

const versions = ['--expect-common', COMMON, '--expect-release', RELEASE];

beforeEach(async () => {
  dir = fs.mkdtempSync(path.join(os.tmpdir(), 'e2e-l4-cli-'));
  ipfs = await startLocalIpfs({ pinKey: 'local-test-key' });
  set = await F.makeClaimSet({ image: IMAGE, baseCommit: BASE_COMMIT, coldImage: COLD_IMAGE, repo, put: ipfs.put });
  claimKeyOf = new Map(Object.entries(set.claims).map(([key, c]) => [c.cid, key]));
  const claimSet = path.join(dir, 'claim-set.json');
  fs.writeFileSync(claimSet, JSON.stringify(F.claimSetFile(set)));
  // The committed scenarios, with their claim set in a file the test made.
  const committed = JSON.parse(fs.readFileSync(path.join(E2E, 'scenarios', 'scenarios.json'), 'utf8'));
  scenariosFile = path.join(dir, 'scenarios.json');
  fs.writeFileSync(scenariosFile, JSON.stringify(committed.map((s) => {
    const quick = s.watchSeconds ? { watchSeconds: 1 } : {};
    if (s.suite === 'l4-claim') return { ...s, claimSet, ...quick };
    if (s.cidFile) return { ...s, cidFile: path.join(E2E, s.cidFile) };
    return { ...s, ...quick };
  })));
  chain = null;
});

afterEach(async () => {
  if (chain) await chain.close();
  await ipfs.close();
  fs.rmSync(dir, { recursive: true, force: true });
});

describe('L4 refuses a claim scenario on anything but the canary class: every flag combination', () => {
  const dispatchBlank = { L4_CLASS_ID: '', L4_SCENARIO: '', L4_EXPECT_COMMON: '', L4_EXPECT_RELEASE: '' };
  const named = ['--scenario', 'claim-l4-valid'];

  it.each([
    ['--scenario and no --class-id', named, {}],
    ['--scenario and blank dispatch inputs', named, dispatchBlank],
    ['L4_SCENARIO with a blank class input', [], { ...dispatchBlank, L4_SCENARIO: 'claim-l4-valid' }],
    ['--class-id 128', [...named, '--class-id', '128'], {}],
    ['--class-id 128 with the versions named', [...named, '--class-id', '128', ...versions], {}],
    ['L4_CLASS_ID=128', named, { L4_CLASS_ID: '128' }],
    ['L4_CLASS_ID=128 by dispatch, versions named', [], { L4_SCENARIO: 'claim-l4-valid', L4_CLASS_ID: '128', L4_EXPECT_COMMON: COMMON, L4_EXPECT_RELEASE: RELEASE }],
    ['--class-id 128 over L4_CLASS_ID=5555', [...named, '--class-id', '128', ...versions], { L4_CLASS_ID: '5555' }],
    ['a blank --class-id', [...named, '--class-id', ''], {}],
    ['the versions named and no class', [...named, ...versions], {}],
    ['class 133', [...named, '--class-id', '133', ...versions], {}],
    ['class 0', [...named, '--class-id', '0', ...versions], {}],
    ['--assert-winner and no class', [...named, '--assert-winner'], {}],
    ['all three claim scenarios', ['--scenario', ALL_CLAIMS], {}],
    ['a text scenario beside a claim', ['--scenario', 'canonical-vuln,claim-l4-valid', ...versions], {}],
    ['a claim beside a text scenario, class 128', ['--scenario', 'claim-l4-runner-gate,canonical-vuln', '--class-id', '128', ...versions], {}]
  ])('%s: exit 1 and no RPC call at all', async (_name, args, env) => {
    await startChain();
    const r = await l4([...args, '--scenarios', scenariosFile], env);
    expect(r.out).toMatch(/run only on the canary class 5555/);
    expect(r.code).toBe(1);
    expect(chain.calls).toEqual([]);
    expect(chain.sent).toEqual([]);
  });

  it('the committed scenarios refuse on the class first, whether or not their claim set is pinned', async () => {
    await startChain();
    const r = await l4(['--scenario', 'claim-l4-valid']);
    expect(r.out).toMatch(/run only on the canary class 5555/);
    expect(r.code).toBe(1);
    expect(chain.calls).toEqual([]);
  });

  it('a hand-written scenario with a disclosure line, in another scenarios file, counts as a claim', async () => {
    await startChain();
    const file = path.join(dir, 'mine.json');
    fs.writeFileSync(file, JSON.stringify([{ id: 'mine', cids: [set.listingCid, set.claims.valid.cid], addendum: set.claims.valid.addendum, modes: ['commit-reveal'] }]));
    const r = await l4(['--scenario', 'mine', '--scenarios', file, ...versions]);
    expect(r.out).toMatch(/mine.*5555/s);
    expect(r.code).toBe(1);
    expect(chain.calls).toEqual([]);
    // Unnamed, in a full run of that file, it is refused all the same.
    const full = await l4(['--scenarios', file]);
    expect(full.code).toBe(1);
    expect(chain.calls).toEqual([]);
  });

  it('L4 still refuses the L2 claim scenarios by name', async () => {
    await startChain();
    const r = await l4(['--scenario', 'claim-valid', '--class-id', '5555', ...versions, '--scenarios', scenariosFile]);
    expect(r.out).toMatch(/claim-valid.*L2/s);
    expect(r.code).toBe(1);
    expect(chain.calls).toEqual([]);
  });

  it('it refuses without a wallet or an RPC URL too: the class comes first, and it asks for neither', async () => {
    const r = await l4(['--scenario', 'claim-l4-valid', '--scenarios', scenariosFile], { RPC_URL: '', E2E_WALLET_PRIVATE_KEY: '' });
    expect(r.out).toMatch(/run only on the canary class 5555/);
    expect(r.code).toBe(1);
  });
});

describe('with the canary class, the other refusals', () => {
  const canary = () => ['--scenario', 'claim-l4-valid', '--class-id', '5555', '--scenarios', scenariosFile];

  it.each([
    ['neither version', [], /--expect-common.*--expect-release/s],
    ['no --expect-release', ['--expect-common', COMMON], /--expect-release/],
    ['no --expect-common', ['--expect-release', RELEASE], /--expect-common/]
  ])('%s: exit 1, no RPC call', async (_name, extra, message) => {
    await startChain();
    const r = await l4([...canary(), ...extra]);
    expect(r.out).toMatch(message);
    expect(r.code).toBe(1);
    expect(chain.calls).toEqual([]);
  });

  it('another chain: the id is measured, and nothing is read or sent after it', async () => {
    await startChain({ chainId: 8453 });
    const r = await l4([...canary(), ...versions]);
    expect(r.out).toMatch(/84532/);
    expect(r.code).toBe(1);
    expect(chain.sent).toEqual([]);
    expect(chain.calls).not.toContain('eth_sendRawTransaction');
    expect(chain.calls).not.toContain('eth_getBalance');
  });

  it('selection would revert: estimateGas fails, so nothing is sent', async () => {
    await startChain({ revertOnEstimate: true });
    const r = await l4([...canary(), ...versions]);
    expect(r.out).toMatch(/estimat/i);
    expect(r.code).toBe(1);
    expect(chain.sent).toEqual([]);
  });

  it('no claim set at the path the scenario names: exit 1, no RPC call, and how to build it', async () => {
    await startChain();
    const file = path.join(dir, 'unpinned.json');
    const committed = JSON.parse(fs.readFileSync(scenariosFile, 'utf8'));
    fs.writeFileSync(file, JSON.stringify(committed.map((s) => (s.suite === 'l4-claim' ? { ...s, claimSet: path.join(dir, 'not-pinned-yet.json') } : s))));
    const r = await l4(['--scenario', 'claim-l4-valid', '--class-id', '5555', ...versions, '--scenarios', file]);
    expect(r.out).toMatch(/build-l4-claims/);
    expect(r.code).toBe(1);
    expect(chain.calls).toEqual([]);
  });
});

describe('--class-id 5555 --expect-common --expect-release runs the claim scenarios', () => {
  it('sends each on class 5555, as [listing, claim] with the disclosure line, and passes', async () => {
    await startChain();
    const report = path.join(dir, 'l4.json');
    const r = await l4(['--scenario', ALL_CLAIMS, '--class-id', '5555', ...versions, '--scenarios', scenariosFile, '--report', report]);
    expect(r.out).not.toMatch(/FAIL/);
    expect(r.code).toBe(0);
    expect(chain.sent.map((tx) => tx.requestedClass)).toEqual([5555, 5555, 5555]);
    expect(chain.sent.map((tx) => tx.cids)).toEqual(claimRequests());
    expect(chain.sent.map((tx) => tx.addendum)).toEqual([set.claims.valid.addendum, set.claims.outOfScope.addendum, set.claims.editsSource.addendum]);
    for (const tx of chain.sent) expect(codeReview.parseAddendum(tx.addendum).ok).toBe(true);
    expect(chain.sent.every((tx) => tx.to.toLowerCase() === chain.aggregator)).toBe(true);
    const json = JSON.parse(fs.readFileSync(report, 'utf8'));
    expect(json.summary).toMatchObject({ passed: 4, failed: 0, total: 4 });
    const names = json.cases.flatMap((c) => c.checks.map((x) => x.name));
    expect(names).toEqual(expect.arrayContaining(['arbiter.verdiktaCommon===expected', 'arbiter.release===expected', 'claim.verdictSource', 'claim.reportHashAgrees']));
  });

  it('the dispatch form: the same run from the L4_* variables alone', async () => {
    await startChain();
    const r = await l4(['--scenarios', scenariosFile], { L4_CLASS_ID: '5555', L4_SCENARIO: ALL_CLAIMS, L4_EXPECT_COMMON: COMMON, L4_EXPECT_RELEASE: RELEASE });
    expect(r.code).toBe(0);
    expect(chain.sent.map((tx) => tx.requestedClass)).toEqual([5555, 5555, 5555]);
  });

  it('prints the aggregator\'s response timeout on a claim run: G2 reads 900, and a lower one does not fail', async () => {
    await startChain();
    const r = await l4(['--scenario', 'claim-l4-front-gate', '--class-id', '5555', ...versions, '--scenarios', scenariosFile]);
    expect(r.out).toMatch(/responseTimeoutSeconds=300/);
    expect(r.code).toBe(0);
  });

  it('fails when an arbiter reports another build', async () => {
    await startChain({ reporting: { ...arbiter, release: 'ffff000 2026-11-03T00:00:00Z' } });
    const r = await l4(['--scenario', 'claim-l4-valid', '--class-id', '5555', ...versions, '--scenarios', scenariosFile]);
    expect(r.code).toBe(1);
    expect(r.out).toMatch(/arbiter\.release===expected/);
    await chain.close();
    await startChain({ reporting: { ...arbiter, verdiktaCommon: '1.8.0' } });
    const other = await l4(['--scenario', 'claim-l4-valid', '--class-id', '5555', ...versions, '--scenarios', scenariosFile]);
    expect(other.code).toBe(1);
    expect(other.out).toMatch(/arbiter\.verdiktaCommon===expected/);
  });

  it('fails when the arbiters did not do what the scenario is for', async () => {
    // The valid claim's scenario, answered as if its gate had failed.
    claimKeyOf.set(set.claims.valid.cid, 'outOfScope');
    await startChain();
    const r = await l4(['--scenario', 'claim-l4-valid', '--class-id', '5555', ...versions, '--scenarios', scenariosFile]);
    expect(r.code).toBe(1);
    expect(r.out).toMatch(/claim\.verdictSource/);
  });
});

describe('the nightly: the project\'s own archive, on class 128, with the calldata it always had', () => {
  const schedule = { L4_CLASS_ID: '', L4_EXPECT_COMMON: '', L4_EXPECT_RELEASE: '', L4_SCENARIO: '' };
  const nightly = ['--junit', 'results/l4.xml', '--report', 'results/l4.json'];

  const assertNightly = (r) => {
    expect(chain.sent.map((tx) => tx.requestedClass)).toEqual(NIGHTLY.ids.map(() => NIGHTLY.classId));
    expect(chain.sent.map((tx) => tx.cids)).toEqual(NIGHTLY.cids);
    expect(chain.sent.map((tx) => tx.addendum)).toEqual(NIGHTLY.ids.map(() => ''));
    // The example-frontend's package is manual-only: the run says it left it out, and never sends it.
    expect(chain.sent.flatMap((tx) => tx.cids)).not.toContain(INCOMPLETE_JURY_CID);
    expect(r.out).toContain('skipping "incomplete-jury": manualOnly');
    for (const tx of chain.sent) {
      expect(tx.alpha).toBe(NIGHTLY.alpha);
      expect(tx.maxOracleFee).toBe(NIGHTLY.maxOracleFee);
      expect(tx.estimatedBaseCost).toBe(NIGHTLY.estimatedBaseCost);
      expect(tx.maxFeeScaling).toBe(NIGHTLY.maxFeeScaling);
      expect(tx.value).toBe(NIGHTLY.value);
    }
    // Nothing new is asked of the chain, and no version is required of it.
    expect(chain.reads).not.toContain('responseTimeoutSeconds');
  };

  it('the committed scenarios on the schedule\'s blank inputs: class 128, canonical-vuln alone, the same calldata', async () => {
    await startChain();
    const r = await l4(nightly, schedule, { cwd: dir });
    expect(r.code).toBe(0);
    assertNightly(r);
    const json = JSON.parse(fs.readFileSync(path.join(dir, 'results', 'l4.json'), 'utf8'));
    expect(json.cases.map((c) => c.id)).toEqual(NIGHTLY.ids);
    expect(json.cases.flatMap((c) => c.checks.map((x) => x.name)).filter((n) => n.startsWith('claim.') || n.startsWith('metric.'))).toEqual([]);
    expect(chain.calls).not.toContain('eth_getLogs');
    expect(chain.reads).not.toContain('getAggregationStatus');
  });

  it('the same once a claim set exists: a pinned claim set does not reach the nightly', async () => {
    await startChain();
    const r = await l4([...nightly, '--scenarios', scenariosFile], schedule);
    expect(r.code).toBe(0);
    assertNightly(r);
  });

  it('a failed gas estimate still falls back to the configured limit, as before', async () => {
    await startChain({ revertOnEstimate: true });
    const r = await l4(nightly, schedule);
    expect(r.code).toBe(0);
    assertNightly(r);
    expect(r.out).toMatch(/using configured gasLimit=4000000/);
  });

  it('the canary gate\'s dispatch (class 5555, no scenario) runs the same default set on 5555, with no claim among them', async () => {
    await startChain();
    const r = await l4(nightly, { ...schedule, L4_CLASS_ID: '5555' });
    expect(r.code).toBe(0);
    expect(chain.sent.map((tx) => tx.requestedClass)).toEqual(NIGHTLY.ids.map(() => 5555));
    expect(chain.sent.map((tx) => tx.cids)).toEqual(NIGHTLY.cids);
  });

  it('incomplete-jury, the example-frontend\'s package, never reaches the nightly\'s class, and names its release', async () => {
    await startChain();
    const byFlag = await l4(['--scenario', 'incomplete-jury'], schedule);
    expect(byFlag.code).toBe(1);
    expect(byFlag.out).toMatch(/"incomplete-jury" run only on the canary class 5555, and this run resolved to class 128/);
    const byDispatch = await l4([], { ...schedule, L4_CLASS_ID: '5555', L4_SCENARIO: 'incomplete-jury' });
    expect(byDispatch.code).toBe(1);
    expect(byDispatch.out).toMatch(/"incomplete-jury" are a release gate, and need --expect-common and --expect-release/);
    expect(chain.calls).toEqual([]);
    expect(chain.sent).toEqual([]);
  });

  it('the workflow still runs the nightly with no class and no scenario on its command line', () => {
    const yml = fs.readFileSync(path.join(E2E, '..', '.github', 'workflows', 'e2e.yml'), 'utf8');
    expect(yml).toContain("- cron: '0 7 * * *'");
    expect(yml).toContain('L4_CLASS_ID: ${{ inputs.class_id }}');
    expect(yml).toContain('L4_SCENARIO: ${{ inputs.scenario }}');
    expect(yml).toContain('node src/index.js l4 --junit results/l4.xml --report results/l4.json\n');
    // The dispatch's scenario input is blank by default, so a dispatch selects what the nightly
    // does, and no workflow line names incomplete-jury.
    expect(yml).toMatch(/\n {6}scenario:\n {8}description: [^\n]*\n {8}type: string\n {8}default: ''\n/);
    expect(yml).not.toContain('incomplete-jury');
    const config = JSON.parse(fs.readFileSync(path.join(E2E, 'config', 'e2e-config.json'), 'utf8'));
    expect(config.l4).toEqual({
      protocol: 'v2',
      network: 'base_sepolia',
      rpcUrl: 'https://sepolia.base.org',
      aggregatorAddresses: {
        v1: '0xe8a385E473EA710c5a88Cc72681a16a26fe380e4',
        v2: '0x6EC2C84b0625Ca4CA67516A323F6e23f3a8C2033'
      },
      classId: 128,
      fees: { alpha: 500, maxOracleFee: '150000000000000', minFee: '0', estimatedBaseCost: '8000000000', maxFeeScaling: 5 },
      jury: { K: 6, M: 5, N: 4, P: 3, timeout: 900 },
      withBeacons: false,
      pollIntervalMs: 20000,
      timeoutMs: 900000,
      gasLimit: 4000000
    });
  });
});

describe('node A6c: the canary scenarios, through the CLI', () => {
  const run = (ids, extra = []) => l4(['--scenario', ids, '--class-id', '5555', ...versions, '--scenarios', scenariosFile, ...extra]);
  const armed = ['--expect-fault-switch', 'armed'];
  const reportOf = async (ids, extra = []) => {
    const file = path.join(dir, 'report.json');
    const r = await run(ids, [...extra, '--report', file]);
    return { ...r, json: JSON.parse(fs.readFileSync(file, 'utf8')) };
  };
  const startArmed = (o = {}) => startChain({ reporting: armedArbiter, aiNode: 'armed', ...o });

  describe('every recorded reveal, not the cluster', () => {
    it('reads the reveal transactions: the arbiter outside the cluster is compared too', async () => {
      await startChain();
      const r = await run('claim-l4-valid');
      expect(r.out).not.toMatch(/FAIL/);
      expect(r.code).toBe(0);
      expect(r.out).toMatch(/3 recorded reveal/);
      expect(chain.calls).toEqual(expect.arrayContaining(['eth_getLogs', 'eth_getTransactionByHash']));
    });

    it('fails when the third arbiter has another report hash, though the cluster agrees', async () => {
      await startChain({ change: { valid: () => ({ third: { justification: `${evidence('jury', set.listingCid, set.claims.valid.cid, 'd'.repeat(64))}\n\nThe panel.` } }) } });
      const r = await run('claim-l4-valid');
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/claim\.reportHashAgrees.*2 report hash/);
      expect(r.out).toMatch(/P1/);
    });

    it('fails when the logs leave out a reveal outside the cluster: the aggregator\'s count says there are three', async () => {
      await startChain({ change: { valid: () => ({ node: { hiddenLogs: 1 } }) } });
      const { code, out, json } = await reportOf('claim-l4-valid');
      expect(code).toBe(1);
      expect(out).toMatch(/claim\.revealsComplete.*recorded 3 response/);
      expect(json.cases[0].metrics.rounds[0].validMass).toEqual([]);
      expect(chain.reads).toContain('getAggregationStatus');
    }, 60000);

    it('fails when a node behind the chain shows an open round with two responses and logs to match: a count from an open round is no count', async () => {
      await startChain({ change: { valid: () => ({ node: { hiddenLogs: 1, staleStatus: true } }) } });
      const { code, out, json } = await reportOf('claim-l4-valid');
      expect(code).toBe(1);
      expect(out).toMatch(/claim\.revealsComplete.*no complete round was read/);
      expect(json.cases[0].metrics.rounds[0].validMass).toEqual([]);
    }, 60000);

    it('a node that catches up within the retries is fine: the read waits for a complete round', async () => {
      await startChain({ change: { valid: () => ({ node: { staleStatus: 1 } }) } });
      const { code, out, json } = await reportOf('claim-l4-valid');
      expect(out).not.toMatch(/FAIL/);
      expect(code).toBe(0);
      expect(json.cases[0].metrics.rounds[0].validMass).toEqual([100, 100, 100]);
    }, 60000);

    it('duplicate slots fail the check and give no σ: three logs of two arbiters are not three arbiters', async () => {
      await startChain({ change: { valid: () => ({ node: { sameSlots: true } }) } });
      const { code, out, json } = await reportOf('claim-l4-valid');
      expect(code).toBe(1);
      expect(out).toMatch(/claim\.revealsComplete.*in 1 slot/);
      expect(json.cases[0].metrics.rounds[0].validMass).toEqual([]);
      expect(summarize(json.cases[0].metrics.rounds).sigma.usable).toBe(0);
    }, 60000);

    it('fails when an upload is not what the arbiter revealed on-chain', async () => {
      await startChain({ change: { outOfScope: () => ({ third: { revealVector: [0n, 1000000n, 0n, 0n, 0n, 0n] } }) } });
      const r = await run('claim-l4-front-gate');
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/claim\.revealMatchesUpload/);
    });
  });

  describe('the determinism PoCs', () => {
    it('time, randomness and flaky each pass on what their scenario says', async () => {
      await startChain();
      const r = await run('claim-l4-time-dependent,claim-l4-randomness-dependent,claim-l4-flaky');
      expect(r.out).not.toMatch(/FAIL/);
      expect(r.code).toBe(0);
      expect(chain.sent.map((tx) => tx.cids[1])).toEqual([set.claims.timeDependent.cid, set.claims.randomnessDependent.cid, set.claims.flaky.cid]);
    });
  });

  describe('an abstention: nobody commits, and the control shows the arbiters are there', () => {
    it('registry failure: the listing\'s digest, then what must settle: out of scope on that listing, and a runner gate', async () => {
      await startChain();
      const { code, out, json } = await reportOf('claim-l4-registry-failure');
      expect(out).not.toMatch(/FAIL/);
      expect(code).toBe(0);
      expect(chain.sent.map((tx) => tx.cids)).toEqual([
        [set.claims.registryFailure.listingCid, set.claims.registryFailure.cid],
        [set.claims.registryControl.listingCid, set.claims.registryControl.cid],
        [set.listingCid, set.claims.editsSource.cid]
      ]);
      const names = json.cases[0].checks.map((c) => c.name);
      expect(names).toEqual(expect.arrayContaining(['claim.noCommit', 'claim.noVerdict', 'control.front-gate.claim.gate', 'control.runner-gate.claim.gate']));
      expect(names).not.toContain('evaluation.fulfilled');
    });

    it('says how to finalize, and does not: a finalize applies penalties, an owner\'s call', async () => {
      await startChain();
      const r = await run('claim-l4-registry-failure');
      expect(r.out).toMatch(/finalizeEvaluationTimeout/);
      expect(chain.reads).not.toContain('finalizeEvaluationTimeout');
      expect(chain.sent).toHaveLength(3);
    });

    it('fails when an arbiter committed', async () => {
      await startChain({ change: { registryFailure: () => ({ abstain: { abstain: true, commitReceived: 2 } }) } });
      const r = await run('claim-l4-registry-failure');
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/claim\.noCommit/);
    });

    it('fails when the control on that listing did not settle: canaries that are down also commit nothing', async () => {
      await startChain({ change: { registryControl: () => ({ abstain: { abstain: true } }) } });
      const r = await reportOf('claim-l4-registry-failure', []);
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/control\.front-gate\.evaluation\.fulfilled/);
    }, 60000);

    it('fails when the runner gate did not settle: a runner that is down also commits nothing', async () => {
      await startChain({ change: { editsSource: () => ({ abstain: { abstain: true } }) } });
      const r = await reportOf('claim-l4-registry-failure', []);
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/control\.runner-gate\.evaluation\.fulfilled/);
    }, 60000);

    it('a control that cannot start fails its scenario', async () => {
      await startChain({ estimatesBeforeRevert: 1 });
      const r = await reportOf('claim-l4-registry-failure', []);
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/control\.front-gate\.started/);
    }, 60000);

    it('fails when a verdict came', async () => {
      await startChain({ change: { registryFailure: () => ({ answer: true }) } });
      const r = await run('claim-l4-registry-failure');
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/claim\.no(Verdict|Commit)/);
    });

    it('cancellation: armed, nobody commits, and a valid claim then reaches the jury: providers and the runner were up', async () => {
      await startArmed();
      const r = await run('claim-l4-cancellation', armed);
      expect(r.out).not.toMatch(/FAIL/);
      expect(r.code).toBe(0);
      expect(chain.sent.map((tx) => tx.cids[1])).toEqual([set.claims.faultCancellation.cid, set.claims.valid.cid]);
    });

    it('cancellation fails when the jury was not there to reach', async () => {
      await startArmed({ change: { valid: () => ({ abstain: { abstain: true } }) } });
      const r = await run('claim-l4-cancellation', armed);
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/control\.valid\.evaluation\.fulfilled/);
    }, 60000);
  });

  describe('a jury that cannot be whole: nobody commits, and the control shows the arbiters are there', () => {
    const CANONICAL = NIGHTLY.cids[0];
    const failedChecks = (json) => json.cases[0].checks.filter((c) => !c.ok).map((c) => c.name);

    it('incomplete-jury: the request, the watch, then canonical-vuln settles on the release the run names', async () => {
      await startChain();
      const { code, out, json } = await reportOf('incomplete-jury');
      expect(out).not.toMatch(/FAIL/);
      expect(code).toBe(0);
      expect(chain.sent.map((tx) => tx.cids)).toEqual([[INCOMPLETE_JURY_CID], CANONICAL]);
      expect(chain.sent.map((tx) => tx.requestedClass)).toEqual([5555, 5555]);
      // A text scenario: one case, and no claim metrics.
      expect(json.cases.map((c) => c.id)).toEqual(['incomplete-jury']);
      expect(json.cases[0].checks.map((c) => c.name)).toEqual([
        'tx.mined', 'event.RequestAIEvaluation', 'round.noCommit', 'round.noVerdict',
        'control.canonical-vuln.tx.mined', 'control.canonical-vuln.event.RequestAIEvaluation', 'control.canonical-vuln.evaluation.fulfilled',
        'control.canonical-vuln.scores.isNumericArray', 'control.canonical-vuln.scores.length>=minOutcomes',
        'control.canonical-vuln.scores.sum≈1,000,000', 'control.canonical-vuln.scores.allNonNegative',
        'control.canonical-vuln.justificationCid.valid', 'control.canonical-vuln.justification.fetchableJson',
        'control.canonical-vuln.arbiter.versions', 'control.canonical-vuln.arbiter.verdiktaCommon===expected', 'control.canonical-vuln.arbiter.release===expected'
      ]);
    });

    it('says how to finalize, and does not: a finalize applies penalties, an owner\'s call', async () => {
      await startChain();
      const r = await run('incomplete-jury');
      expect(r.out).toMatch(/left unfinalized.*finalizeEvaluationTimeout/);
      expect(chain.reads).not.toContain('finalizeEvaluationTimeout');
      expect(chain.sent).toHaveLength(2);
    });

    it('fails when an arbiter committed: one juror\'s scores on the way to being the jury\'s', async () => {
      await startChain({ change: { incompleteJury: () => ({ abstain: { abstain: true, commitReceived: 1 } }) } });
      const { code, json } = await reportOf('incomplete-jury');
      expect(code).toBe(1);
      expect(failedChecks(json)).toEqual(['round.noCommit']);
    });

    it('fails when the round settled, as it did before the rule', async () => {
      await startChain({ change: { incompleteJury: () => ({ answer: true }) } });
      const { code, json } = await reportOf('incomplete-jury');
      expect(code).toBe(1);
      expect(failedChecks(json)).toEqual(['round.noCommit', 'round.noVerdict']);
    });

    it('fails when the control did not settle: canaries that are down commit nothing either', async () => {
      await startChain({ change: { canonical: () => ({ abstain: { abstain: true } }) } });
      const { code, json } = await reportOf('incomplete-jury');
      expect(code).toBe(1);
      expect(failedChecks(json)).toEqual(['control.canonical-vuln.evaluation.fulfilled']);
    }, 60000);

    it('fails when the arbiters that answered the control are on another release: the silence was another build\'s', async () => {
      await startChain({ reporting: { ...arbiter, release: 'ffff000ffff000 2026-11-01T00:00:00Z' } });
      const { code, json } = await reportOf('incomplete-jury');
      expect(code).toBe(1);
      expect(failedChecks(json)).toEqual(['control.canonical-vuln.arbiter.release===expected']);
    });

    it('a control that cannot start fails its scenario', async () => {
      await startChain({ estimatesBeforeRevert: 1 });
      const { code, json } = await reportOf('incomplete-jury');
      expect(code).toBe(1);
      expect(failedChecks(json)).toEqual(['control.canonical-vuln.started']);
    }, 60000);

    it('a request that selection would revert is not sent', async () => {
      await startChain({ revertOnEstimate: true });
      const { code, json } = await reportOf('incomplete-jury');
      expect(code).toBe(1);
      expect(json.cases[0].error).toMatch(/gas estimation failed .*: the request was not sent/);
      expect(chain.sent).toEqual([]);
    });

    it('a text scenario named beside it runs on the canary class too, and is held to the versions', async () => {
      await startChain();
      const { code, json } = await reportOf('canonical-vuln,incomplete-jury');
      expect(code).toBe(0);
      expect(json.cases.map((c) => c.id)).toEqual(['canonical-vuln', 'incomplete-jury']);
      expect(chain.sent.map((tx) => tx.requestedClass)).toEqual([5555, 5555, 5555]);
    });
  });

  describe('the fault switch, as the run names it', () => {
    it.each(['claim-l4-near-limit-juror', 'claim-l4-provider-timeout', 'claim-l4-slow-justifier', 'claim-l4-cancellation'])('%s refuses without --expect-fault-switch armed: exit 1, no RPC call', async (id) => {
      await startChain();
      const r = await run(id);
      expect(r.out).toMatch(/--expect-fault-switch armed/);
      expect(r.code).toBe(1);
      expect(chain.calls).toEqual([]);
    });

    it('a mistyped state: exit 1, no RPC call', async () => {
      await startChain();
      const r = await run('claim-l4-valid', ['--expect-fault-switch', 'on']);
      expect(r.code).toBe(1);
      expect(chain.calls).toEqual([]);
    });

    it('still refuses on any other class first', async () => {
      await startChain();
      const r = await l4(['--scenario', 'claim-l4-near-limit-juror', '--class-id', '128', ...versions, ...armed, '--scenarios', scenariosFile]);
      expect(r.out).toMatch(/run only on the canary class 5555/);
      expect(r.code).toBe(1);
      expect(chain.calls).toEqual([]);
    });

    it('near-limit, timeout with retry, slow justifier: each passes on what the verdict says happened', async () => {
      await startArmed();
      const r = await run('claim-l4-near-limit-juror,claim-l4-provider-timeout,claim-l4-slow-justifier', armed);
      expect(r.out).not.toMatch(/FAIL/);
      expect(r.code).toBe(0);
    });

    it('a fault the switch refused fails its scenario, naming why', async () => {
      await startArmed({ change: { faultNearLimit: () => ({ json: { metadata: { verdict_source: 'code-review-jury', canary_fault_ai_node: 'armed', canary_fault: { fault: 'near-limit-juror', refused: 'REQUEST_CLASS 128' } } } }) } });
      const r = await run('claim-l4-near-limit-juror', armed);
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/claim\.faultApplied.*REQUEST_CLASS/);
    });

    it('the dispatch form: L4_EXPECT_FAULT_SWITCH', async () => {
      await startArmed();
      const r = await l4(['--scenarios', scenariosFile], { L4_CLASS_ID: '5555', L4_SCENARIO: 'claim-l4-slow-justifier', L4_EXPECT_COMMON: COMMON, L4_EXPECT_RELEASE: RELEASE, L4_EXPECT_FAULT_SWITCH: 'armed' });
      expect(r.code).toBe(0);
    });

    it('the default: a claim fails while any arbiter is armed, so a canary cannot be left that way', async () => {
      await startChain({ reporting: armedArbiter });
      const r = await run('claim-l4-valid');
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/claim\.faultSwitch/);
    });

    it('the default: a claim fails while an AI Node keeps its key', async () => {
      await startChain({ aiNode: 'armed' });
      const r = await run('claim-l4-valid');
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/claim\.aiNodeFaultSwitch/);
    });

    it('armed, a claim the plan does not name stays untouched', async () => {
      await startArmed();
      const r = await run('claim-l4-valid,claim-l4-near-limit-juror', armed);
      expect(r.out).not.toMatch(/FAIL/);
      expect(r.code).toBe(0);
    });
  });

  describe('the cold cache', () => {
    it('reports the pull from the runner\'s own fact', async () => {
      await startChain();
      const { code, out, json } = await reportOf('claim-l4-cold-cache');
      expect(out).not.toMatch(/FAIL/);
      expect(code).toBe(0);
      expect(chain.sent[0].cids).toEqual([set.claims.coldCache.listingCid, set.claims.coldCache.cid]);
      expect(json.cases[0].metrics.rounds[0].image).toEqual([{ cache: 'pulled', durationMs: 21000 }, { cache: 'pulled', durationMs: 21000 }, { cache: 'pulled', durationMs: 21000 }]);
    });

    it('fails on a repeat within 15 minutes, which only an arbiter\'s kept run answered, and that round is no latency sample', async () => {
      await startChain({ change: { coldCache: () => ({ json: { metadata: { verdict_source: 'code-review-jury', canary_fault_ai_node: 'off', runner_image: { cache: 'reused', durationMs: 0 } } } }) } });
      const { code, out, json } = await reportOf('claim-l4-cold-cache');
      expect(code).toBe(1);
      expect(out).toMatch(/claim\.imageCold.*reused/);
      expect(json.cases[0].metrics.rounds[0].runReused).toBe(true);
      expect(summarize(json.cases[0].metrics.rounds).latency.n).toBe(0);
    });

    it('fails on an image already there', async () => {
      await startChain({ change: { coldCache: () => ({ json: { metadata: { verdict_source: 'code-review-jury', canary_fault_ai_node: 'off', runner_image: { cache: 'hit', durationMs: 1 } } } }) } });
      const r = await run('claim-l4-cold-cache');
      expect(r.code).toBe(1);
      expect(r.out).toMatch(/claim\.imageCold/);
    });
  });

  describe('a dispute', () => {
    it('two rounds, as the contract composes them, and a flip is a fact it records', async () => {
      await startChain({ change: { dispute: ({ disputed }) => (disputed ? { vector: INVALID_VECTOR } : {}) } });
      const { code, out, json } = await reportOf('claim-l4-dispute');
      expect(out).not.toMatch(/FAIL/);
      expect(code).toBe(0);
      expect(chain.sent).toHaveLength(2);
      expect(chain.sent[0].addendum).toBe(set.claims.dispute.addendum);
      expect(chain.sent[1].addendum).toBe(set.claims.dispute.disputeAddendum);
      expect(chain.sent[0].cids).toEqual([set.listingCid, set.claims.dispute.cid]);
      expect(chain.sent[1].cids).toEqual([set.claims.dispute.disputeListingCid, set.claims.dispute.cid]);
      expect(chain.sent.map((tx) => tx.requestedClass)).toEqual([5555, 5555]);
      expect(json.cases[0].metrics.dispute).toMatchObject({ countable: true, flipped: true, before: 'HIGH', after: 'INVALID' });
    });

    it('a verdict that holds is a fact too', async () => {
      await startChain();
      const { code, json } = await reportOf('claim-l4-dispute');
      expect(code).toBe(0);
      expect(json.cases[0].metrics.dispute).toMatchObject({ countable: true, flipped: false });
    });

    it('a first verdict the contract would not let a maker dispute: no second round, no sample, and the run says so', async () => {
      await startChain({ change: { dispute: () => ({ vector: INVALID_VECTOR }) } });
      const { code, out, json } = await reportOf('claim-l4-dispute');
      expect(chain.sent).toHaveLength(1);
      expect(json.cases[0].metrics.dispute).toMatchObject({ countable: false });
      expect(out).toMatch(/not a valid outcome/);
      expect(code).toBe(0);
    });

    it('fails when the second round names no statement, and that round is no sample of a flip', async () => {
      await startChain({ change: { dispute: ({ disputed }) => (disputed ? { json: { metadata: { verdict_source: 'code-review-jury', canary_fault_ai_node: 'off' } } } : {}) } });
      const { code, out, json } = await reportOf('claim-l4-dispute');
      expect(code).toBe(1);
      expect(out).toMatch(/claim\.disputeStatement/);
      expect(json.cases[0].metrics.dispute.countable).toBe(false);
    });

    it('a vector settlement cannot read fails the round, and the measurements stay', async () => {
      await startChain({ change: { dispute: ({ disputed }) => (disputed ? { vector: [1n, 2n, 3n, 4n, 5n, 6n] } : {}) } });
      const { code, out, json } = await reportOf('claim-l4-dispute');
      expect(code).toBe(1);
      expect(out).toMatch(/dispute\.secondSettles/);
      expect(json.cases[0].metrics.rounds).toHaveLength(2);
      expect(json.cases[0].metrics.dispute).toBeUndefined();
    });
  });

  describe('the metrics', () => {
    it('a claim run reports them: no p95 from a few rounds, and σ per round from the reveals', async () => {
      await startChain();
      const { code, out, json } = await reportOf('claim-l4-valid,claim-l4-front-gate');
      expect(code).toBe(0);
      expect(out).toMatch(/metric\.latencyP95.*no p95: 1 of the 20/);
      const metrics = json.cases.find((c) => c.id === 'claim-l4-metrics');
      expect(metrics.checks.map((c) => c.name)).toEqual(['metric.latencyP95', 'metric.validMassSigma', 'metric.settledOutcome', 'metric.disputeFlips']);
      const [valid, gate] = json.cases;
      expect(valid.metrics.rounds[0]).toMatchObject({ kind: 'valid', verdict: 'jury', fault: false, validMass: [100, 100, 100] });
      expect(valid.metrics.rounds[0].latencyMs).toBeGreaterThan(0);
      expect(gate.metrics.rounds[0]).toMatchObject({ kind: 'front-gate', verdict: 'gate' });
    });

    it('the gate reads the reports a run wrote', async () => {
      await startChain();
      const { json } = await reportOf('claim-l4-valid');
      expect(json.cases[0].metrics).toBeDefined();
      const gated = require('child_process').spawnSync(process.execPath, [path.join(E2E, 'scripts', 'l4-metrics.js'), path.join(dir, 'report.json')], { encoding: 'utf8' });
      expect(gated.status).toBe(1);
      expect(gated.stdout).toMatch(/no p95: 1 of the 20/);
    });

    it('a jury round with no verdict is a sample against the budget, not a missing one', async () => {
      await startChain({ change: { valid: () => ({ abstain: { abstain: true } }) } });
      const provider = new ethers.JsonRpcProvider(chain.url);
      const wallet = new ethers.Wallet(ethers.Wallet.createRandom().privateKey, provider);
      const aggregator = new ethers.Contract(chain.aggregator, AGGREGATOR_ABI, wallet);
      const config = JSON.parse(fs.readFileSync(path.join(E2E, 'config', 'e2e-config.json'), 'utf8'));
      const l4Config = { ...config.l4, protocol: 'v1', classId: 5555, pollIntervalMs: 1 };
      const ctx = { cfg: {}, provider, aggregator, l4: l4Config, expect: {}, opts: {}, faultSwitch: { ea: 'off', aiNode: 'off' } };
      const request = { cids: [set.listingCid, set.claims.valid.cid], addendum: set.claims.valid.addendum };
      const { round, vector, checks } = await verdictRound(ctx, { id: 'x', minOutcomes: 6 }, request, { kind: 'valid', timeoutMs: 1 });
      provider.destroy();
      expect(vector).toBeNull();
      expect(round).toMatchObject({ kind: 'valid', verdict: 'jury', unfinished: true, validMass: [] });
      expect(checks.find((c) => c.name === 'evaluation.fulfilled').ok).toBe(false);
      expect(summarize([round]).latency).toMatchObject({ n: 1, unfinished: 1, maxMs: Infinity });
    });

    it('a request whose read fails after it was mined is still a round: it counts against the budget', async () => {
      await startChain();
      chain.failReads.add('getEvaluation');
      const provider = new ethers.JsonRpcProvider(chain.url);
      const wallet = new ethers.Wallet(ethers.Wallet.createRandom().privateKey, provider);
      const aggregator = new ethers.Contract(chain.aggregator, AGGREGATOR_ABI, wallet);
      const config = JSON.parse(fs.readFileSync(path.join(E2E, 'config', 'e2e-config.json'), 'utf8'));
      const ctx = { cfg: {}, provider, aggregator, l4: { ...config.l4, protocol: 'v1', classId: 5555, pollIntervalMs: 1 }, expect: {}, opts: {}, faultSwitch: { ea: 'off', aiNode: 'off' } };
      const request = { cids: [set.listingCid, set.claims.valid.cid], addendum: set.claims.valid.addendum };
      const { round, checks } = await verdictRound(ctx, { id: 'x', minOutcomes: 6 }, request, { kind: 'valid', timeoutMs: 200 });
      provider.destroy();
      expect(round).toMatchObject({ verdict: 'jury', unfinished: true });
      expect(checks.find((c) => c.name === 'evaluation.fulfilled').detail).toMatch(/last read/);
    });

    it('a dispute whose second request cannot start keeps the first round\'s measurement', async () => {
      await startChain({ estimatesBeforeRevert: 1 });
      const { code, out, json } = await reportOf('claim-l4-dispute');
      expect(code).toBe(1);
      expect(out).toMatch(/dispute\.started/);
      expect(chain.sent).toHaveLength(1);
      expect(json.cases[0].metrics.rounds).toHaveLength(1);
      expect(json.cases[0].metrics.rounds[0]).toMatchObject({ verdict: 'jury' });
      expect(json.cases[0].metrics.dispute).toBeUndefined();
    });

    it('a request that never started is no sample', async () => {
      await startChain({ revertOnEstimate: true });
      const { code, json } = await reportOf('claim-l4-valid');
      expect(code).toBe(1);
      expect(json.cases[0].metrics).toBeUndefined();
    });

    it('a valid claim answered by a gate fails, and is no jury sample: twenty of them cannot pass the gate', async () => {
      claimKeyOf.set(set.claims.valid.cid, 'outOfScope');
      await startChain();
      const { code, json } = await reportOf('claim-l4-valid');
      expect(code).toBe(1);
      expect(json.cases[0].metrics.rounds[0]).toMatchObject({ kind: 'valid', verdict: 'gate', fault: false });
      expect(summarize(Array.from({ length: 20 }, () => json.cases[0].metrics.rounds[0])).latency.n).toBe(0);
    });

    it('a text-only run has none', async () => {
      await startChain();
      const file = path.join(dir, 'report.json');
      const r = await l4(['--report', file, '--scenarios', scenariosFile], { L4_CLASS_ID: '' });
      expect(r.code).toBe(0);
      const json = JSON.parse(fs.readFileSync(file, 'utf8'));
      expect(json.cases.map((c) => c.id)).toEqual(NIGHTLY.ids);
      expect(json.cases.every((c) => c.metrics === undefined)).toBe(true);
    });
  });
});

describe('node A16: each jury round records what getEvaluation\'s vector settles, and the scenario\'s label', () => {
  const MEDIUM_VECTOR = [0n, 0n, 100000n, 700000n, 200000n, 0n];
  /** The committed scenarios with synthetic labels in place of the owner's LOW (Q71): `null` takes a label away. */
  const labelledFile = (labels) => {
    const file = path.join(dir, 'labelled.json');
    const scenarios = JSON.parse(fs.readFileSync(scenariosFile, 'utf8'));
    fs.writeFileSync(file, JSON.stringify(scenarios.map((s) => {
      if (!Object.prototype.hasOwnProperty.call(labels, s.id)) return s;
      const { expectedClass: _owner, ...rest } = s;
      return labels[s.id] ? { ...rest, expectedClass: labels[s.id] } : rest;
    })));
    return file;
  };
  const reportOf = async (ids, file = scenariosFile) => {
    const report = path.join(dir, 'report.json');
    const r = await l4(['--scenario', ids, '--class-id', '5555', ...versions, '--scenarios', file, '--report', report]);
    return { ...r, json: JSON.parse(fs.readFileSync(report, 'utf8')) };
  };
  const outcomeOf = (json) => json.cases.find((c) => c.id === 'claim-l4-metrics').checks.find((c) => c.name === 'metric.settledOutcome');

  it('settles getEvaluation\'s vector, the aggregator\'s filtered result, not the reveals\'', async () => {
    // Every recorded reveal says HIGH; the vector the aggregator settled says MEDIUM.
    await startChain({ change: { valid: () => ({ node: { scores: MEDIUM_VECTOR } }) } });
    const { code, json } = await reportOf('claim-l4-valid');
    expect(code).toBe(0);
    const [round] = json.cases[0].metrics.rounds;
    expect(round).toMatchObject({ kind: 'valid', verdict: 'jury', settled: { outcome: 'MEDIUM', valid: true }, validMass: [100, 100, 100] });
    expect(outcomeOf(json)).toMatchObject({ ok: true, detail: expect.stringMatching(/by kind: valid \(MEDIUM 1\)$/) });
  });

  it('records the scenario\'s expectedClass when it declares one, and none when it does not', async () => {
    await startChain();
    const labelled = await reportOf('claim-l4-valid', labelledFile({ 'claim-l4-valid': 'HIGH' }));
    expect(labelled.code).toBe(0);
    expect(labelled.json.cases[0].metrics.rounds[0]).toMatchObject({ settled: { outcome: 'HIGH', valid: true }, expectedClass: 'HIGH' });
    expect(outcomeOf(labelled.json).detail).toBe('1 jury round(s) with a settled outcome; 0 settled not valid, INVALID or DUPLICATE (0.0%); 1 of 1 labelled round(s) settled the expected class (100.0%); by kind: valid (HIGH 1)');
    const plain = await reportOf('claim-l4-valid', labelledFile({ 'claim-l4-valid': null }));
    expect(plain.json.cases[0].metrics.rounds[0].settled).toEqual({ outcome: 'HIGH', valid: true });
    expect(plain.json.cases[0].metrics.rounds[0]).not.toHaveProperty('expectedClass');
    expect(outcomeOf(plain.json).detail).toMatch(/no round names an expected class/);
  });

  it('a jury round that settles INVALID against its label is not valid, and the run still passes: it reports, it does not gate', async () => {
    await startChain({ change: { valid: () => ({ vector: [1000000n, 0n, 0n, 0n, 0n, 0n] }) } });
    const { code, out, json } = await reportOf('claim-l4-valid', labelledFile({ 'claim-l4-valid': 'HIGH' }));
    expect(out).not.toMatch(/FAIL/);
    expect(code).toBe(0);
    expect(json.cases[0].metrics.rounds[0]).toMatchObject({ verdict: 'jury', settled: { outcome: 'INVALID', valid: false }, expectedClass: 'HIGH' });
    expect(outcomeOf(json).detail).toMatch(/^1 jury round\(s\) with a settled outcome; 1 settled not valid, INVALID or DUPLICATE \(100\.0%\); 0 of 1 labelled round\(s\) settled the expected class \(0\.0%\)/);
  });

  it('a gate round records its INVALID too, and the metric counts only jury rounds', async () => {
    await startChain();
    const { code, json } = await reportOf('claim-l4-valid,claim-l4-front-gate');
    expect(code).toBe(0);
    expect(json.cases[1].metrics.rounds[0]).toMatchObject({ kind: 'front-gate', verdict: 'gate', settled: { outcome: 'INVALID', valid: false } });
    expect(outcomeOf(json).detail).toMatch(/^1 jury round\(s\) with a settled outcome; 0 settled not valid/);
  });

  it('the dispute scenario\'s two rounds each record theirs, with the scenario\'s label', async () => {
    await startChain({ change: { dispute: ({ disputed }) => (disputed ? { vector: [1000000n, 0n, 0n, 0n, 0n, 0n] } : {}) } });
    const { code, json } = await reportOf('claim-l4-dispute', labelledFile({ 'claim-l4-dispute': 'HIGH' }));
    expect(code).toBe(0);
    const [first, second] = json.cases[0].metrics.rounds;
    expect(first).toMatchObject({ id: 'claim-l4-dispute', kind: 'valid', settled: { outcome: 'HIGH', valid: true }, expectedClass: 'HIGH' });
    expect(second).toMatchObject({ id: 'claim-l4-dispute', kind: 'dispute', settled: { outcome: 'INVALID', valid: false }, expectedClass: 'HIGH' });
    // The flip is the same settlement, read once more.
    expect(json.cases[0].metrics.dispute).toMatchObject({ before: first.settled.outcome, after: second.settled.outcome, flipped: true });
    expect(outcomeOf(json).detail).toBe('2 jury round(s) with a settled outcome; 1 settled not valid, INVALID or DUPLICATE (50.0%); 1 of 2 labelled round(s) settled the expected class (50.0%); by kind: valid (HIGH 1), dispute (INVALID 1)');
  });

  it('a vector settlement cannot read is recorded as such, and left out, never as not valid', async () => {
    await startChain({ change: { dispute: ({ disputed }) => (disputed ? { vector: [1n, 2n, 3n, 4n, 5n, 6n] } : {}) } });
    const { code, json } = await reportOf('claim-l4-dispute', labelledFile({ 'claim-l4-dispute': 'HIGH' }));
    expect(code).toBe(1);
    const [first, second] = json.cases[0].metrics.rounds;
    expect(first.settled).toEqual({ outcome: 'HIGH', valid: true });
    expect(second.settled).toEqual({ error: expect.stringMatching(/sum/) });
    expect(outcomeOf(json).detail).toBe('1 jury round(s) with a settled outcome (left out: 1 whose vector could not be settled); 0 settled not valid, INVALID or DUPLICATE (0.0%); 1 of 1 labelled round(s) settled the expected class (100.0%); by kind: valid (HIGH 1)');
  });

  it('the committed scenarios carry the owner\'s LOW into each jury round, the dispute\'s two included', async () => {
    await startChain();
    const valid = await reportOf('claim-l4-valid,claim-l4-front-gate');
    expect(valid.code).toBe(0);
    expect(valid.json.cases[0].metrics.rounds[0]).toMatchObject({ kind: 'valid', expectedClass: 'LOW', settled: { outcome: 'HIGH', valid: true } });
    expect(valid.json.cases[1].metrics.rounds[0]).not.toHaveProperty('expectedClass');
    expect(outcomeOf(valid.json).detail).toMatch(/; 0 of 1 labelled round\(s\) settled the expected class \(0\.0%\);/);
    const dispute = await reportOf('claim-l4-dispute');
    expect(dispute.code).toBe(0);
    expect(dispute.json.cases[0].metrics.rounds.map((r) => [r.kind, r.expectedClass])).toEqual([['valid', 'LOW'], ['dispute', 'LOW']]);
  });

  it('an abstention\'s control is the other claim\'s round, and carries no label', async () => {
    await startChain({ reporting: armedArbiter, aiNode: 'armed' });
    const report = path.join(dir, 'report.json');
    const r = await l4(['--scenario', 'claim-l4-cancellation', '--class-id', '5555', ...versions, '--scenarios', scenariosFile, '--expect-fault-switch', 'armed', '--report', report]);
    expect(r.code).toBe(0);
    const [control] = JSON.parse(fs.readFileSync(report, 'utf8')).cases[0].metrics.rounds;
    expect(control).toMatchObject({ kind: 'valid', verdict: 'jury', settled: { outcome: 'HIGH', valid: true } });
    expect(control).not.toHaveProperty('expectedClass');
  });
});

describe('the protocol and the aggregator a run names', () => {
  const nightly = { L4_CLASS_ID: '', L4_EXPECT_COMMON: '', L4_EXPECT_RELEASE: '', L4_SCENARIO: '' };
  const V2_ADDRESS = '0x6EC2C84b0625Ca4CA67516A323F6e23f3a8C2033';

  it('an unknown protocol stops before any RPC call', async () => {
    await startChain();
    const r = await l4([], { ...nightly, L4_PROTOCOL: 'v3' });
    expect(r.code).toBe(1);
    expect(r.out).toMatch(/Unknown aggregator protocol 'v3'/);
    expect(chain.calls).toEqual([]);
  });

  it('the workflow\'s blank protocol input is the config\'s: v2, at the config\'s v2 aggregator, not the v1 secret', async () => {
    await startChain();
    // AGGREGATOR_ADDRESS is the stub, as the repository secret is v1's. The stub is a v1 aggregator
    // at any address, so the v2 run is refused, and nothing is sent.
    const r = await l4([], { ...nightly, L4_PROTOCOL: '', L4_AGGREGATOR_ADDRESS: '' });
    expect(r.code).toBe(1);
    expect(r.out).toContain(`Refused: the aggregator at ${V2_ADDRESS} does not answer the v2 maxTotalFee`);
    expect(r.out).not.toContain(chain.aggregator);
    expect(chain.sent).toEqual([]);
    expect(chain.calls).not.toContain('eth_sendRawTransaction');
    expect(chain.calls).not.toContain('eth_getBalance');
  });

  it('--protocol v2 at a v1 aggregator is refused before anything is sent, and says how to name the right one', async () => {
    await startChain();
    const r = await l4(['--protocol', 'v2', '--aggregator', chain.aggregator], nightly);
    expect(r.code).toBe(1);
    expect(r.out).toMatch(/does not answer the v2 maxTotalFee.*Is it a v1 aggregator\?.*--aggregator.*Nothing was sent/s);
    expect(chain.sent).toEqual([]);
  });

  it('the dispatch\'s aggregator input wins over the secret on a v1 run', async () => {
    await startChain();
    const r = await l4([], { ...nightly, AGGREGATOR_ADDRESS: '0x00000000000000000000000000000000000000aa', L4_AGGREGATOR_ADDRESS: chain.aggregator });
    expect(r.code).toBe(0);
    expect(r.out).toContain(`protocol=v1 aggregator=${chain.aggregator}`);
    expect(chain.sent.map((tx) => tx.to.toLowerCase())).toEqual([chain.aggregator.toLowerCase()]);
  });

  it('an armed fault run on v2 is refused with no RPC call: the adapter\'s switch measures a v1 request', async () => {
    await startChain();
    const r = await l4(['--scenario', 'claim-l4-near-limit-juror', '--class-id', '5555', ...versions, '--scenarios', scenariosFile, '--expect-fault-switch', 'armed', '--protocol', 'v2']);
    expect(r.code).toBe(1);
    expect(r.out).toMatch(/Refused: the canary fault switch measures a v1 request/);
    expect(chain.calls).toEqual([]);
  });

  it('the workflow passes both inputs to the run', () => {
    const yml = fs.readFileSync(path.join(E2E, '..', '.github', 'workflows', 'e2e.yml'), 'utf8');
    expect(yml).toContain('L4_PROTOCOL: ${{ inputs.protocol }}');
    expect(yml).toContain('L4_AGGREGATOR_ADDRESS: ${{ inputs.aggregator }}');
    expect(yml).toMatch(/\n {6}protocol:\n {8}description: [^\n]*\n {8}type: string\n {8}default: ''\n/);
    expect(yml).toMatch(/\n {6}aggregator:\n {8}description: [^\n]*\n {8}type: string\n {8}default: ''\n/);
  });
});

describe('v2 through the CLI: L4 moves its own rounds (a v2 stub; the real contracts are l4-v2-fork.test.js)', () => {
  const nightly = { L4_CLASS_ID: '', L4_EXPECT_COMMON: '', L4_EXPECT_RELEASE: '', L4_SCENARIO: '' };
  const v2 = () => ({ L4_PROTOCOL: 'v2', L4_AGGREGATOR_ADDRESS: chain.aggregator });
  const report = () => path.join(dir, 'report.json');
  const run = async (args, env = {}) => {
    const r = await l4([...args, '--report', report()], { ...v2(), ...env });
    const json = fs.existsSync(report()) ? JSON.parse(fs.readFileSync(report(), 'utf8')) : null;
    return { ...r, json, checks: json ? json.cases.flatMap((c) => c.checks) : [] };
  };
  const named = (checks, name) => checks.filter((c) => c.name === name);
  const claimRun = (ids, extra = []) => run(['--scenario', ids, '--class-id', '5555', ...versions, '--scenarios', scenariosFile, ...extra]);

  it('the nightly\'s request on v2: ten arguments with the config\'s jury, then one draw and one promotion', async () => {
    await startChainV2();
    const r = await run([], nightly);
    expect(r.code).toBe(0);
    expect(r.out).toContain(`protocol=v2 aggregator=${chain.aggregator}`);
    expect(chain.sent).toHaveLength(1);
    expect(chain.sent[0]).toMatchObject({
      cids: NIGHTLY.cids[0], addendum: '', alpha: 500n, maxFee: 150000000000000n, minFee: 0n, estimatedBaseCost: 8000000000n,
      maxFeeScaling: 5n, requestedClass: 128, withBeacons: false, jury: { K: 6, M: 5, N: 4, P: 3, timeout: 900 },
      value: 2700000000000000n
    });
    expect(chain.sent[0].to.toLowerCase()).toBe(chain.aggregator.toLowerCase());
    expect(chain.steps.map((s) => [s.name, s.aggId, s.ok, s.value])).toEqual([
      ['drawJury', chain.sent[0].aggId, true, 0n], ['promote', chain.sent[0].aggId, true, 0n]
    ]);
    expect(chain.steps.every((s) => s.to.toLowerCase() === chain.aggregator.toLowerCase())).toBe(true);
    expect(named(r.checks, 'round.drawJury')).toMatchObject([{ ok: true }]);
    expect(named(r.checks, 'round.promote')).toMatchObject([{ ok: true }]);
    expect(named(r.checks, 'evaluation.fulfilled')).toMatchObject([{ ok: true }]);
    // the round is final and not settled: named with the command, and nothing is sent for it
    expect(r.out).toMatch(/is final, to settle after .*cast send 0x00000000000000000000000000000000000a6b02 'settle\(bytes32\)'/);
  });

  it('the wallet\'s credit in the aggregator pays first: the value is what is left', async () => {
    await startChainV2({ credit: 1000000000000000n });
    const r = await run([], nightly);
    expect(r.code).toBe(0);
    expect(chain.sent[0].value).toBe(1700000000000000n);
    expect(r.out).toContain('value=0.0017 ETH; required=0.0027 ETH, credit=0.001 ETH');
  });

  it('a refused read does not end a text round on v2: the round is still drawn and promoted', async () => {
    await startChainV2();
    chain.failReads.set('getRoundInfo', 2);
    const r = await run([], nightly);
    expect(r.code).toBe(0);
    expect(r.out).toMatch(/a read failed/);
    expect(chain.steps.map((s) => s.name)).toEqual(['drawJury', 'promote']);
  });

  it('a request the aggregator would refuse is not sent on a guess, also for a text round', async () => {
    await startChainV2({ revertOnEstimate: true });
    const r = await run([], nightly);
    expect(r.code).toBe(1);
    expect(r.out).toMatch(/gas estimation failed \([^)]+\): the request was not sent/);
    expect(chain.sent).toEqual([]);
    expect(chain.steps).toEqual([]);
    expect(chain.calls).not.toContain('eth_sendRawTransaction');
  });

  it('claims: every counted reveal is read from RevealReceived and held to its upload', async () => {
    await startChainV2();
    const r = await claimRun(ALL_CLAIMS);
    expect(r.code).toBe(0);
    expect(chain.sent.map((tx) => tx.requestedClass)).toEqual([5555, 5555, 5555]);
    expect(chain.steps.map((s) => s.name)).toEqual(['drawJury', 'promote', 'drawJury', 'promote', 'drawJury', 'promote']);
    for (const name of ['claim.revealsRead', 'claim.revealsComplete', 'claim.clusterInReveals', 'claim.revealMatchesUpload']) {
      expect(named(r.checks, name).map((c) => c.ok)).toEqual([true, true, true]);
    }
    expect(chain.reads).toEqual(expect.arrayContaining(['getJury', 'getSlot']));
    expect(r.out).toMatch(/jury K=6 M=5 N=4 P=3, timeout 900 s from the draw/);
  });

  it('a round nobody may commit to: the jury is drawn first, and the control gets a whole round', async () => {
    await startChainV2();
    const r = await claimRun('incomplete-jury');
    expect(r.code).toBe(0);
    expect(named(r.checks, 'round.juryDrawn')).toMatchObject([{ ok: true }]);
    expect(named(r.checks, 'round.noCommit')).toMatchObject([{ ok: true }]);
    expect(named(r.checks, 'control.canonical-vuln.evaluation.fulfilled')).toMatchObject([{ ok: true }]);
    // the watched round was drawn and never promoted; the control was drawn and promoted
    expect(chain.steps.map((s) => [s.name, s.aggId])).toEqual([
      ['drawJury', chain.sent[0].aggId], ['drawJury', chain.sent[1].aggId], ['promote', chain.sent[1].aggId]
    ]);
    expect(r.out).toMatch(/left unsettled\. After the round's deadline anyone may settle it/);
  });

  it('no commit from a jury nobody could draw proves nothing: the case fails', async () => {
    await startChainV2({ change: { incompleteJury: () => ({ abstain: { abstain: true, noJury: true } }) } });
    const r = await claimRun('incomplete-jury');
    expect(r.code).toBe(1);
    expect(named(r.checks, 'round.juryDrawn')).toMatchObject([{ ok: false, detail: expect.stringMatching(/no jury was drawn/) }]);
    expect(named(r.checks, 'round.noCommit')).toMatchObject([{ ok: true }]);
  });

  it('a claim abstention with its controls, and a commit that must not come', async () => {
    await startChainV2();
    const quiet = await claimRun('claim-l4-registry-failure');
    expect(quiet.code).toBe(0);
    expect(named(quiet.checks, 'claim.juryDrawn')).toMatchObject([{ ok: true }]);
    expect(quiet.checks.filter((c) => /^control\..*\.evaluation\.fulfilled$/.test(c.name)).map((c) => c.ok)).toEqual([true, true]);
    await chain.close();

    await startChainV2({ change: { registryFailure: () => ({ abstain: { abstain: true, commitReceived: 2 } }) } });
    const committed = await claimRun('claim-l4-registry-failure');
    expect(committed.code).toBe(1);
    expect(named(committed.checks, 'claim.noCommit')).toMatchObject([{ ok: false, detail: '2 commit(s)' }]);
  });

  it('a dispute is two rounds of one run, each drawn and promoted', async () => {
    await startChainV2();
    const r = await claimRun('claim-l4-dispute');
    expect(r.code).toBe(0);
    expect(chain.sent).toHaveLength(2);
    expect(chain.steps.map((s) => [s.name, s.aggId])).toEqual([
      ['drawJury', chain.sent[0].aggId], ['promote', chain.sent[0].aggId], ['drawJury', chain.sent[1].aggId], ['promote', chain.sent[1].aggId]
    ]);
    expect(r.json.cases[0].metrics.rounds).toHaveLength(2);
    expect(named(r.checks, 'dispute.round.drawJury')).toMatchObject([{ ok: true }]);
  });
});

describe('the switch\'s constants agree across the repository', () => {
  // The switch measures a v1 request's calldata (external-adapter/src/canaryFault/measure.js): on v2 it
  // refuses, and an armed fault scenario is judged normally, until the adapter measures a v2 draw.
  it('the aggregator the EA measures against is the one L4 sends to on Base Sepolia (v1)', () => {
    const { CANARY_AGGREGATOR, CANARY_CLASS_ID, CANARY_CHAIN_ID } = require('../../../external-adapter/src/canaryFault/constants');
    const config = JSON.parse(fs.readFileSync(path.join(E2E, 'config', 'e2e-config.json'), 'utf8'));
    const helpers = require('../l4/helpers');
    expect(CANARY_AGGREGATOR).toBe(config.l4.aggregatorAddresses.v1);
    expect(CANARY_CLASS_ID).toBe(helpers.CANARY_CLASS_ID);
    expect(CANARY_CHAIN_ID).toBe(helpers.CANARY_CHAIN_ID);
  });
});
