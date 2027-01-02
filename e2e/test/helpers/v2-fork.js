'use strict';

/**
 * A local fork of Base Sepolia (anvil) with the real v2 aggregator and keeper on it, and the arbiters
 * of whatever jury L4's draw picks played here: for l4-v2-fork.test.js. Nothing leaves this machine
 * but anvil's reads of the forked state; every transaction is mined on the fork only.
 *
 * The arbiters answer as the Chainlink job does (chainlink-node/basicJobSpec): each OracleRequest the
 * draw (commit) or the promotion (reveal) emits is answered with fulfillOracleRequestV from one of the
 * operator's authorized senders, impersonated on the fork. A commit is keccak256(abi.encode(aggId,
 * operator, scores, salt)); its reveal is the scores and `<cid>:<32 hex salt>`, with the justification
 * JSON on the test's local IPFS. Kept outside __tests__ so jest does not run it as a suite.
 */

const { spawn } = require('child_process');
const crypto = require('crypto');
const net = require('net');
const { ethers } = require('ethers');

const CODER = ethers.AbiCoder.defaultAbiCoder();
const AGGREGATOR_EVENTS = new ethers.Interface([
  'event JuryDrawn(bytes32 indexed aggRequestId, address indexed drawer, uint256 reward)',
  'event CommitPhaseComplete(bytes32 indexed aggRequestId, uint256 promoted)',
]);
const OPERATOR = new ethers.Interface([
  'event OracleRequest(bytes32 indexed specId, address requester, bytes32 requestId, uint256 payment, address callbackAddr, bytes4 callbackFunctionId, uint256 cancelExpiration, uint256 dataVersion, bytes data)',
  'function getAuthorizedSenders() view returns (address[])',
  'function fulfillOracleRequestV(bytes32 requestId, uint256 payment, address callbackAddress, bytes4 callbackFunctionId, uint256 expiration, bytes data) returns (bool)',
]);

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

/**
 * anvil --fork-url, a block a second (the draw waits for B+2, promote for C+2, as on Base).
 * @returns {Promise<{ url: string, provider: ethers.JsonRpcProvider, stop: () => Promise<void>, log: () => string }>}
 */
async function startFork({ forkUrl, blockTime = 1 }) {
  const port = await freePort();
  let out = '';
  const child = spawn('anvil', ['--fork-url', forkUrl, '--port', String(port), '--block-time', String(blockTime), '--silent'], { stdio: ['ignore', 'pipe', 'pipe'] });
  child.stdout.on('data', (c) => { out += c; });
  child.stderr.on('data', (c) => { out += c; });
  // a test run that is killed must not leave anvil behind
  const killOnExit = () => { if (child.exitCode === null) child.kill('SIGKILL'); };
  process.on('exit', killOnExit);
  const url = `http://127.0.0.1:${port}`;
  // Wait for anvil with plain requests: a provider made earlier logs its retries.
  let chainId;
  for (let i = 0; ; i += 1) {
    try {
      const res = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'eth_chainId', params: [] }) });
      chainId = Number((await res.json()).result);
      break;
    } catch (err) {
      if (i > 120 || child.exitCode !== null) throw new Error(`anvil did not start: ${out || err.message}`);
      await sleep(500);
    }
  }
  const provider = new ethers.JsonRpcProvider(url, chainId, { staticNetwork: true, pollingInterval: 250 });
  return {
    url,
    provider,
    log: () => out,
    stop: async () => {
      provider.destroy();
      process.removeListener('exit', killOnExit);
      if (child.exitCode === null) {
        child.kill('SIGTERM');
        await new Promise((resolve) => child.once('exit', resolve));
      }
    },
  };
}

/** A fresh key with ETH on the fork. */
async function fundedWallet(provider, eth = '1') {
  const wallet = ethers.Wallet.createRandom().connect(provider);
  await provider.send('anvil_setBalance', [wallet.address, ethers.toQuantity(ethers.parseEther(eth))]);
  return wallet;
}

/**
 * Plays the drawn arbiters. `plans` are taken one per drawn round, in draw order:
 * { scores: bigint[], silent?: number (seats that never commit), skipToWindowEnd?: boolean (after the
 * commits, move the fork's clock past T+ so only closeCommits can close the phase), commit?: boolean
 * (false: nobody commits) }.
 */
