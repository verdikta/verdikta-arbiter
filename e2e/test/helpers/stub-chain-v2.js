'use strict';

/**
 * A stand-in for a Base RPC node with one **v2** aggregator on it (verdikta-dispatcher beacon), for
 * L4's tests: stub-chain.js's counterpart. It keeps each round's phase as the contract would, moved
 * only by the transactions it is sent (drawJury, promote), and records every JSON-RPC call, the
 * requests and the steps, so a test can read what L4 really sent.
 *
 * It is a model written from the contract's source, so it shows that L4 drives a round and reads it,
 * not that the ABI matches the deployed contract: that is l4-v2-fork.test.js (opt-in, the real
 * contracts on a fork) and the selectors pinned in aggregator.test.js.
 *
 * Time: each read of the latest block is two blocks and two seconds later (so the draw's block B+2
 * and the promotion's C+2 come with the next read, however short a test's watch). The jury's arbiters answer
 * at once: every seat commits at the draw (the M+-th commit closes the phase), and the promoted ones
 * reveal at the promotion. The stub's jury counts as many reveals as the answer holds (getJury's N).
 *
 * Kept outside __tests__ so jest does not run it as a suite.
 */

const http = require('http');
const { ethers } = require('ethers');

const AGGREGATOR = '0x00000000000000000000000000000000000a6b02';
const ZERO_BLOOM = `0x${'00'.repeat(256)}`;
const HASH = (n) => ethers.zeroPadValue(ethers.toBeHex(n), 32);
const OPERATOR = new ethers.Interface([
  'function fulfillOracleRequestV(bytes32 requestId, uint256 payment, address callbackAddress, bytes4 callbackFunctionId, uint256 expiration, bytes data)'
]);
const CODER = ethers.AbiCoder.defaultAbiCoder();
const SALT = 'a6c0a6c0a6c0a6c0a6c0a6c0a6c0a6c0';
const PH = Object.freeze({ DRAW: 1, COMMIT: 3, CLOSING: 4, REVEAL: 5, FINAL: 6, FAILED: 8 });
const operatorOf = (slot) => ethers.getAddress(ethers.zeroPadValue(ethers.toBeHex(0xa6c0 + slot), 20));

/**
 * @param {object} o
 * @param {string[]} o.abi - the v2 aggregator's human-readable ABI, the runner's own
 * @param {number} [o.chainId=84532]
 * @param {(request: object) => object} o.answer - as stub-chain.js's: { scores, justificationCid, reveals? },
 *   or { abstain: true, commitReceived?: number } for a jury that is drawn and does not answer, with
 *   noJury: true for a draw that finds no arbiter (the round fails undrawn)
 * @param {bigint} [o.credit=0n] - the wallet's ethOwed
 * @param {boolean} [o.revertOnEstimate] - the request's estimateGas fails
 * @returns {Promise<object>}
 */
