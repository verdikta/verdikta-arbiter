'use strict';

const {
  jobIdBytes32, measureRefusal, normalAggId, rpcClient, requestLogs,
  aggregator: abi, REQUEST_TOPIC
} = require('../canaryFault/measure');
const reads = new Map();

// Trust only a direct call to the configured v1 aggregator bound to this
// aggregation and the exact commit payload. A proxy contract's outer input,
// a rubric field or an RPC failure cannot authorize a more expensive call.
async function directClass(call, policy, aggId, cid) {
  if (!normalAggId(aggId) || Number(await call('eth_chainId',[])) !== policy.chainId) return null;
  const head = Number(await call('eth_blockNumber',[]));
  const address = policy.aggregator.toLowerCase();
  const logs = await requestLogs(call,address,aggId,head);
  const event = logs[0];
  if (logs.length !== 1 || event.removed || event.address.toLowerCase() !== address ||
      event.topics[0] !== REQUEST_TOPIC || event.topics[1] !== aggId) return null;
  const tx = await call('eth_getTransactionByHash',[event.transactionHash]);
  if (tx?.to?.toLowerCase() !== address || tx.hash !== event.transactionHash ||
      !tx.blockHash || tx.blockHash !== event.blockHash) return null;
  const request = abi.decodeFunctionData('requestAIEvaluationWithApproval',tx.input);
  const payload = '1:' + request.cids.join(',') + (request.addendumText ? ':'+request.addendumText : '');
  return payload === cid ? request.requestedClass.toNumber() : null;
}

async function measured(policy, aggId, cid, url) {
  if (!url || !normalAggId(aggId)) return null;
  // Multiple jobs on this host can receive the same request at once.
  const key = JSON.stringify([policy.chainId,policy.aggregator,aggId,cid]);
  if (!reads.has(key)) {
    const call = rpcClient(url,AbortSignal.timeout(8000));
    reads.set(key,directClass(call,policy,aggId,cid).catch(()=>null).finally(()=>reads.delete(key)));
  }
  return reads.get(key);
}

async function modelAssignment(scope, mode, cid, env = process.env) {
  if (!env.VERDIKTA_MODEL_POLICY) return {};
  const {loadPolicy,assignedClasses} = require('../../../ai-node/src/lib/model-updates/policy');
  const p = loadPolicy(env.VERDIKTA_MODEL_POLICY);
  const ctx = {operator:scope.operator, job:jobIdBytes32(scope.jobId), aggregation:scope.aggId};
  if (mode === '1' && p.jobs.includes(ctx.job)) {
    if (p.classId === 5555 && env.VERDIKTA_MODEL_TESTNET_RPC) {
      ctx.canary = (await measureRefusal({...scope,rpcUrl:env.VERDIKTA_MODEL_TESTNET_RPC})) === null;
    } else if (p.registrations?.[ctx.job]?.length > 1) {
      ctx.verifiedClass = await measured(p,scope.aggId,cid,env.VERDIKTA_MODEL_RPC);
    }
  }
  ctx.managed = assignedClasses(p,ctx).length > 0;
  return {arbiterAssignment:ctx};
}

module.exports = {modelAssignment,directClass};
