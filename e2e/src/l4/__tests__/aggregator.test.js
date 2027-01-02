'use strict';

// The v1 / v2 aggregator client (aggregator.js), with no chain: fakes that answer what a test sets.
// The v2 round against the real contracts is l4-v2-fork.test.js (opt-in, needs anvil).

const { ethers } = require('ethers');
const {
  V1_ABI, V2_ABI, PHASE, ROUND_TAIL_SECONDS, MAX_STEP_SENDS,
  resolveProtocol, resolveAggregatorAddress, checkJury, dueStep, failedReason, revertReason, abiFor, assertSpeaks, createClient,
} = require('../aggregator');
const { readRevealsV2 } = require('../reveals');

const V1 = '0xe8a385E473EA710c5a88Cc72681a16a26fe380e4';
const V2 = '0x6EC2C84b0625Ca4CA67516A323F6e23f3a8C2033';
const JURY = Object.freeze({ K: 6, M: 5, N: 4, P: 3, timeout: 900 });
const L4 = Object.freeze({
  protocol: 'v2',
  aggregatorAddress: V2,
  classId: 5555,
  fees: { alpha: 500, maxOracleFee: '150000000000000', minFee: '0', estimatedBaseCost: '8000000000', maxFeeScaling: 5 },
  jury: JURY,
  withBeacons: false,
  timeoutMs: 900000,
});
const AGG = `0x${'00'.repeat(31)}4c`;

describe('the protocol a run speaks', () => {
  it('--protocol, then L4_PROTOCOL, then the config; a blank is no answer', () => {
    expect(resolveProtocol({ cli: 'v1', env: 'v2', config: 'v2' })).toBe('v1');
    expect(resolveProtocol({ cli: undefined, env: 'v1', config: 'v2' })).toBe('v1');
    expect(resolveProtocol({ cli: '', env: '', config: 'v2' })).toBe('v2');
    expect(resolveProtocol({ env: ' V2 ', config: 'v1' })).toBe('v2');
  });

  it('a config from before v2 names none: v1', () => {
    expect(resolveProtocol({})).toBe('v1');
  });

  it('refuses any other word', () => {
    expect(() => resolveProtocol({ cli: 'v3' })).toThrow(/Unknown aggregator protocol 'v3'/);
    expect(() => resolveProtocol({ env: 'beacon', config: 'v2' })).toThrow(/name v1 or v2/);
  });
});

describe('the aggregator a run sends to', () => {
  const l4 = { aggregatorAddresses: { v1: V1, v2: V2 } };
  const other = '0x00000000000000000000000000000000000000Aa';
  const secret = '0x00000000000000000000000000000000000000bb';

  it('v1: the flag, the dispatch input, the repository secret, then the config', () => {
    expect(resolveAggregatorAddress({ cli: other, input: V2, secret, l4, protocol: 'v1' })).toBe(other);
    expect(resolveAggregatorAddress({ input: other, secret, l4, protocol: 'v1' })).toBe(other);
    expect(resolveAggregatorAddress({ input: '', secret, l4, protocol: 'v1' })).toBe(secret);
    expect(resolveAggregatorAddress({ input: '', secret: undefined, l4, protocol: 'v1' })).toBe(V1);
    expect(resolveAggregatorAddress({ l4: { aggregatorAddress: V1 }, protocol: 'v1' })).toBe(V1);
  });

  it('v2 never reads the secret, which names v1\'s aggregator', () => {
    expect(resolveAggregatorAddress({ input: '', secret, l4, protocol: 'v2' })).toBe(V2);
    expect(resolveAggregatorAddress({ input: other, secret, l4, protocol: 'v2' })).toBe(other);
    expect(resolveAggregatorAddress({ cli: ` ${other} `, input: V1, secret, l4, protocol: 'v2' })).toBe(other);
    expect(resolveAggregatorAddress({ secret, l4: { aggregatorAddress: V1 }, protocol: 'v2' })).toBeUndefined();
  });
});

