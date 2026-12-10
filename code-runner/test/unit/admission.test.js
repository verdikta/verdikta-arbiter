'use strict';

// Acceptance (A1b): admission adds an execution-slot count and a memory
// reserve (Chainlink, Postgres, AI Node, largest local model), on top of A1's
// maintenance lock, deadline and daemon checks.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { Capacity, parseMemAvailableMb, memoryReserve, MAX_SLOT_WAITERS } = require('../../src/admission');
const { Abstain } = require('../../src/result');
const { fakeDocker, healthyDaemon } = require('../helpers/fakeDocker');
const { testConfig } = require('../helpers/http');

const silent = { info() {}, warn() {}, error() {}, debug() {} };

function config(env = {}) {
  return testConfig({
    CODE_RUNNER_SLOTS: '2',
    CODE_RUNNER_RESERVE_CHAINLINK_MB: '1000',
    CODE_RUNNER_RESERVE_POSTGRES_MB: '500',
    CODE_RUNNER_RESERVE_AI_NODE_MB: '700',
    CODE_RUNNER_RESERVE_LOCAL_MODEL_MB: '0',
    ...env
  });
}

function admit(capacity, { memoryMb = 1024, runSeconds = 60, stopIn = 600000, docker = fakeDocker(healthyDaemon()) } = {}) {
  return capacity.admit({ config: capacity.config, docker, limits: { memoryMb, runSeconds }, stopAt: Date.now() + stopIn });
}

async function refused(promise, re) {
  let err;
  try { await promise; } catch (e) { err = e; }
  assert.ok(err instanceof Abstain, `expected a refusal, got ${err && err.stack}`);
  assert.equal(err.cause, 'admission_refused');
  assert.equal(err.step, 'admission');
  if (re) assert.match(err.detail, re);
  return err;
}

test('slots: a run past the execution-slot count is refused; a released slot is free again', async () => {
  const capacity = new Capacity({ config: config(), meminfo: async () => ({ availableMb: 1e6, error: null }), log: silent });
  const a = await admit(capacity);
  const b = await admit(capacity);
  await refused(admit(capacity), /all 2 execution slots are in use/);
  assert.deepEqual(capacity.status().slots, { total: 2, inUse: 2, waiting: 0 });
  a.release();
  a.release(); // idempotent: never frees a second slot
  assert.deepEqual(capacity.status().slots, { total: 2, inUse: 1, waiting: 0 });
  const c = await admit(capacity);
  b.release();
  c.release();
  assert.equal(capacity.status().slots.inUse, 0);
});

test('memory: a run is refused when it would cut into the reserve for Chainlink, Postgres, the AI Node and the largest local model', async () => {
  // Reserve 1000 + 500 + 700 + 0 = 2200 MiB; 8000 MiB available.
  const capacity = new Capacity({ config: config(), meminfo: async () => ({ availableMb: 8000, error: null }), log: silent });
  const first = await admit(capacity, { memoryMb: 4096 });
  // The first run's whole limit counts as taken, whatever it uses yet: 8000 - 4096 - 4096 < 2200.
  const err = await refused(admit(capacity, { memoryMb: 4096 }), /8000 MiB available/);
  assert.match(err.detail, /4096 MiB held by runs in flight/);
  assert.match(err.detail, /chainlink 1000, postgres 500, aiNode 700, localModel 0/);
  const small = await admit(capacity, { memoryMb: 1024 });
  first.release();
  small.release();
  assert.deepEqual(capacity.status().memory, {
    availableMb: 8000, committedMb: 0, reserveMb: 2200,
    reserve: { chainlink: 1000, postgres: 500, aiNode: 700, localModel: 0 }, error: null
  });
});

test('memory: the largest local model is part of the reserve', async () => {
  const meminfo = async () => ({ availableMb: 8000, error: null });
  const without = new Capacity({ config: config(), meminfo, log: silent });
  (await admit(without, { memoryMb: 4096 })).release();
  const withModel = new Capacity({ config: config({ CODE_RUNNER_RESERVE_LOCAL_MODEL_MB: '4700' }), meminfo, log: silent });
  await refused(admit(withModel, { memoryMb: 4096 }), /localModel 4700/);
  assert.equal(memoryReserve(withModel.config).total, 6900);
});

test('memory that cannot be measured refuses under runsc and is allowed, with a warning, under runc (macOS development)', async () => {
  const unknown = async () => ({ availableMb: null, error: 'ENOENT' });
  const runsc = new Capacity({ config: config({ CODE_RUNNER_RUNTIME: 'runsc' }), meminfo: unknown, log: silent });
  await refused(admit(runsc), /could not be measured/);
  const warned = [];
  const runc = new Capacity({ config: config(), meminfo: unknown, log: { ...silent, warn: (m) => warned.push(m) } });
  (await admit(runc)).release();
  assert.ok(warned.some((m) => /memory/.test(m)));
});

