'use strict';

const { ethers } = require('ethers');
const { digest, verify } = require('../../../ai-node/src/lib/model-updates/catalog');

const DAY = 86400000;
const TEST = r => r.chainId === 84532 && r.classId === 5555;

// A registered operator may lack owner() or refuse the call. Count its jobs
// as eligible but unready, so the normal capacity checks still apply.
async function ownerAt(op, at) {
  try {
    const owner = await op.owner({ ...at, gasLimit: 100000 });
    return owner === ethers.constants.AddressZero ? null : owner.toLowerCase();
  } catch {
    return null;
  }
}

// A load-balanced RPC may briefly lack the block its peer just reported.
// Retry only that read, keeping every registration at the same height.
async function atBlock(at, read) {
  for (let attempt=0; ; attempt++) {
    try { return await read(at); }
    catch (err) {
      if (attempt>=2 || !/block not found/i.test(err.error?.message || err.message)) throw err;
      await new Promise(resolve=>setTimeout(resolve,500*(attempt+1)));
    }
  }
}

// Read the v1 pool at one block. Use the entire class, including eligible
// expensive jobs. A smaller fee ceiling can thin the pool and cause repeats.
async function snapshot(r, address, rpc) {
  const reader = new ethers.providers.StaticJsonRpcProvider(rpc);
  if (Number(await reader.send('eth_chainId', [])) !== r.chainId) throw new Error('Wrong RPC network');
  const head = await reader.getBlock('latest');
  const at = { blockTag: head.number };
  const agg = new ethers.Contract(address, [
    'function reputationKeeper() view returns (address)',
    'function commitOraclesToPoll() view returns (uint256)',
    'function oraclesToPoll() view returns (uint256)',
    'function requiredResponses() view returns (uint256)'
  ], reader);
  const keeper = new ethers.Contract(await atBlock(at, opts=>agg.reputationKeeper(opts)), [
    'function getRegisteredOraclesCount() view returns (uint256)',
    'function shortlistSize() view returns (uint256)',
    'function registeredOracles(uint256) view returns (address,bytes32)',
    'function getOracleClasses(uint256) view returns (uint64[])',
    'function getOracleInfo(address,bytes32) view returns (bool,int256,int256,uint256,bytes32,uint256,uint256,uint256,bool)'
  ], reader);
  const [k, m, n, shortlist, size] = (await Promise.all([
    agg.commitOraclesToPoll(at), agg.oraclesToPoll(at), agg.requiredResponses(at),
    keeper.shortlistSize(at), keeper.getRegisteredOraclesCount(at)
  ])).map(Number);
  const jobs = [];
  const owners = new Map();
  for (let i = 0; i < size; i++) {
    if (!(await keeper.getOracleClasses(i, at)).some(id => id.eq(r.classId))) continue;
    const [oracle, job] = await keeper.registeredOracles(i, at);
    const [active, , , , , fee, , lock, blocked] = await keeper.getOracleInfo(oracle, job, at);
    if (!active || (blocked && lock.gt(head.timestamp))) continue;
    if (!owners.has(oracle)) {
      const op = new ethers.Contract(oracle, ['function owner() view returns(address)'], reader);
      owners.set(oracle, await ownerAt(op, at));
    }
    jobs.push({ operator: oracle.toLowerCase(), job, owner: owners.get(oracle), fee: fee.toString() });
  }
  if (head.hash !== (await reader.getBlock(head.number)).hash) throw new Error('Roster reorg');
  return { k, m, n, shortlist, jobs, block: head.number, time: head.timestamp * 1000 };
}

function gate(r, pool, reports, delegates, now = Date.now()) {
  const { k, m, n, shortlist, jobs } = pool;
  const reasons = [];
  if (now < r.activateAt || (!TEST(r) && r.activateAt - r.announcedAt < 14 * DAY)) reasons.push('notice');
  if (now >= r.expiresAt || Math.abs(pool.time - now) > 300000) reasons.push('stale');
  if (!(k >= m && m >= n && n > 0 && jobs.length >= k && shortlist >= k)) reasons.push('thin pool');
  const hash = digest(r);
  const latest = new Map();
  // An untrusted extra report must never veto release. Count a job only
  // under the key its owner enrolled for that operator, once per revision.
  for (const envelope of reports) {
    try {
      const d = envelope.data;
      const signer = delegates[d.operator];
      if (!signer || !Array.isArray(d.jobs) || d.hash !== hash ||
          !Number.isSafeInteger(d.at) || d.at > now || d.at < r.announcedAt || now - d.at >= DAY) continue;
      verify(envelope, signer.publicKey, 'verdikta-ready-v1');
      for (const job of d.jobs) {
        const id = d.operator + ':' + job;
        const prev = latest.get(id);
        if (!prev || prev.at < d.at || (prev.at === d.at && !d.pass)) latest.set(id, d);
      }
    } catch { /* unknown signature */ }
  }
  const byOwner = new Map();
  const ready = jobs.filter(j => {
    const report = latest.get(j.operator + ':' + j.job);
    if (!j.owner || delegates[j.operator]?.owner !== j.owner || report?.pass !== true) return false;
    byOwner.set(j.owner, (byOwner.get(j.owner) || 0) + 1);
    return true;
  });
  const missing = jobs.length - ready.length;
  // With no repeated slots even the worst weighted draw can contain at
  // most "missing" unready jobs. Keep one further commit in reserve where
  // the deployment permits it. One missing job never fails the 95% target
  // alone. Recalculate the bound at the minimum fee ceiling offered to apps.
  const required = Math.max(k, Math.ceil(jobs.length * 0.95) - (jobs.length < 20 ? 1 : 0));
  if (ready.length < required) reasons.push('coverage');
  if (missing > Math.max(0, k - m - 1)) reasons.push('commit margin');
  const largest = Math.max(0, ...byOwner.values());
  if (!TEST(r) && (byOwner.size < 2 || ready.length - largest < m)) reasons.push('owner concentration');
  const fees = ready.map(j => BigInt(j.fee)).sort((a, b) => a < b ? -1 : a > b ? 1 : 0);
  return { publish: !reasons.length, reasons, block: pool.block, k, m, n,
    ready: ready.length, eligible: jobs.length, owners: byOwner.size, largest,
    minFeeCeilingWei: fees[k - 1]?.toString() };
}

module.exports = { atBlock, gate, snapshot, ownerAt, DAY, TEST };
