'use strict';

/**
 * Admission (design §9.2 step 1, §9.6, §11, §12): refuse early, before a pull
 * or a container, rather than fail late. A refusal is an abstain (error, no
 * commit), which costs the operator the timeliness penalty, so each check is
 * one the run could not survive.
 *
 * admitRun() (node A1) checks the maintenance lock, the conformance pass where
 * one is asked for (node A8), the deadline and the daemon. Capacity (node A1b) adds, after those:
 *
 * - **Execution slots** (CODE_RUNNER_SLOTS, default 1): at most that many
 *   runs hold a slot at once, from admission until their sandboxes are gone.
 *   A run that finds every slot taken waits for one (review of 2026-12-09,
 *   M10: with one slot and no wait, a slow claim on one listing made the
 *   arbiter abstain on every other claim that arrived meanwhile). The wait
 *   is first come, first served, and bounded three ways: by the time its
 *   own deadline leaves beyond what the run may need (so a run admitted
 *   after a wait still has its runSeconds and its scan), by
 *   CODE_RUNNER_SLOT_WAIT_SECONDS (default 180; 0 refuses at once, as
 *   before), and by MAX_SLOT_WAITERS runs waiting at once. Every check is
 *   made again after the wait, on what is true then. The External Adapter
 *   waits for the runner's answer until that same deadline either way.
 * - **The memory reserve**, as in verdikta-agents' sandbox-kit: a run is
 *   admitted only if the host's available memory (MemAvailable), less the
 *   memory limits of the runs already admitted (their whole limit, whatever
 *   they use yet) and this run's own limit, leaves the reserve: headroom for
 *   Chainlink, Postgres and the AI Node on top of what they use now, and
 *   the largest local (Ollama) model, which an evaluation may load at any
 *   moment. The installer (A8) sets the model's size; the defaults are in
 *   config.js.
 *
 * The disk check for the pull is the image cache's (images.js), because only
 * a pull needs it.
 */

const fs = require('node:fs');
const { ABSTAIN, Abstain } = require('./result');
const { dockerInfo } = require('./daemon');
const { passProblem } = require('./conformance');

const nullLog = { info() {}, warn() {}, error() {}, debug() {} };

/**
 * Runs that may wait for a slot at once: each holds its request (megabytes), its caller's
 * connection, and one of the External Adapter's evaluation slots (10 by default) for as long as
 * it waits. It was 8: one running claim and 8 waiters held 9 of those 10 for up to
 * CODE_RUNNER_SLOT_WAIT_SECONDS, and every text request of that time found the adapter full
 * (second review 2026-12-09, item 6). With 3, a burst of claims holds at most 4.
 */
const MAX_SLOT_WAITERS = 3;

/** True while an install or upgrade holds the lock (the installer creates the file, A8). */
function maintenanceLocked(file, exists = fs.existsSync) {
  return Boolean(file) && exists(file);
}

/**
 * @param {object} o
 * @param {object} o.config
 * @param {object} o.docker
 * @param {object} o.limits - effective limits
 * @param {number} o.stopAt - when the run must have stopped (deadline minus the reserve), epoch ms
 * @param {number} [o.now]
 * @param {AbortSignal} [o.signal]
 * @throws {Abstain}
 */
async function admitRun({ config, docker, limits, stopAt, now = Date.now(), signal, exists = fs.existsSync, toolReserveMs = 0 }) {
  const refuse = (detail) => new Abstain(ABSTAIN.ADMISSION_REFUSED, detail, { step: 'admission' });
  if (maintenanceLocked(config.maintenanceFile, exists)) {
    throw refuse(`the maintenance lock ${config.maintenanceFile} is held (an install or upgrade is running)`);
  }
  const noPass = config.conformanceFile ? passProblem(config.conformanceFile) : null;
  if (noPass) throw new Abstain(ABSTAIN.NO_CONFORMANCE_PASS, noPass, { step: 'admission' });
  const needMs = limits.runSeconds * 1000 + toolReserveMs;
  const haveMs = stopAt - now;
  if (haveMs < needMs) {
    throw refuse(`the deadline leaves ${Math.max(0, haveMs)} ms; the run may need ${needMs} ms (runSeconds${toolReserveMs ? ' and the scan' : ''})`);
  }
  const info = await dockerInfo(docker, { timeoutMs: Math.min(10000, haveMs), signal });
  if (!info.reachable) throw new Abstain(ABSTAIN.DOCKER_UNREACHABLE, info.error, { step: 'admission' });
  if (!Object.prototype.hasOwnProperty.call(info.runtimes, config.runtime)) {
    throw refuse(`the Docker daemon has no ${config.runtime} runtime registered`);
  }
}