describe('a v2 request\'s jury, as AggregatorLib.checkJury holds it', () => {
  it.each([
    [{ K: 6, M: 5, N: 4, P: 3, timeout: 900 }],
    [{ K: 8, M: 5, N: 4, P: 3, timeout: 900 }],
    [{ K: 21, M: 16, N: 13, P: 10, timeout: 900 }],
    [{ K: 50, M: 38, N: 27, P: 17, timeout: 900 }],
    [{ K: 1, M: 1, N: 1, P: 1, timeout: 3600 }],
  ])('accepts %j', (jury) => {
    expect(checkJury(jury)).toEqual(jury);
  });

  it.each([
    ['M above K', { K: 4, M: 5, N: 4, P: 3, timeout: 900 }, /K >= M >= N >= P/],
    ['half or fewer promoted', { K: 6, M: 3, N: 3, P: 2, timeout: 900 }, /2M > K/],
    ['one clustered of several counted', { K: 3, M: 2, N: 2, P: 1, timeout: 900 }, /P >= 2 unless N = 1/],
    ['more than 40 counted', { K: 50, M: 45, N: 41, P: 20, timeout: 900 }, /N <= 40/],
    ['a timeout under 900 s', { K: 6, M: 5, N: 4, P: 3, timeout: 899 }, /900 <= timeout <= 86400/],
    ['a timeout over a day', { K: 6, M: 5, N: 4, P: 3, timeout: 86401 }, /900 <= timeout <= 86400/],
    ['a zero', { K: 6, M: 5, N: 4, P: 0, timeout: 900 }, /jury\.P must be a positive integer/],
    ['a fraction', { K: 6, M: 5, N: 4.5, P: 3, timeout: 900 }, /jury\.N must be a positive integer/],
    ['a missing timeout', { K: 6, M: 5, N: 4, P: 3 }, /jury\.timeout must be a positive integer/],
    ['no jury at all', undefined, /config\.l4\.jury is required/],
  ])('refuses %s', (_name, jury, message) => {
    expect(() => checkJury(jury)).toThrow(message);
  });
});

describe('the interface: what was found in the deployed v2 bytecode (0x6EC2…2033, 2026-12-19)', () => {
  const v2 = new ethers.Interface(V2_ABI);
  it.each([
    ['requestAIEvaluationWithApproval', '0x5b747bc4'],
    ['maxTotalFee', '0xdde9fad3'],
    ['ethOwed', '0x680686b7'],
    ['drawJury', '0x92c9707e'],
    ['closeCommits', '0x1fa1596e'],
    ['promote', '0xacadb296'],
    ['getEvaluation', '0xfce1ae6e'],
    ['getRoundInfo', '0xbe1a4703'],
    ['getJury', '0x46b3c3c3'],
    ['getSlot', '0x68752a81'],
    ['isFailed', '0xcac57a0b'],
  ])('%s is %s', (name, selector) => {
    expect(v2.getFunction(name).selector).toBe(selector);
  });

  it('L4 has no way to send settle: it is not in the ABI', () => {
    expect(v2.getFunction('settle')).toBeNull();
  });

  it('v1\'s request keeps its seven arguments', () => {
    expect(new ethers.Interface(V1_ABI).getFunction('requestAIEvaluationWithApproval').inputs).toHaveLength(7);
    expect(abiFor('v1')).toBe(V1_ABI);
    expect(abiFor('v2')).toBe(V2_ABI);
  });

  it('a revert reads as the contract\'s own error', () => {
    const data = v2.encodeErrorResult('BadJury', []);
    const parsed = v2.parseError(data);
    expect(revertReason({ revert: { name: parsed.name }, shortMessage: 'execution reverted (unknown custom error)' })).toBe('BadJury');
    expect(revertReason({ revert: { name: 'Error' }, shortMessage: 'execution reverted: "no"' })).toBe('execution reverted: "no"');
    expect(revertReason(new Error('socket hang up'))).toBe('socket hang up');
  });
});