test('A1\'s checks still come first: the maintenance lock and the deadline refuse before a slot is taken', async () => {
  const c = config();
  const capacity = new Capacity({ config: c, meminfo: async () => ({ availableMb: 1e6, error: null }), log: silent });
  await refused(admit(capacity, { runSeconds: 360, stopIn: 1000 }), /deadline/);
  fs.mkdirSync(path.dirname(c.maintenanceFile), { recursive: true });
  fs.writeFileSync(c.maintenanceFile, '');
  await refused(admit(capacity), /maintenance/);
  assert.equal(capacity.status().slots.inUse, 0);
});

test('/proc/meminfo: MemAvailable in kB becomes MiB', () => {
  assert.equal(parseMemAvailableMb('MemTotal:       16384000 kB\nMemFree:  100 kB\nMemAvailable:    8388608 kB\n'), 8192);
  assert.equal(parseMemAvailableMb('MemTotal: 1 kB\n'), null);
  assert.equal(parseMemAvailableMb(''), null);
});

// ------------------------------------------------------------------ review of 2026-12-09, M10: waiting for a slot

const plenty = async () => ({ availableMb: 1e6, error: null });
const tick = (ms = 5) => new Promise((r) => setTimeout(r, ms));
/** One slot, and a wait of up to `seconds` for it. */
const waiting = (seconds = 30, env = {}) => new Capacity({ config: config({ CODE_RUNNER_SLOTS: '1', CODE_RUNNER_SLOT_WAIT_SECONDS: String(seconds), ...env }), meminfo: plenty, log: silent });
/** A promise's state, without waiting for it. */
async function settled(promise) {
  const pending = Symbol('pending');
  return (await Promise.race([promise.then(() => 'admitted', () => 'refused'), tick().then(() => pending)])) !== pending;
}

test('M10: the wait is on by default (180 s) and CODE_RUNNER_SLOT_WAIT_SECONDS=0 turns it off', () => {
  const { loadConfig } = require('../../src/config');
  const env = { CODE_RUNNER_TOKEN: 'k'.repeat(40), CODE_RUNNER_RUNTIME: 'runc' };
  assert.equal(loadConfig(env).slotWaitMs, 180000);
  assert.equal(loadConfig({ ...env, CODE_RUNNER_SLOT_WAIT_SECONDS: '0' }).slotWaitMs, 0);
  assert.equal(loadConfig({ ...env, CODE_RUNNER_SLOT_WAIT_SECONDS: '900' }).slotWaitMs, 900000);
  for (const bad of ['-1', '901', '1.5', 'long']) assert.throws(() => loadConfig({ ...env, CODE_RUNNER_SLOT_WAIT_SECONDS: bad }), /CODE_RUNNER_SLOT_WAIT_SECONDS/);
});

test('M10: a run that finds the slot taken waits for it and is admitted when it frees, first come first served', async () => {
  const capacity = waiting();
  const first = await admit(capacity);
  const order = [];
  const second = admit(capacity).then((t) => { order.push('second'); return t; });
  await tick(20);
  const third = admit(capacity).then((t) => { order.push('third'); return t; });
  await tick(20);
  assert.equal(await settled(second), false, 'the second run waits');
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 1, waiting: 2 });
  first.release();
  const b = await second;
  assert.deepEqual(order, ['second']);
  assert.equal(await settled(third), false, 'the third still waits: the slot went to the second');
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 1, waiting: 1 });
  b.release();
  b.release(); // idempotent: hands on one slot, not two
  const c = await third;
  assert.deepEqual(order, ['second', 'third']);
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 1, waiting: 0 });
  c.release();
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 0, waiting: 0 });
  assert.equal(capacity.reserved, 0);
});

test('M10: a slot handed to a waiter is not taken by a run that arrives just then', async () => {
  const capacity = waiting();
  const first = await admit(capacity);
  const second = admit(capacity);
  await tick(20);
  first.release();
  // The second has been handed the slot and is making its checks again (the daemon, the memory): a newcomer waits behind it.
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 1, waiting: 0 });
  const newcomer = admit(capacity);
  const b = await second;
  assert.equal(await settled(newcomer), false);
  b.release();
  (await newcomer).release();
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 0, waiting: 0 });
});

test('M10: the wait ends where the deadline would no longer leave the run its time, and the refusal says it waited', async () => {
  const capacity = waiting(30);
  const first = await admit(capacity);
  // runSeconds 60 and 60.15 s to the stop: 150 ms to wait in.
  const t0 = Date.now();
  const err = await refused(admit(capacity, { runSeconds: 60, stopIn: 60150 }), /the execution slot is in use \(CODE_RUNNER_SLOTS=1\), and still was after [0-9]+ ms of waiting/);
  const waited = Date.now() - t0;
  assert.ok(waited >= 100 && waited < 5000, `${waited} ms`);
  assert.equal(err.cause, 'admission_refused');
  // No time to wait in at all: refused at once, in the words it always had.
  const none = await refused(admit(capacity, { runSeconds: 60, stopIn: 60000 }), /^the execution slot is in use \(CODE_RUNNER_SLOTS=1\)$/);
  assert.equal(none.step, 'admission');
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 1, waiting: 0 });
  first.release();
  (await admit(capacity)).release();
});