/** MemAvailable from /proc/meminfo, in MiB (null when the line is missing). */
function parseMemAvailableMb(text) {
  const m = /^MemAvailable:\s+([0-9]+)\s+kB\s*$/m.exec(String(text || ''));
  return m ? Math.floor(Number(m[1]) / 1024) : null;
}

/** The host's available memory. On macOS there is no /proc/meminfo (Docker Desktop's VM is elsewhere anyway). */
async function readMeminfo(readFile = (p) => fs.promises.readFile(p, 'utf8')) {
  try {
    const mb = parseMemAvailableMb(await readFile('/proc/meminfo'));
    return mb === null ? { availableMb: null, error: '/proc/meminfo has no MemAvailable line' } : { availableMb: mb, error: null };
  } catch (err) {
    return { availableMb: null, error: err.code || err.message };
  }
}

/** The memory reserve in MiB, by part, and its total. */
function memoryReserve(config) {
  const { chainlink, postgres, aiNode, localModel } = config.memoryReserveMb;
  return { chainlink, postgres, aiNode, localModel, total: chainlink + postgres + aiNode + localModel };
}

class Capacity {
  /**
   * @param {object} o
   * @param {object} o.config - slots, memoryReserveMb, runtime (and admitRun's settings)
   * @param {Function} [o.meminfo] - async () => { availableMb, error }
   * @param {object} [o.log]
   */
  constructor({ config, meminfo = readMeminfo, log = nullLog }) {
    this.config = config;
    this.meminfo = meminfo;
    this.log = log;
    /** One per admitted run: { memoryMb, release }. */
    this.tickets = new Set();
    this.last = { availableMb: null, error: 'not measured yet' };
    /** Why no run is admitted at all for now (null: runs are admitted). */
    this.held = null;
    /** Runs waiting for a slot, in the order they came: { wake }. */
    this.waiters = [];
    /** Slots a release handed to a waiter that has not taken its ticket yet: no other run may take them. */
    this.reserved = 0;
  }

  /** A slot is free: it goes to the run that has waited longest, if any waits. */
  passSlot() {
    const next = this.waiters.shift();
    if (!next) return;
    this.reserved += 1;
    next.wake(true);
  }

  /**
   * Wait for a slot, at most `ms`, and no longer than the caller stays. Resolves true when a release handed this run
   * a slot (counted in `reserved` until the run takes its ticket or gives it up), false when the time ran out or
   * the caller left.
   */
  waitForSlot(ms, signal) {
    return new Promise((resolve) => {
      let timer = null;
      const waiter = {
        wake: (got) => {
          clearTimeout(timer);
          if (signal) signal.removeEventListener('abort', leave);
          resolve(got);
        }
      };
      const leave = () => {
        const at = this.waiters.indexOf(waiter);
        // Not in the queue: a release has already handed it a slot.
        if (at < 0) return;
        this.waiters.splice(at, 1);
        waiter.wake(false);
      };
      this.waiters.push(waiter);
      timer = setTimeout(leave, ms);
      if (signal) {
        signal.addEventListener('abort', leave, { once: true });
        if (signal.aborted) leave();
      }
    });
  }

  /**
   * Admit nothing until open(): sandboxes this process holds no ticket for
   * (an earlier process's, after a crash) may still be running, with slots
   * and memory nobody accounts for. index.js holds admission from before
   * the listener until the startup sweep has removed them.
   */
  hold(reason) {
    this.held = String(reason);
  }

  open() {
    this.held = null;
  }

  async measure() {
    try {
      const m = await this.meminfo();
      this.last = { availableMb: Number.isFinite(m.availableMb) ? m.availableMb : null, error: m.error || null };
    } catch (err) {
      this.last = { availableMb: null, error: err.code || err.message };
    }
    return this.last;
  }

  committedMb() {
    let n = 0;
    for (const t of this.tickets) n += t.memoryMb;
    return n;
  }