async function startArbiters({ provider, aggregator, ipfs, plans, log = () => {} }) {
  // `plans` is the test's own array: a test pushes its plan before its request, and each draw takes one
  const queue = plans;
  const byRound = new Map();          // aggId -> { plan, salt, cid }
  const answered = [];                // { aggId, kind, requestId, operator, hash }
  const errors = [];
  let from = await provider.getBlockNumber();
  let running = true;
  let paused = false;
  let onPaused = null;

  const senderOf = new Map();
  const signerFor = async (operator) => {
    if (!senderOf.has(operator)) {
      const contract = new ethers.Contract(operator, OPERATOR, provider);
      const [sender] = await contract.getAuthorizedSenders();
      await provider.send('anvil_impersonateAccount', [sender]);
      await provider.send('anvil_setBalance', [sender, ethers.toQuantity(ethers.parseEther('1'))]);
      senderOf.set(operator, await provider.getSigner(sender));
    }
    return senderOf.get(operator);
  };

  const requestsIn = async (txHash) => {
    const receipt = await provider.getTransactionReceipt(txHash);
    const topic = OPERATOR.getEvent('OracleRequest').topicHash;
    return receipt.logs.filter((l) => l.topics[0] === topic).map((l) => ({ operator: ethers.getAddress(l.address), ...OPERATOR.parseLog(l).args.toObject() }));
  };

  const answer = async (aggId, kind, request, data) => {
    const signer = await signerFor(request.operator);
    const operator = new ethers.Contract(request.operator, OPERATOR, signer);
    const tx = await operator.fulfillOracleRequestV(request.requestId, request.payment, request.callbackAddr, request.callbackFunctionId, request.cancelExpiration, data, { gasLimit: 9_000_000 });
    const receipt = await tx.wait(1);
    answered.push({ aggId, kind, requestId: request.requestId, operator: request.operator, hash: tx.hash, ok: receipt.status === 1 });
    log(`${kind} ${receipt.status === 1 ? 'mined' : 'REVERTED'} in block ${receipt.blockNumber} for ${aggId.slice(-4)} (${request.requestId.slice(0, 10)})`);
  };

  const onDrawn = async (aggId, txHash) => {
    const plan = queue.shift() || { scores: [600000n, 400000n] };
    const salt = crypto.randomBytes(16).toString('hex');
    const scoresJson = plan.scores.map((s, i) => ({ outcome: `outcome-${i}`, score: Number(s) }));
    const cid = await ipfs.put(Buffer.from(JSON.stringify({
      scores: scoresJson,
      justification: `[fork] simulated arbiter for ${aggId}`,
      metadata: { version: { service: 'fork-simulator' } },
    })));
    byRound.set(aggId, { plan, salt, cid });
    if (plan.commit === false) return;
    const requests = await requestsIn(txHash);
    log(`drawn ${aggId.slice(-4)}: ${requests.length} request(s), plan ${JSON.stringify({ ...plan, scores: undefined })}`);
    const committing = requests.slice(0, requests.length - (plan.silent || 0));
    for (const request of committing) {
      const commitHash = ethers.keccak256(CODER.encode(['bytes32', 'address', 'uint256[]', 'uint256'], [aggId, request.operator, plan.scores, BigInt(`0x${salt}`)]));
      await answer(aggId, 'commit', request, CODER.encode(['bytes32', 'uint256[]', 'string'], [request.requestId, [BigInt(commitHash)], '']));
    }
    if (plan.skipToWindowEnd) {
      await provider.send('evm_increaseTime', [170]);
      await provider.send('evm_mine', []);
      log('clock moved 170 s past T+');
    }
  };

  const onPromoted = async (aggId, txHash) => {
    const round = byRound.get(aggId);
    if (!round) return;
    for (const request of await requestsIn(txHash)) {
      await answer(aggId, 'reveal', request, CODER.encode(['bytes32', 'uint256[]', 'string'], [request.requestId, round.plan.scores, `${round.cid}:${round.salt}`]));
    }
  };

  const loop = (async () => {
    while (running) {
      if (paused) {
        if (onPaused) { onPaused(); onPaused = null; }
        await sleep(100);
        continue;
      }
      try {
        const to = await provider.getBlockNumber();
        if (to >= from) {
          const logs = await provider.getLogs({ address: aggregator, fromBlock: from, toBlock: to });
          from = to + 1;
          for (const log of logs) {
            let parsed;
            try { parsed = AGGREGATOR_EVENTS.parseLog(log); } catch (_) { continue; }
            if (!parsed) continue;
            if (parsed.name === 'JuryDrawn') await onDrawn(parsed.args.aggRequestId, log.transactionHash);
            if (parsed.name === 'CommitPhaseComplete') await onPromoted(parsed.args.aggRequestId, log.transactionHash);
          }
        }
      } catch (err) {
        errors.push(err.shortMessage || err.message);
        log(`ERROR ${err.shortMessage || err.message}`);
      }
      await sleep(300);
    }
  })();

  return {
    answered,
    errors,
    roundOf: (aggId) => byRound.get(aggId),
    /**
     * Around an evm_revert: pause() returns once nothing is in flight (a transaction waited on while its
     * block is reverted would never be mined), resume() reads from the fork's block again.
     */
    pause: () => new Promise((resolve) => { onPaused = resolve; paused = true; }),
    resume: async () => {
      from = await provider.getBlockNumber();
      paused = false;
    },
    stop: async () => {
      running = false;
      await loop;
    },
  };
}

module.exports = { startFork, fundedWallet, startArbiters };