describe('the step a round\'s state makes due', () => {
  const base = { requestBlock: 100, closeBlock: 0, deadline: 0, windowEnd: 0, commits: 0, block: 100, now: 1000 };
  const drawn = { ...base, deadline: 1900, windowEnd: 1155 };

  it.each([
    ['the request\'s own block', { ...base, phase: PHASE.DRAW, block: 100 }, null],
    ['block B+1', { ...base, phase: PHASE.DRAW, block: 101 }, null],
    ['block B+2', { ...base, phase: PHASE.DRAW, block: 102 }, 'drawJury'],
    ['the beacon stage', { ...base, phase: PHASE.BEACON, block: 103 }, 'drawJury'],
    ['commits coming, before T+', { ...drawn, phase: PHASE.COMMIT, commits: 5, now: 1155 }, null],
    ['after T+ with fewer than M commits', { ...drawn, phase: PHASE.COMMIT, commits: 4, now: 1156 }, null],
    ['after T+ with M commits', { ...drawn, phase: PHASE.COMMIT, commits: 5, now: 1156 }, 'closeCommits'],
    ['M commits, past the deadline', { ...drawn, phase: PHASE.COMMIT, commits: 5, now: 1901 }, null],
    ['closed in block C, read in C+1', { ...drawn, phase: PHASE.CLOSING, closeBlock: 110, block: 111 }, null],
    ['closed in block C, read in C+2', { ...drawn, phase: PHASE.CLOSING, closeBlock: 110, block: 112 }, 'promote'],
    ['closing, past the deadline', { ...drawn, phase: PHASE.CLOSING, closeBlock: 110, block: 112, now: 1901 }, null],
    ['revealing', { ...drawn, phase: PHASE.REVEAL }, null],
    ['final', { ...drawn, phase: PHASE.FINAL }, null],
  ])('%s: %j → %s', (_name, state, step) => {
    expect(dueStep(state, JURY)).toBe(step);
  });

  it.each([
    ['a draw that found no arbiter', { ...base, phase: PHASE.FAILED }, 'failed (no jury was drawn)'],
    ['cancelled undrawn', { ...base, phase: PHASE.CANCELLED }, 'failed (no jury was drawn)'],
    ['settled as failed', { ...drawn, phase: PHASE.FAILED }, 'failed'],
    ['no commits at the deadline', { ...drawn, phase: PHASE.COMMIT, now: 1901 }, 'failed (commit at the deadline)'],
    ['never promoted', { ...drawn, phase: PHASE.CLOSING, now: 1901 }, 'failed (closing at the deadline)'],
    ['too few reveals', { ...drawn, phase: PHASE.REVEAL, now: 1901 }, 'failed (reveal at the deadline)'],
    ['still committing', { ...drawn, phase: PHASE.COMMIT, now: 1900 }, null],
    ['waiting for the draw', { ...base, phase: PHASE.DRAW }, null],
    ['final', { ...drawn, phase: PHASE.FINAL, now: 5000 }, null],
  ])('%s is %s', (_name, state, reason) => {
    expect(failedReason(state)).toBe(reason);
  });
});

/**
 * A v2 aggregator that answers what `chain` holds, and records what it was sent. A step's
 * transaction ends as ethers ends it: `wait` resolves with a receipt, or throws CALL_EXCEPTION for a
 * mined revert (chain.mined = 'revert'), or throws TIMEOUT when it was never seen (chain.mined = 'lost').
 */
function fakeV2(chain) {
  const sent = [];
  const step = (name) => {
    const fn = async (aggId, overrides) => {
      if (chain.broadcastFails) throw Object.assign(new Error('nonce too low'), { shortMessage: chain.broadcastFails });
      sent.push({ name, aggId, overrides });
      const hash = `0x${String(sent.length).padStart(64, '0')}`;
      return {
        hash,
        wait: async (confirms, timeout) => {
          chain.waited = [confirms, timeout];
          if (chain.onMined) chain.onMined(name);
          if (chain.mined === 'revert') throw Object.assign(new Error('transaction execution reverted'), { code: 'CALL_EXCEPTION', shortMessage: 'transaction execution reverted' });
          if (chain.mined === 'lost') throw Object.assign(new Error('wait for transaction timeout'), { code: 'TIMEOUT', shortMessage: 'wait for transaction timeout' });
          return { status: 1, gasUsed: 1234n };
        },
      };
    };
    fn.estimateGas = async () => {
      if (chain.estimateReverts) throw Object.assign(new Error('execution reverted'), { revert: { name: chain.estimateReverts } });
      return 100000n;
    };
    return fn;
  };
  const contract = {
    getRoundInfo: async (_aggId, overrides) => {
      chain.readAt = overrides;
      if (chain.readFails) throw new Error(chain.readFails);
      return { ...chain.info };
    },
    getEvaluation: async () => chain.evaluation || [[], '', false],
    maxTotalFee: async (...args) => { chain.feeArgs = args; return chain.required; },
    ethOwed: async () => chain.credit,
    drawJury: step('drawJury'),
    closeCommits: step('closeCommits'),
    promote: step('promote'),
  };
  const provider = { getBlock: async () => ({ number: chain.block, timestamp: chain.now }) };
  const client = createClient({ protocol: 'v2', contract, provider, wallet: { address: '0x00000000000000000000000000000000000000E2' }, l4: L4, log: (line) => chain.log.push(line) });
  return { client, sent };
}