  /**
   * admitRun()'s checks, then a slot and the memory reserve. Resolves a
   * ticket whose release() frees the slot and the memory (idempotent) and
   * hands the slot to the run that has waited longest. With every slot
   * taken it waits for one, within the bounds above, and then makes every
   * check again.
   * @throws {Abstain}
   */
  async admit({ config = this.config, docker, limits, stopAt, now = Date.now(), signal, exists = fs.existsSync, sandboxes = 1, minMemoryMb = 0, toolReserveMs = 0 }) {
    // A run with the fix check has two sandboxes open at once, each with the spec's memory limit (node A3a).
    const count = Number.isInteger(sandboxes) && sandboxes > 0 ? sandboxes : 1;
    // A tool's sandbox (the scanner, A3c) opens once the others are closed, with limits of its own: the run holds at least its memory.
    const memoryMb = Math.max(limits.memoryMb * count, minMemoryMb);
    const refuse = (detail) => new Abstain(ABSTAIN.ADMISSION_REFUSED, detail, { step: 'admission' });
    const inUse = config.slots === 1
      ? 'the execution slot is in use (CODE_RUNNER_SLOTS=1)'
      : `all ${config.slots} execution slots are in use (CODE_RUNNER_SLOTS)`;
    const needMs = limits.runSeconds * 1000 + toolReserveMs;
    const waitLimitMs = Number.isFinite(config.slotWaitMs) && config.slotWaitMs > 0 ? config.slotWaitMs : 0;
    const waitUntil = Date.now() + waitLimitMs;
    let waitedMs = 0;
    /** A release handed this run a slot (`reserved` counts it) and it has not taken its ticket yet. */
    let handed = false;
    try {
      for (let pass = 0; ; pass += 1) {
        await admitRun({ config, docker, limits, stopAt, now: pass === 0 ? now : Date.now(), signal, exists, toolReserveMs });
        const mem = await this.measure();
        // From here on nothing is awaited: the check and the taking of the slot are one step.
        if (this.held) throw refuse(this.held);
        if (handed || this.tickets.size + this.reserved < config.slots) {
          const reserve = memoryReserve(config);
          const committed = this.committedMb();
          if (mem.availableMb === null) {
            if (config.runtime === 'runsc') {
              throw refuse(`the host's available memory could not be measured (${mem.error}), so the memory reserve cannot be kept`);
            }
            this.log.warn('the host\'s available memory could not be measured; admitting without the memory check (runc development)', { error: mem.error });
          } else if (mem.availableMb - committed - memoryMb < reserve.total) {
            throw refuse(`the host has ${mem.availableMb} MiB available, ${committed} MiB held by runs in flight, and this run may use `
              + `${memoryMb} MiB${count > 1 ? ` (${count} sandboxes of ${limits.memoryMb} MiB)` : ''}; ${reserve.total} MiB stays reserved (chainlink ${reserve.chainlink}, postgres ${reserve.postgres}, `
              + `aiNode ${reserve.aiNode}, localModel ${reserve.localModel})`);
          }
          if (handed) {
            this.reserved -= 1;
            handed = false;
          }
          const ticket = {
            memoryMb,
            release: () => {
              if (this.tickets.delete(ticket)) this.passSlot();
            }
          };
          this.tickets.add(ticket);
          return ticket;
        }
        // Every slot is taken. Wait for one while the deadline still leaves the run its time afterwards.
        const started = Date.now();
        const waitMs = Math.min(waitUntil - started, stopAt - started - needMs);
        if (!(waitMs > 0)) throw refuse(waitedMs > 0 ? `${inUse}, and still was after ${waitedMs} ms of waiting` : inUse);
        if (this.waiters.length >= MAX_SLOT_WAITERS) throw refuse(`${inUse}, and ${this.waiters.length} runs already wait for one`);
        handed = await this.waitForSlot(waitMs, signal);
        waitedMs += Date.now() - started;
        if (!handed) {
          if (signal && signal.aborted) throw new Abstain(ABSTAIN.CANCELLED, 'the run was cancelled while it waited for an execution slot', { step: 'admission' });
          throw refuse(`${inUse}, and still was after ${waitedMs} ms of waiting (CODE_RUNNER_SLOT_WAIT_SECONDS, and the time the deadline leaves beyond the run's own)`);
        }
        if (waitedMs > 0) this.log.info('a run waited for an execution slot', { waitedMs });
      }
    } finally {
      // Handed a slot and not admitted after all (a check failed after the wait): the slot goes to the next in line.
      if (handed) {
        this.reserved -= 1;
        this.passSlot();
      }
    }
  }

  status() {
    const { total, ...parts } = memoryReserve(this.config);
    return {
      held: this.held,
      slots: { total: this.config.slots, inUse: this.tickets.size + this.reserved, waiting: this.waiters.length },
      memory: { availableMb: this.last.availableMb, committedMb: this.committedMb(), reserveMb: total, reserve: parts, error: this.last.error }
    };
  }
}

module.exports = { admitRun, maintenanceLocked, Capacity, readMeminfo, parseMemAvailableMb, memoryReserve, MAX_SLOT_WAITERS };