async function startStubChainV2({ abi, chainId = 84532, answer, credit = 0n, revertOnEstimate = false }) {
  const iface = new ethers.Interface(abi);
  const calls = [];
  const sent = [];
  const steps = [];
  const reads = [];
  const receipts = new Map();
  const rounds = new Map();
  const revealLogs = [];
  const revealTxs = new Map();
  /** How many more times a read answers an error, by function name, for a test to set. */
  const failReads = new Map();
  let block = 100;
  const now = () => 1000 + (block - 100);

  const receipt = (tx, logs, status = '0x1') => ({
    transactionHash: tx.hash,
    transactionIndex: '0x0',
    blockHash: HASH(block),
    blockNumber: ethers.toQuantity(block),
    from: tx.from,
    to: tx.to,
    cumulativeGasUsed: '0x5208',
    gasUsed: '0x5208',
    effectiveGasPrice: '0x1',
    contractAddress: null,
    logs: logs.map((log, i) => ({
      address: AGGREGATOR, topics: log.topics, data: log.data, blockNumber: ethers.toQuantity(block), blockHash: HASH(block),
      transactionHash: tx.hash, transactionIndex: '0x0', logIndex: ethers.toQuantity(i), removed: false
    })),
    logsBloom: ZERO_BLOOM,
    status,
    type: '0x2'
  });

  /** The step a round's state allows now, as the contract checks it. */
  const allowed = (round, name) => {
    if (!round) return false;
    if (name === 'drawJury') return round.phase === PH.DRAW && block >= round.requestBlock + 2;
    if (name === 'promote') return round.phase === PH.CLOSING && block >= round.closeBlock + 2 && now() <= round.deadline;
    return false;   // closeCommits: every seat commits at the draw here, so T+ never matters
  };

  const draw = (round) => {
    const plan = answer(round.request);
    round.plan = plan;
    if (plan.noJury) {
      round.phase = PH.FAILED;
      return;
    }
    round.deadline = now() + round.jury.timeout;
    round.windowEnd = now() + 155;
    if (plan.abstain) {
      round.phase = PH.COMMIT;
      round.commits = plan.commitReceived || 0;
      return;
    }
    round.commits = round.jury.K;
    round.phase = PH.CLOSING;
    round.closeBlock = block;
  };

  const promote = (round, aggId) => {
    const plan = round.plan;
    const reveals = plan.reveals || plan.justificationCid.split(',').map((cid) => ({ cid, scores: plan.scores }));
    round.counted = reveals.length;
    reveals.forEach(({ cid, scores }, slot) => {
      const hash = ethers.keccak256(ethers.concat([aggId, ethers.toBeHex(slot, 32)]));
      const data = CODER.encode(['bytes32', 'uint256[]', 'string'], [HASH(9000 + slot), scores, `${cid}:${SALT}`]);
      revealTxs.set(hash, { hash, to: operatorOf(slot), input: OPERATOR.encodeFunctionData('fulfillOracleRequestV', [HASH(9000 + slot), 0, AGGREGATOR, '0x055c742d', 0, data]) });
      const log = iface.encodeEventLog('RevealReceived', [aggId, slot, false, 0]);
      revealLogs.push({
        address: AGGREGATOR, topics: log.topics, data: log.data, blockNumber: ethers.toQuantity(block), blockHash: HASH(block),
        transactionHash: hash, transactionIndex: '0x0', logIndex: ethers.toQuantity(slot), removed: false
      });
    });
    round.phase = PH.FINAL;
  };

  const send = (raw) => {
    const tx = ethers.Transaction.from(raw);
    const parsed = iface.parseTransaction({ data: tx.data });
    if (parsed.name === 'requestAIEvaluationWithApproval') {
      const a = parsed.args;
      const request = {
        cids: [...a[0]], addendum: a[1], alpha: a[2], maxFee: a[3], minFee: a[4], estimatedBaseCost: a[5], maxFeeScaling: a[6],
        requestedClass: Number(a[7]), withBeacons: a[8], jury: { K: Number(a[9].K), M: Number(a[9].M), N: Number(a[9].N), P: Number(a[9].P), timeout: Number(a[9].timeout) }
      };
      const aggId = HASH(rounds.size + 1);
      rounds.set(aggId, { request, jury: request.jury, phase: PH.DRAW, requestBlock: block, closeBlock: 0, deadline: 0, windowEnd: 0, commits: 0, counted: 0 });
      sent.push({ ...request, hash: tx.hash, value: tx.value, to: tx.to, aggId });
      receipts.set(tx.hash, receipt(tx, [iface.encodeEventLog('RequestAIEvaluation', [aggId, request.cids])]));
      return tx.hash;
    }
    const aggId = parsed.args[0];
    const round = rounds.get(aggId);
    const ok = allowed(round, parsed.name);
    steps.push({ name: parsed.name, aggId, hash: tx.hash, to: tx.to, value: tx.value, ok });
    if (ok && parsed.name === 'drawJury') draw(round);
    if (ok && parsed.name === 'promote') promote(round, aggId);
    receipts.set(tx.hash, receipt(tx, [], ok ? '0x1' : '0x0'));
    return tx.hash;
  };

  const read = ({ data }) => {
    const parsed = iface.parseTransaction({ data });
    reads.push(parsed.name);
    const left = failReads.get(parsed.name) || 0;
    if (left > 0) {
      failReads.set(parsed.name, left - 1);
      throw new Error(`the stub refuses ${parsed.name}`);
    }
    const round = rounds.get(parsed.args[0]);
    const done = Boolean(round) && round.phase === PH.FINAL;
    const output = {
      // juror x (K + 3P) + eff x 3, with juror = eff = maxFee (no floor, no beacons here)
      maxTotalFee: () => [parsed.args[0] * (BigInt(parsed.args[3]) + 3n * BigInt(parsed.args[4]) + 3n)],
      ethOwed: () => [credit],
      getRoundInfo: () => (round
        ? [round.phase, round.requestBlock, ethers.ZeroHash, round.closeBlock, 0, 0, 0, 0, round.deadline, round.windowEnd, round.commits, 1000]
        : [0, 0, ethers.ZeroHash, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
      getEvaluation: () => (done ? [round.plan.scores, round.plan.justificationCid, true] : [[], '', false]),
      getJury: () => (round ? [round.jury.K, round.jury.M, round.counted || round.jury.N, round.jury.P, round.jury.timeout] : [0, 0, 0, 0, 0]),
      getSlot: () => [[operatorOf(Number(parsed.args[1])), 0, HASH(1), ethers.ZeroAddress, 0, 0, 0, ethers.ZeroHash]],
      isFailed: () => [Boolean(round) && round.phase === PH.FAILED]
    }[parsed.name];
    if (!output) throw new Error(`the v2 stub has no answer to ${parsed.name}`);
    return iface.encodeFunctionResult(parsed.name, output());
  };

  const reverted = (message) => {
    const error = new Error(message);
    error.rpcCode = 3;
    return error;
  };

  const latestBlock = () => ({
    number: ethers.toQuantity(block),
    hash: HASH(block),
    parentHash: HASH(block - 1),
    timestamp: ethers.toQuantity(now()),
    nonce: '0x0000000000000000',
    difficulty: '0x0',
    gasLimit: '0x1c9c380',
    gasUsed: '0x0',
    miner: ethers.ZeroAddress,
    extraData: '0x',
    baseFeePerGas: '0x1',
    transactions: []
  });

  const methods = {
    eth_chainId: () => ethers.toQuantity(chainId),
    net_version: () => String(chainId),
    eth_blockNumber: () => ethers.toQuantity(block),
    eth_getBalance: () => ethers.toQuantity(ethers.parseEther('1')),
    eth_getTransactionCount: () => ethers.toQuantity(sent.length + steps.length),
    eth_gasPrice: () => '0x1',
    eth_maxPriorityFeePerGas: () => '0x1',
    eth_getBlockByNumber: () => {
      block += 2;
      return latestBlock();
    },
    eth_estimateGas: ([tx]) => {
      const parsed = iface.parseTransaction({ data: tx.data });
      if (parsed.name === 'requestAIEvaluationWithApproval') {
        if (revertOnEstimate) throw reverted('execution reverted');
        return ethers.toQuantity(700000);
      }
      if (!allowed(rounds.get(parsed.args[0]), parsed.name)) throw reverted('execution reverted');
      return ethers.toQuantity(1300000);
    },
    eth_call: ([tx]) => read(tx),
    eth_sendRawTransaction: ([raw]) => send(raw),
    eth_getTransactionReceipt: ([hash]) => receipts.get(hash) || null,
    eth_getTransactionByHash: ([hash]) => revealTxs.get(hash) || null,
    eth_getLogs: ([filter]) => revealLogs.filter((log) => (filter.topics || []).every((topic, i) => topic === null || topic === undefined || log.topics[i] === topic))
  };

  const handle = (rpc) => {
    calls.push(rpc.method);
    const method = methods[rpc.method];
    if (!method) return { jsonrpc: '2.0', id: rpc.id, error: { code: -32601, message: `the stub has no ${rpc.method}` } };
    try {
      return { jsonrpc: '2.0', id: rpc.id, result: method(rpc.params || []) };
    } catch (error) {
      return { jsonrpc: '2.0', id: rpc.id, error: { code: error.rpcCode || -32000, message: error.message } };
    }
  };

  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      const reply = Array.isArray(body) ? body.map(handle) : handle(body);
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(reply));
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));

  return {
    url: `http://127.0.0.1:${server.address().port}`,
    aggregator: AGGREGATOR,
    calls,
    sent,
    steps,
    reads,
    failReads,
    close: () => new Promise((resolve) => {
      if (server.closeAllConnections) server.closeAllConnections();
      server.close(() => resolve());
    })
  };
}

module.exports = { startStubChainV2, AGGREGATOR };