const info = (over) => ({ phase: PHASE.DRAW, requestBlock: 100n, sealedHash: ethers.ZeroHash, closeBlock: 0n, received: 0n, baseFees: 0n, bonuses: 0n, rewards: 0n, deadline: 0n, windowEnd: 0n, commits: 0n, requestTime: 990n, ...over });

describe('the v2 client: L4 drives its own round', () => {
  it('pays what the request needs less the wallet\'s credit, and never a negative value', async () => {
    const chain = { required: 2700000000000000n, credit: 700000000000000n, log: [] };
    const { client } = fakeV2(chain);
    expect(await client.value()).toEqual({ value: 2000000000000000n, required: 2700000000000000n, credit: 700000000000000n });
    expect(chain.feeArgs).toEqual(['150000000000000', '0', false, 6, 3]);
    chain.credit = 9000000000000000n;
    expect((await client.value()).value).toBe(0n);
  });

  it('sends the ten arguments, the jury as a tuple, and encodes against the deployed request', () => {
    const { client } = fakeV2({ log: [] });
    const args = client.args({ cids: ['QmA', 'QmB'], addendum: 'x' });
    expect(args).toEqual([['QmA', 'QmB'], 'x', 500, '150000000000000', '0', '8000000000', 5, 5555, false, [6, 5, 4, 3, 900]]);
    const iface = new ethers.Interface(V2_ABI);
    const decoded = iface.decodeFunctionData('requestAIEvaluationWithApproval', iface.encodeFunctionData('requestAIEvaluationWithApproval', args));
    expect(decoded.requestedClass).toBe(5555n);
    expect(decoded.jury.toObject()).toEqual({ K: 6n, M: 5n, N: 4n, P: 3n, timeout: 900n });
    expect(client.args({ cid: 'QmOnly' })[0]).toEqual(['QmOnly']);
  });

  it('waits for block B+2, then draws once, with headroom on the estimate', async () => {
    const chain = { info: info(), block: 101, now: 1000, log: [] };
    const { client, sent } = fakeV2(chain);
    expect(await client.poll(AGG)).toMatchObject({ status: 'pending' });
    expect(sent).toEqual([]);
    chain.block = 102;
    chain.onMined = () => { chain.info = info({ phase: PHASE.COMMIT, deadline: 1903n, windowEnd: 1158n }); };
    const polled = await client.poll(AGG);
    expect(polled).toMatchObject({ status: 'pending', state: { phase: PHASE.COMMIT } });
    expect(sent.map((tx) => tx.name)).toEqual(['drawJury']);
    expect(sent[0].overrides).toEqual({ gasLimit: 130000n });
    expect(client.stepsOf(AGG)).toMatchObject([{ name: 'drawJury', ok: true }]);
    expect(client.drawn(AGG)).toBe(true);
    await client.poll(AGG);
    expect(sent).toHaveLength(1);
  });

  it('reads the round and the clock as of one block', async () => {
    const chain = { info: info(), block: 101, now: 1000, log: [] };
    const { client } = fakeV2(chain);
    await client.poll(AGG);
    expect(chain.readAt).toEqual({ blockTag: 101 });
  });

  it('a step the node refuses to estimate is not sent, and is said once', async () => {
    const chain = { info: info(), block: 102, now: 1000, estimateReverts: 'TooEarly', log: [] };
    const { client, sent } = fakeV2(chain);
    await client.poll(AGG);
    await client.poll(AGG);
    expect(sent).toEqual([]);
    expect(chain.log).toEqual(['drawJury not sent yet: TooEarly']);
    expect(client.stepsOf(AGG)).toEqual([]);
  });

  it('a transaction the node refuses does not end the poll: the step is sent at the next one', async () => {
    const chain = { info: info(), block: 102, now: 1000, broadcastFails: 'nonce too low', log: [] };
    const { client, sent } = fakeV2(chain);
    await expect(client.poll(AGG)).resolves.toMatchObject({ status: 'pending' });
    expect(sent).toEqual([]);
    expect(chain.log).toEqual(['drawJury not sent yet: nonce too low']);
    chain.broadcastFails = null;
    chain.onMined = () => { chain.info = info({ phase: PHASE.COMMIT, deadline: 1903n, windowEnd: 1158n }); };
    await client.poll(AGG);
    expect(sent.map((tx) => tx.name)).toEqual(['drawJury']);
    expect(client.stepsOf(AGG)).toMatchObject([{ name: 'drawJury', ok: true }]);
  });

  it('a confirmed step is not sent again while a node behind still shows the old phase', async () => {
    const chain = { info: info(), block: 102, now: 1000, log: [] };
    const { client, sent } = fakeV2(chain);
    for (let i = 0; i < 5; i += 1) await client.poll(AGG);   // the round still reads as DRAW: a stale node
    expect(sent.map((tx) => tx.name)).toEqual(['drawJury']);
    expect(chain.waited).toEqual([1, 120000]);
    expect(chain.log.filter((line) => /waiting for the node to show it/.test(line))).toHaveLength(1);
    expect(client.stepsOf(AGG)).toMatchObject([{ name: 'drawJury', ok: true }]);
  });

  it('a step that reverts on-chain because someone else sent it first is no failure', async () => {
    const chain = { info: info(), block: 102, now: 1000, mined: 'revert', log: [] };
    chain.onMined = () => { chain.info = info({ phase: PHASE.COMMIT, deadline: 1903n, windowEnd: 1158n }); };
    const { client, sent } = fakeV2(chain);
    await client.poll(AGG);
    await client.poll(AGG);
    expect(sent).toHaveLength(1);
    expect(client.stepsOf(AGG)).toMatchObject([{ name: 'drawJury', ok: true, detail: expect.stringMatching(/reverted on-chain.*the round moved on without it/) }]);
  });

  it('losing that race is no failure even when the node read next is a block behind', async () => {
    const chain = { info: info({ phase: PHASE.CLOSING, deadline: 1900n, windowEnd: 1155n, commits: 6n, closeBlock: 300n }), block: 302, now: 1200, mined: 'revert', log: [] };
    const { client } = fakeV2(chain);
    await client.poll(AGG);                                  // promote reverts; the re-read still shows CLOSING
    expect(client.stepsOf(AGG)).toMatchObject([{ name: 'promote', ok: false }]);
    chain.info = info({ phase: PHASE.REVEAL, deadline: 1900n, windowEnd: 1155n, commits: 6n, closeBlock: 300n });
    chain.estimateReverts = 'WrongPhase';
    await client.poll(AGG);                                  // the node caught up: someone else promoted
    expect(client.stepsOf(AGG)).toMatchObject([{ name: 'promote', ok: true }]);
  });

  it(`a step that keeps reverting while still due is a failed step, and is sent ${MAX_STEP_SENDS} times at most`, async () => {
    const chain = { info: info(), block: 102, now: 1000, mined: 'revert', log: [] };
    const { client, sent } = fakeV2(chain);
    for (let i = 0; i < 25; i += 1) await client.poll(AGG);
    expect(sent).toHaveLength(MAX_STEP_SENDS);
    expect(client.stepsOf(AGG)).toHaveLength(MAX_STEP_SENDS);
    expect(client.stepsOf(AGG).every((step) => step.name === 'drawJury' && step.ok === false)).toBe(true);
    expect(chain.log.filter((line) => /not sent again/.test(line))).toEqual([`drawJury was sent ${MAX_STEP_SENDS} times without being confirmed: not sent again`]);
  });

  it('a step that was never seen mined is unconfirmed, not "reverted", and the poll goes on', async () => {
    const chain = { info: info(), block: 102, now: 1000, mined: 'lost', log: [] };
    const { client } = fakeV2(chain);
    await expect(client.poll(AGG)).resolves.toMatchObject({ status: 'pending' });
    const [step] = client.stepsOf(AGG);
    expect(step).toMatchObject({ name: 'drawJury', ok: false });
    expect(step.detail).toMatch(/not confirmed \(wait for transaction timeout\)/);
    expect(step.detail).not.toMatch(/reverted/);
  });

  it('a read that fails is the poll\'s to throw: the caller decides, and the round stays on the list', async () => {
    const chain = { info: info(), block: 102, now: 1000, readFails: 'header not found', log: [] };
    const { client, sent } = fakeV2(chain);
    await expect(client.poll(AGG)).rejects.toThrow('header not found');
    expect(sent).toEqual([]);
    expect(await client.unsettled()).toEqual([{ aggId: AGG, phase: null, deadline: null }]);
    expect(chain.log.join('\n')).toMatch(/could not be read \(header not found\): check it with cast call/);
  });

  it('closes the commit phase after T+ with M commits, then promotes from C+2', async () => {
    const chain = { info: info({ phase: PHASE.COMMIT, deadline: 1900n, windowEnd: 1155n, commits: 5n }), block: 300, now: 1156, log: [] };
    const { client, sent } = fakeV2(chain);
    chain.onMined = (name) => {
      if (name === 'closeCommits') chain.info = info({ phase: PHASE.CLOSING, deadline: 1900n, windowEnd: 1155n, commits: 5n, closeBlock: 301n });
      if (name === 'promote') chain.info = info({ phase: PHASE.REVEAL, deadline: 1900n, windowEnd: 1155n, commits: 5n, closeBlock: 301n });
    };
    await client.poll(AGG);
    chain.block = 302;
    await client.poll(AGG);
    expect(sent.map((tx) => tx.name)).toEqual(['closeCommits']);
    chain.block = 303;
    await client.poll(AGG);
    expect(sent.map((tx) => tx.name)).toEqual(['closeCommits', 'promote']);
  });

  it('reads the result once the round is final, and a failure once it can no longer finish', async () => {
    const chain = { info: info({ phase: PHASE.FINAL, deadline: 1900n }), block: 400, now: 1200, evaluation: [[600000n, 400000n], 'QmA,QmB', true], log: [] };
    const { client } = fakeV2(chain);
    expect(await client.poll(AGG)).toMatchObject({ status: 'fulfilled', scores: [600000n, 400000n], justificationCID: 'QmA,QmB' });
    chain.info = info({ phase: PHASE.REVEAL, deadline: 1900n });
    chain.now = 1901;
    chain.evaluation = undefined;
    expect(await client.poll(AGG)).toMatchObject({ status: 'failed', detail: 'failed (reveal at the deadline)' });
  });

  it('a watch says whether a jury was drawn: no commit from a jury never drawn proves nothing', async () => {
    const chain = { info: info({ phase: PHASE.FAILED }), block: 400, now: 1200, log: [] };
    const { client } = fakeV2(chain);
    expect(await client.watch(AGG)).toMatchObject({ status: 'failed', commitReceived: 0, drawn: false });
    chain.info = info({ phase: PHASE.COMMIT, deadline: 1900n, windowEnd: 1155n, commits: 2n });
    expect(await client.watch(AGG)).toMatchObject({ status: 'timeout', commitReceived: 2, drawn: true });
  });

  it('polls every few seconds while a step is about to be due, and waits a whole round', () => {
    const { client } = fakeV2({ log: [] });
    expect(client.nextPollMs({ phase: PHASE.DRAW }, 20000)).toBe(3000);
    expect(client.nextPollMs({ phase: PHASE.BEACON }, 20000)).toBe(3000);
    expect(client.nextPollMs({ phase: PHASE.CLOSING }, 20000)).toBe(3000);
    expect(client.nextPollMs({ phase: PHASE.COMMIT }, 20000)).toBe(20000);
    expect(client.nextPollMs({ phase: PHASE.DRAW }, 1)).toBe(1);
    // after a read that failed nobody knows where the round is: look again soon
    expect(client.nextPollMs(null, 20000)).toBe(3000);
    expect(client.roundTimeoutMs()).toBe((900 + ROUND_TAIL_SECONDS + 90) * 1000);
  });

  it('a control round after a watch gets a whole round, however short the watch', () => {
    const { client } = fakeV2({ log: [] });
    expect(client.controlTimeoutMs(240000)).toBe(client.roundTimeoutMs());
    expect(client.controlTimeoutMs(2000000)).toBe(2000000);
  });

  it('names the rounds it left open, with the command for each, and sends nothing for them', async () => {
    const chain = { info: info({ phase: PHASE.FINAL, deadline: 1900n }), block: 400, now: 5000, evaluation: [[1n], 'QmA', true], log: [] };
    const { client, sent } = fakeV2(chain);
    await client.poll(AGG);
    expect(await client.unsettled()).toEqual([{ aggId: AGG, phase: PHASE.FINAL, deadline: 1900 }]);
    expect(chain.log.join('\n')).toMatch(/cast send 0x6EC2C84b0625Ca4CA67516A323F6e23f3a8C2033 'settle\(bytes32\)'/);
    expect(sent).toEqual([]);
    chain.info = info({ phase: PHASE.SETTLED, deadline: 1900n });
    expect(await client.unsettled()).toEqual([]);
  });

  it('a round L4 could not draw is named too: its prepay is still escrowed', async () => {
    const chain = { info: info(), block: 102, now: 1000, estimateReverts: 'TooEarly', log: [] };
    const { client } = fakeV2(chain);
    await client.poll(AGG);
    expect(await client.unsettled()).toEqual([{ aggId: AGG, phase: PHASE.DRAW, deadline: 0 }]);
    expect(chain.log.join('\n')).toMatch(/was not drawn: its prepay stays escrowed.*cast send 0x6EC2C84b0625Ca4CA67516A323F6e23f3a8C2033 'drawJury\(bytes32\)'/);
  });
});

