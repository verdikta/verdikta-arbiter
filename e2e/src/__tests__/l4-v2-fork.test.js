'use strict';

// L4 on v2, against the real contracts: a local anvil fork of Base Sepolia, with the v2 aggregator and
// keeper as deployed, and the drawn jury's arbiters played by test/helpers/v2-fork.js. Nothing is sent
// to Base Sepolia: every transaction is mined on the fork.
//
// Opt-in: L4_V2_FORK=1 and anvil (Foundry) on PATH. The fork reads Base Sepolia's state over
// L4_V2_FORK_RPC (default a public endpoint), so the run needs the network and takes a few minutes.
//
//   L4_V2_FORK=1 npx jest src/__tests__/l4-v2-fork.test.js

const { spawn, spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { ethers } = require('ethers');
const { startLocalIpfs } = require('../l2/claim/local-ipfs');
const { startFork, fundedWallet, startArbiters } = require('../../test/helpers/v2-fork');
const { verdictRound } = require('../l4/run-l4');
const { V2_ABI, PHASE, createClient } = require('../l4/aggregator');

const E2E = path.join(__dirname, '..', '..');
const INDEX = path.join(E2E, 'src', 'index.js');
const CONFIG = JSON.parse(fs.readFileSync(path.join(E2E, 'config', 'e2e-config.json'), 'utf8'));
const V2 = CONFIG.l4.aggregatorAddresses.v2;
const V1 = CONFIG.l4.aggregatorAddresses.v1;
const FORK_RPC = process.env.L4_V2_FORK_RPC || 'https://base-sepolia-rpc.publicnode.com';
// anvil is looked for only when the run was asked for: a plain `npm test` starts no process here.
const asked = process.env.L4_V2_FORK === '1';
const hasAnvil = asked && spawnSync('anvil', ['--version'], { encoding: 'utf8' }).status === 0;
const describeFork = hasAnvil ? describe : describe.skip;

if (asked && !hasAnvil) {
  it('L4_V2_FORK=1 needs anvil (Foundry) on PATH', () => {
    throw new Error('anvil was not found: install Foundry, or unset L4_V2_FORK');
  });
}

jest.setTimeout(15 * 60 * 1000);

describeFork('L4 v2 on a fork of Base Sepolia: L4 drives its own round', () => {
  let fork;
  let ipfs;
  let arbiters;
  let dir;
  const plans = [];

  beforeAll(async () => {
    dir = fs.mkdtempSync(path.join(os.tmpdir(), 'e2e-v2-fork-'));
    fork = await startFork({ forkUrl: FORK_RPC });
    ipfs = await startLocalIpfs({ pinKey: 'fork-test' });
    const log = process.env.L4_V2_FORK_DEBUG ? (line) => process.stdout.write(`[fork] ${line}\n`) : undefined;
    arbiters = await startArbiters({ provider: fork.provider, aggregator: V2, ipfs, plans, log });
  });

  // Each case starts from the fork as it was: every drawn juror gets a health call that nobody here can
  // answer (the arbiters' hash chains are theirs), so after 60 s of fork time it is frozen and the next
  // draw would find fewer arbiters, or none (the claim case moves the clock 170 s).
  let snapshot;
  beforeEach(async () => {
    await arbiters.pause();
    if (snapshot) await fork.provider.send('evm_revert', [snapshot]);
    snapshot = await fork.provider.send('evm_snapshot', []);
    await arbiters.resume();
  });

  afterAll(async () => {
    if (arbiters) await arbiters.stop();
    if (ipfs) await ipfs.close();
    if (fork) await fork.stop();
    if (dir) fs.rmSync(dir, { recursive: true, force: true });
  });

  /** node src/index.js l4 …, against the fork, as the workflow's step runs it. */
  const l4 = (args, env = {}) => new Promise((resolve) => {
    const child = spawn(process.execPath, [INDEX, 'l4', ...args], {
      cwd: dir,
      env: { PATH: process.env.PATH, RPC_URL: fork.url, IPFS_GATEWAY: ipfs.url, ...env },
    });
    let out = '';
    child.stdout.on('data', (c) => { out += c; });
    child.stderr.on('data', (c) => { out += c; });
    child.on('close', (code) => resolve({ code, out }));
  });

  const checksOf = (report) => Object.fromEntries(report.cases.flatMap((c) => c.checks).map((c) => [c.name, c]));

  it('a text round, every seat committing: L4 draws, the M+-th commit closes, L4 promotes, the result is read', async () => {
    plans.push({ scores: [600000n, 400000n] });
    const wallet = await fundedWallet(fork.provider);
    const report = path.join(dir, 'text.json');
    const r = await l4(['--protocol', 'v2', '--aggregator', V2, '--class-id', '128', '--scenario', 'canonical-vuln', '--report', report], { E2E_WALLET_PRIVATE_KEY: wallet.privateKey });
    const json = JSON.parse(fs.readFileSync(report, 'utf8'));
    const checks = checksOf(json);
    expect(r.out).toMatch(/protocol=v2 aggregator=0x6EC2C84b0625Ca4CA67516A323F6e23f3a8C2033/i);
    expect(checks['round.drawJury']).toMatchObject({ ok: true });
    expect(checks['round.promote']).toMatchObject({ ok: true });
    expect(checks['round.closeCommits']).toBeUndefined();
    expect(checks['evaluation.fulfilled']).toMatchObject({ ok: true });
    expect(checks['justification.fetchableJson']).toMatchObject({ ok: true });
    expect(arbiters.errors).toEqual([]);
    expect(r.code).toBe(0);
  });

  it('a claim round with a silent seat: L4 closes the commit phase after T+, and every counted reveal is read and matched', async () => {
    plans.push({ scores: [0n, 0n, 0n, 100000n, 700000n, 200000n], silent: 1, skipToWindowEnd: true });
    const wallet = await fundedWallet(fork.provider);
    const aggregator = new ethers.Contract(V2, V2_ABI, wallet);
    const l4Config = { ...CONFIG.l4, protocol: 'v2', classId: 128, aggregatorAddress: V2, pollIntervalMs: 1000 };
    const cfg = { ipfs: { gateways: [ipfs.url] }, timeouts: { ipfsFetchMs: 5000, ipfsFetchAttempts: 1, ipfsFetchRetryMs: 0 }, tolerances: CONFIG.tolerances };
    const ctx = { cfg, provider: fork.provider, aggregator, l4: l4Config, expect: {}, opts: {}, faultSwitch: { ea: 'off', aiNode: 'off' } };
    const request = { cids: ['QmForkListing00000000000000000000000000000000', 'QmForkClaim0000000000000000000000000000000000'], addendum: '' };
    const { checks, vector } = await verdictRound(ctx, { id: 'fork-claim', minOutcomes: 6 }, request, { kind: 'valid' });
    const byName = Object.fromEntries(checks.map((c) => [c.name, c]));
    expect(byName['round.drawJury']).toMatchObject({ ok: true });
    expect(byName['round.closeCommits']).toMatchObject({ ok: true });
    expect(byName['round.promote']).toMatchObject({ ok: true });
    expect(byName['evaluation.fulfilled']).toMatchObject({ ok: true });
    for (const name of ['claim.revealsRead', 'claim.revealsComplete', 'claim.clusterInReveals', 'claim.revealMatchesUpload']) {
      expect(byName[name]).toMatchObject({ ok: true });
    }
    expect(vector).toEqual([0, 0, 0, 100000, 700000, 200000]);
    expect(arbiters.errors).toEqual([]);
  });

  it('a round nobody commits to was still drawn, and reads as no verdict; a class with no arbiter is never drawn', async () => {
    plans.push({ scores: [600000n, 400000n], commit: false });
    const wallet = await fundedWallet(fork.provider);
    const aggregator = new ethers.Contract(V2, V2_ABI, wallet);
    const l4Config = { ...CONFIG.l4, protocol: 'v2', classId: 128, aggregatorAddress: V2, pollIntervalMs: 1000 };
    const client = createClient({ protocol: 'v2', contract: aggregator, provider: fork.provider, wallet, l4: l4Config });
    const send = async (classId) => {
      const c = createClient({ protocol: 'v2', contract: aggregator, provider: fork.provider, wallet, l4: { ...l4Config, classId } });
      const { value } = await c.value();
      const tx = await aggregator.requestAIEvaluationWithApproval(...c.args({ cids: ['QmForkSilent000000000000000000000000000000000'] }), { value });
      const receipt = await tx.wait(1);
      return aggregator.interface.parseLog(receipt.logs.find((l) => l.address.toLowerCase() === V2.toLowerCase() && l.topics[0] === aggregator.interface.getEvent('RequestAIEvaluation').topicHash)).args.aggRequestId;
    };
    const silent = await send(128);
    let watched;
    for (let i = 0; i < 30; i += 1) {
      watched = await client.watch(silent);
      if (watched.drawn) break;
      await new Promise((r) => setTimeout(r, 1000));
    }
    expect(watched).toMatchObject({ drawn: true, commitReceived: 0, status: 'timeout' });
    expect(watched.state.phase).toBe(PHASE.COMMIT);

    const empty = await send(5555);   // no v2 arbiter is registered on 5555 at the fork's block
    let seen;
    for (let i = 0; i < 30; i += 1) {
      seen = await client.watch(empty);
      if (seen.status !== 'timeout') break;
      await new Promise((r) => setTimeout(r, 1000));
    }
    expect(seen).toMatchObject({ drawn: false, status: 'failed' });
    const polled = await client.poll(empty);
    expect(polled).toMatchObject({ status: 'failed', detail: 'failed (no jury was drawn)' });
  });

  it('refuses an aggregator that does not speak the protocol named, before anything is sent', async () => {
    const wallet = await fundedWallet(fork.provider);
    const r = await l4(['--protocol', 'v2', '--aggregator', V1, '--class-id', '128', '--scenario', 'canonical-vuln'], { E2E_WALLET_PRIVATE_KEY: wallet.privateKey });
    expect(r.code).toBe(1);
    expect(r.out).toMatch(/does not answer the v2 maxTotalFee/);
    expect(await fork.provider.getTransactionCount(wallet.address)).toBe(0);
  });
});
