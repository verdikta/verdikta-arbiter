'use strict';

/**
 * Every reveal the aggregator recorded for a request, read from the chain. getEvaluation names
 * only the clustered arbiters (P of N), the pair chosen for being closest, so hash agreement
 * and the spread of the valid mass cannot be read from it. NewOracleResponseRecorded gives each
 * reveal's transaction, and its calldata the vector and the `cid:salt` the arbiter revealed
 * (chainlink-node/basicJobSpec's encode_tx). The fourth arbiter asked to reveal, after the
 * round finished, leaves no event, so it is not here.
 */

const { ethers } = require('ethers');

const OPERATOR = new ethers.Interface([
  'function fulfillOracleRequestV(bytes32 requestId, uint256 payment, address callbackAddress, bytes4 callbackFunctionId, uint256 expiration, bytes data)'
]);
const CODER = ethers.AbiCoder.defaultAbiCoder();

const READ_ATTEMPTS = 4;
const READ_RETRY_MS = 2000;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/**
 * The aggregator's own count says how many there must be, and only once its status says the round
 * is complete and did not fail: until then the count can still rise, so a node behind the one
 * that answered getEvaluation could agree with its own stale logs. A log index behind the state,
 * or one that drops an event, would otherwise hide an arbiter. responseCount stays null unless
 * a complete round was read.
 *
 * @param {import('ethers').Provider} provider
 * @param {import('ethers').Contract} aggregator
 * @param {string} aggId
 * @param {number} fromBlock - the request's block
 * @returns {Promise<{ reveals: Array<{ slot: number, operator: string, cid: string, scores: number[] }>, responseCount: number|null, error: string|null }>}
 */
async function readReveals(provider, aggregator, aggId, fromBlock) {
  let responseCount = null;
  let read = { reveals: [], error: null };
  for (let attempt = 1; attempt <= READ_ATTEMPTS; attempt += 1) {
    responseCount = null;
    try {
      const status = await aggregator.getAggregationStatus(aggId);
      if (status.isComplete && !status.failed) responseCount = Number(status.responseCount);
    } catch (error) {
      read = { reveals: read.reveals, error: `the aggregator's status: ${error.shortMessage || error.message}` };
    }
    if (responseCount !== null) read = await readRevealLogs(provider, aggregator, aggId, fromBlock);
    if (responseCount !== null && read.error === null && read.reveals.length >= responseCount) break;
    if (attempt < READ_ATTEMPTS) await sleep(READ_RETRY_MS);
  }
  return { ...read, responseCount };
}

async function readRevealLogs(provider, aggregator, aggId, fromBlock) {
  try {
    const event = aggregator.interface.getEvent('NewOracleResponseRecorded');
    const logs = await provider.getLogs({
      address: await aggregator.getAddress(),
      topics: [event.topicHash, aggId],
      fromBlock,
      toBlock: await provider.getBlockNumber()
    });
    const reveals = [];
    for (const log of logs) {
      const parsed = aggregator.interface.parseLog(log);
      const tx = await provider.send('eth_getTransactionByHash', [log.transactionHash]);
      if (!tx) throw new Error(`the reveal transaction ${log.transactionHash} is not there`);
      const call = OPERATOR.decodeFunctionData('fulfillOracleRequestV', tx.input);
      const [requestId, scores, cidWithSalt] = CODER.decode(['bytes32', 'uint256[]', 'string'], call.data);
      if (requestId !== parsed.args.requestId) throw new Error(`the reveal transaction ${log.transactionHash} answers another request`);
      reveals.push({
        slot: Number(parsed.args.pollIndex),
        operator: parsed.args.operator,
        cid: String(cidWithSalt).split(':')[0],
        scores: [...scores].map(Number)
      });
    }
    return { reveals, error: null };
  } catch (error) {
    return { reveals: [], error: error.shortMessage || error.message };
  }
}

/**
 * v2 (verdikta-dispatcher beacon): RevealReceived(aggId, pollIndex, late, qcode) for each reveal the
 * aggregator accepted. A round is finalized at its N-th counted reveal, so a finished round has exactly
 * N counted ones; a promoted arbiter that reveals after that (late) is scored but is not in the result,
 * and is left out here as v1's fourth arbiter was. The event names no request id or operator: the
 * slot's operator is read with getSlot, and the reveal transaction must be a call to that operator.
 *
 * @returns {Promise<{ reveals: Array<{ slot: number, operator: string, cid: string, scores: number[] }>, responseCount: number|null, error: string|null }>}
 */
async function readRevealsV2(provider, aggregator, aggId, fromBlock) {
  let responseCount = null;
  let read = { reveals: [], error: null };
  for (let attempt = 1; attempt <= READ_ATTEMPTS; attempt += 1) {
    responseCount = null;
    try {
      const info = await aggregator.getRoundInfo(aggId);
      const phase = Number(info.phase);
      if (phase === 6 || phase === 7) responseCount = Number((await aggregator.getJury(aggId)).N);
    } catch (error) {
      read = { reveals: read.reveals, error: `the aggregator's round: ${error.shortMessage || error.message}` };
    }
    if (responseCount !== null) read = await readRevealLogsV2(provider, aggregator, aggId, fromBlock);
    if (responseCount !== null && read.error === null && read.reveals.length >= responseCount) break;
    if (attempt < READ_ATTEMPTS) await sleep(READ_RETRY_MS);
  }
  return { ...read, responseCount };
}

async function readRevealLogsV2(provider, aggregator, aggId, fromBlock) {
  try {
    const event = aggregator.interface.getEvent('RevealReceived');
    const logs = await provider.getLogs({
      address: await aggregator.getAddress(),
      topics: [event.topicHash, aggId],
      fromBlock,
      toBlock: await provider.getBlockNumber()
    });
    const reveals = [];
    for (const log of logs) {
      const parsed = aggregator.interface.parseLog(log);
      if (parsed.args.late) continue;
      const slot = Number(parsed.args.pollIndex);
      const { oracle } = await aggregator.getSlot(aggId, slot);
      const tx = await provider.send('eth_getTransactionByHash', [log.transactionHash]);
      if (!tx) throw new Error(`the reveal transaction ${log.transactionHash} is not there`);
      if (!tx.to || tx.to.toLowerCase() !== oracle.toLowerCase()) throw new Error(`the reveal transaction ${log.transactionHash} is not a call to slot ${slot}'s operator ${oracle}`);
      const call = OPERATOR.decodeFunctionData('fulfillOracleRequestV', tx.input);
      const [, scores, cidWithSalt] = CODER.decode(['bytes32', 'uint256[]', 'string'], call.data);
      reveals.push({ slot, operator: oracle, cid: String(cidWithSalt).split(':')[0], scores: [...scores].map(Number) });
    }
    return { reveals, error: null };
  } catch (error) {
    return { reveals: [], error: error.shortMessage || error.message };
  }
}

module.exports = { readReveals, readRevealsV2 };