describe('the v1 client asks what L4 always asked', () => {
  it('the same request and the same reads, and nothing to drive', async () => {
    const reads = [];
    const contract = {
      maxTotalFee: async (fee) => { reads.push(['maxTotalFee', fee]); return 1800000000000000n; },
      getEvaluation: async () => { reads.push(['getEvaluation']); return [[], '', false]; },
      isFailed: async () => { reads.push(['isFailed']); return false; },
    };
    const l4 = { ...L4, protocol: 'v1', classId: 128, aggregatorAddress: V1 };
    const client = createClient({ protocol: 'v1', contract, provider: {}, wallet: {}, l4 });
    expect(await client.value()).toEqual({ value: 1800000000000000n });
    expect(client.args({ cid: 'QmA' })).toEqual([['QmA'], '', 500, '150000000000000', '8000000000', 5, 128]);
    expect(await client.poll(AGG)).toEqual({ status: 'pending' });
    expect(reads).toEqual([['maxTotalFee', '150000000000000'], ['getEvaluation'], ['isFailed']]);
    expect(client.nextPollMs(null, 20000)).toBe(20000);
    expect(client.roundTimeoutMs()).toBe(900000);
    expect(client.controlTimeoutMs(240000)).toBe(240000);
    expect(client.stepsOf).toBeUndefined();
    expect(await client.unsettled()).toEqual([]);
  });
});