test('M10: the wait ends at CODE_RUNNER_SLOT_WAIT_SECONDS, whatever the deadline leaves', async () => {
  const capacity = waiting(30);
  capacity.config.slotWaitMs = 120;
  const first = await admit(capacity);
  const t0 = Date.now();
  await refused(admit(capacity), /still was after [0-9]+ ms of waiting/);
  assert.ok(Date.now() - t0 >= 100 && Date.now() - t0 < 5000);
  // With the wait off the refusal is immediate.
  capacity.config.slotWaitMs = 0;
  const t1 = Date.now();
  await refused(admit(capacity), /^the execution slot is in use \(CODE_RUNNER_SLOTS=1\)$/);
  assert.ok(Date.now() - t1 < 1000);
  first.release();
});

test('M10: a caller that leaves while its run waits frees its place, and the run is cancelled', async () => {
  const capacity = waiting();
  const first = await admit(capacity);
  const controller = new AbortController();
  const gone = capacity.admit({ config: capacity.config, docker: fakeDocker(healthyDaemon()), limits: { memoryMb: 1024, runSeconds: 60 }, stopAt: Date.now() + 600000, signal: controller.signal });
  const stays = admit(capacity);
  await tick(20);
  assert.equal(capacity.status().slots.waiting, 2);
  controller.abort();
  let err;
  try { await gone; } catch (e) { err = e; }
  assert.ok(err instanceof Abstain);
  assert.equal(err.cause, 'cancelled');
  assert.equal(capacity.status().slots.waiting, 1);
  first.release();
  (await stays).release();
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 0, waiting: 0 });
});

test('M10: a waiter that is handed the slot and then refused (the memory, the lock) passes it on, and no slot is lost', async () => {
  let availableMb = 1e6;
  const c = config({ CODE_RUNNER_SLOTS: '1', CODE_RUNNER_SLOT_WAIT_SECONDS: '30' });
  const capacity = new Capacity({ config: c, meminfo: async () => ({ availableMb, error: null }), log: silent });
  const first = await admit(capacity);
  const big = admit(capacity, { memoryMb: 8192 });
  await tick(20);
  const small = admit(capacity, { memoryMb: 512 });
  await tick(20);
  // By the time the slot frees, the host has 4 GiB: the first in line no longer fits, the second does.
  availableMb = 4096;
  first.release();
  await refused(big, /4096 MiB available/);
  const ticket = await small;
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 1, waiting: 0 });
  ticket.release();
  assert.equal(capacity.reserved, 0);
  // The maintenance lock taken while a run waits refuses it when its turn comes.
  const held = await admit(capacity);
  const late = admit(capacity);
  await tick(20);
  fs.mkdirSync(path.dirname(c.maintenanceFile), { recursive: true });
  fs.writeFileSync(c.maintenanceFile, '');
  held.release();
  await refused(late, /maintenance/);
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 0, waiting: 0 });
  assert.equal(capacity.reserved, 0);
});

test('M10: at most MAX_SLOT_WAITERS runs wait; one more is refused at once', async () => {
  // 3, not 8: each waiter holds one of the adapter's 10 evaluation slots while it waits (second review 2026-12-09).
  assert.equal(MAX_SLOT_WAITERS, 3);
  const capacity = waiting();
  const first = await admit(capacity);
  const queue = Array.from({ length: MAX_SLOT_WAITERS }, () => admit(capacity));
  await tick(40);
  assert.equal(capacity.status().slots.waiting, MAX_SLOT_WAITERS);
  await refused(admit(capacity), new RegExp(`${MAX_SLOT_WAITERS} runs already wait for one`));
  // Each in turn.
  let ticket = first;
  for (const next of queue) {
    ticket.release();
    ticket = await next;
  }
  ticket.release();
  assert.deepEqual(capacity.status().slots, { total: 1, inUse: 0, waiting: 0 });
});

test('M10: with several slots a run waits only when all are taken, and any release serves it', async () => {
  const capacity = new Capacity({ config: config({ CODE_RUNNER_SLOTS: '2', CODE_RUNNER_SLOT_WAIT_SECONDS: '30' }), meminfo: plenty, log: silent });
  const a = await admit(capacity);
  const b = await admit(capacity);
  const c = admit(capacity);
  await tick(20);
  assert.deepEqual(capacity.status().slots, { total: 2, inUse: 2, waiting: 1 });
  b.release();
  (await c).release();
  a.release();
  assert.deepEqual(capacity.status().slots, { total: 2, inUse: 0, waiting: 0 });
});