describe('an aggregator must speak the protocol named', () => {
  it('a revert of maxTotalFee is a refusal that names both ways out', async () => {
    const contract = { maxTotalFee: async () => { throw Object.assign(new Error('execution reverted'), { shortMessage: 'execution reverted' }); } };
    await expect(assertSpeaks(contract, 'v2', { ...L4, aggregatorAddress: V1 })).rejects.toThrow(
      /Refused: the aggregator at 0xe8a385E473EA710c5a88Cc72681a16a26fe380e4 does not answer the v2 maxTotalFee \(execution reverted\)\. Is it a v1 aggregator\?.*Nothing was sent/s
    );
    await expect(assertSpeaks(contract, 'v1', { ...L4, aggregatorAddress: V2 })).rejects.toThrow(/does not answer the v1 maxTotalFee.*Is it a v2 aggregator/s);
  });

  it('an answer is enough', async () => {
    const asked = [];
    const contract = { maxTotalFee: async (...args) => { asked.push(args); return 1n; } };
    await assertSpeaks(contract, 'v2', L4);
    await assertSpeaks(contract, 'v1', L4);
    expect(asked).toEqual([['150000000000000', '0', false, 6, 3], ['150000000000000']]);
  });
});

describe('v2 reveals, read from the chain', () => {
  const iface = new ethers.Interface(V2_ABI);
  const operator = new ethers.Interface(['function fulfillOracleRequestV(bytes32 requestId, uint256 payment, address callbackAddress, bytes4 callbackFunctionId, uint256 expiration, bytes data)']);
  const coder = ethers.AbiCoder.defaultAbiCoder();
  const OPERATOR = '0x7e4ec721A0E0d299d79C52809Eed274477496c98';
  const revealTx = (hash, scores, cid, to = OPERATOR) => ({
    hash,
    to,
    input: operator.encodeFunctionData('fulfillOracleRequestV', [ethers.ZeroHash, 0, V2, '0x055c742d', 0, coder.encode(['bytes32', 'uint256[]', 'string'], [ethers.ZeroHash, scores, `${cid}:${'ab'.repeat(16)}`])]),
  });
  const log = (slot, late, hash) => {
    const encoded = iface.encodeEventLog('RevealReceived', [AGG, slot, late, 0]);
    return { address: V2, topics: encoded.topics, data: encoded.data, transactionHash: hash };
  };
  const world = ({ phase = PHASE.FINAL, logs, txs }) => {
    const provider = {
      getLogs: async () => logs,
      getBlockNumber: async () => 500,
      send: async (_method, [hash]) => txs[hash] || null,
    };
    const aggregator = {
      interface: iface,
      getAddress: async () => V2,
      getRoundInfo: async () => ({ phase: BigInt(phase) }),
      getJury: async () => ({ N: 2n }),
      getSlot: async () => ({ oracle: OPERATOR }),
    };
    return { provider, aggregator };
  };

  it('every counted reveal, with its slot, operator, CID and vector; a late one is left out', async () => {
    const { provider, aggregator } = world({
      logs: [log(3, false, '0xa'), log(0, false, '0xb'), log(5, true, '0xc')],
      txs: { '0xa': revealTx('0xa', [1n, 2n], 'QmA'), '0xb': revealTx('0xb', [3n, 4n], 'QmB'), '0xc': revealTx('0xc', [5n, 6n], 'QmC') },
    });
    expect(await readRevealsV2(provider, aggregator, AGG, 1)).toEqual({
      reveals: [{ slot: 3, operator: OPERATOR, cid: 'QmA', scores: [1, 2] }, { slot: 0, operator: OPERATOR, cid: 'QmB', scores: [3, 4] }],
      responseCount: 2,
      error: null,
    });
  });

  it('a reveal transaction that is not a call to the slot\'s operator is an error, not a reveal', async () => {
    const { provider, aggregator } = world({
      logs: [log(3, false, '0xa')],
      txs: { '0xa': revealTx('0xa', [1n, 2n], 'QmA', '0x00000000000000000000000000000000000000Aa') },
    });
    const read = await readRevealsV2(provider, aggregator, AGG, 1);
    expect(read.reveals).toEqual([]);
    expect(read.error).toMatch(/is not a call to slot 3's operator/);
  }, 20000);

  it('a round that is not final has no count to hold the reveals to', async () => {
    const { provider, aggregator } = world({ phase: PHASE.REVEAL, logs: [log(3, false, '0xa')], txs: { '0xa': revealTx('0xa', [1n], 'QmA') } });
    expect(await readRevealsV2(provider, aggregator, AGG, 1)).toEqual({ reveals: [], responseCount: null, error: null });
  }, 20000);
});
