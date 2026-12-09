'use strict';

/**
 * The one place the runner starts a process: the docker CLI, with an argv
 * array and `shell: false` (design §9.1: "drives Docker with argv arrays,
 * never a shell"), and `<runtime> --version` for the runtime the daemon names
 * (node A3b, runtimeVersion below). Claim content never becomes a host command;
 * it reaches the sandbox as stdin of `docker exec`.
 *
 * The child environment is an allow-list. Nothing else the runner's process
 * holds (its bearer token, anything an operator exported) reaches Docker or a
 * container. DOCKER_CONFIG points at the runner's own empty directory, so the
 * CLI never reads the operator's registry credentials either.
 */

const { spawn } = require('node:child_process');
const { Capped } = require('./capture');

/** How long `<runtime> --version` may take, and how much of its answer is kept. */
const RUNTIME_VERSION_TIMEOUT_MS = 10000;
const RUNTIME_VERSION_BYTES = 4096;

const PASS_THROUGH = ['PATH', 'HOME', 'DOCKER_TLS_VERIFY', 'DOCKER_CERT_PATH'];

/** Control commands (inspect, info, ps, rm) never need more than this. */
const CONTROL_OUTPUT_BYTES = 1024 * 1024;

const UNREACHABLE = /Cannot connect to the Docker daemon|error during connect|permission denied while trying to connect to the Docker daemon/i;
/** `dial unix <socket>: connect: …`, on one line. */
const DIAL = /dial unix /i;
const CONNECT = /: connect:/i;
const LINE_END = /[\n\r\u2028\u2029]/;

/**
 * Whether the docker CLI's stderr says the daemon could not be reached. A pull's stderr carries what a registry
 * answered, up to CONTROL_OUTPUT_BYTES, so the last form is read line by line and not as `dial unix .*: connect:`,
 * which goes to the line's end once from each `dial unix ` (review of 2026-12-09, H3).
 */
function isUnreachableText(text) {
  const s = text || '';
  if (UNREACHABLE.test(s)) return true;
  if (!DIAL.test(s)) return false;
  return s.split(LINE_END).some((line) => {
    const at = line.search(DIAL);
    return at >= 0 && CONNECT.test(line.slice(at + 'dial unix '.length));
  });
}

function dockerChildEnv({ baseEnv = process.env, dockerHost = null, dockerConfigDir }) {
  const env = {};
  for (const key of PASS_THROUGH) {
    if (typeof baseEnv[key] === 'string' && baseEnv[key] !== '') env[key] = baseEnv[key];
  }
  if (dockerHost) env.DOCKER_HOST = dockerHost;
  else {
    delete env.DOCKER_TLS_VERIFY;
    delete env.DOCKER_CERT_PATH;
  }
  if (dockerConfigDir) env.DOCKER_CONFIG = dockerConfigDir;
  return env;
}

/**
 * @param {object} opts
 * @param {string} [opts.bin] - the docker CLI
 * @param {string|null} [opts.dockerHost] - DOCKER_HOST from the config (null: the CLI default)
 * @param {string} [opts.dockerConfigDir] - the runner's own DOCKER_CONFIG
 * @param {object} [opts.baseEnv] - where PATH and HOME come from
 */
function createDocker({ bin = 'docker', dockerHost = null, dockerConfigDir, baseEnv = process.env, spawnImpl = spawn } = {}) {
  const env = dockerChildEnv({ baseEnv, dockerHost, dockerConfigDir });

  /**
   * Run `docker <args>`. Never throws.
   *
   * @param {string[]} args
   * @param {object} [o]
   * @param {number} [o.timeoutMs] - kill the CLI after this long
   * @param {AbortSignal} [o.signal] - kill the CLI when aborted
   * @param {Buffer} [o.stdin] - bytes for its stdin (else stdin is closed)
   * @param {{write(Buffer):boolean}} [o.stdout] - sink; a false return stops the CLI
   * @param {{write(Buffer):boolean}} [o.stderr] - sink
   * @returns {Promise<{exitCode:number|null, signal:string|null, timedOut:boolean, aborted:boolean, spawnError:string|null, durationMs:number}>}
   */
  function run(args, { timeoutMs, signal, stdin, stdout, stderr } = {}) {
    if (!Array.isArray(args) || args.some((a) => typeof a !== 'string')) {
      return Promise.reject(new TypeError('docker args must be an array of strings'));
    }
    const started = Date.now();
    return new Promise((resolve) => {
      let child;
      let settled = false;
      let timedOut = false;
      let aborted = false;
      let timer = null;
      const finish = (res) => {
        if (settled) return;
        settled = true;
        if (timer) clearTimeout(timer);
        if (signal) signal.removeEventListener('abort', onAbort);
        resolve({ timedOut, aborted, durationMs: Date.now() - started, ...res });
      };
      const kill = () => {
        try { child.kill('SIGKILL'); } catch (_) { /* already gone */ }
      };
      const onAbort = () => { aborted = true; kill(); };

      if (signal && signal.aborted) {
        aborted = true;
        finish({ exitCode: null, signal: null, spawnError: null });
        return;
      }
      try {
        child = spawnImpl(bin, args, {
          env,
          shell: false,
          windowsHide: true,
          stdio: [stdin ? 'pipe' : 'ignore', 'pipe', 'pipe']
        });
      } catch (err) {
        finish({ exitCode: null, signal: null, spawnError: err.message });
        return;
      }
      child.on('error', (err) => finish({ exitCode: null, signal: null, spawnError: err.message }));
      child.on('close', (code, sig) => finish({ exitCode: code, signal: sig, spawnError: null }));
      const pipe = (stream, sink) => {
        stream.on('data', (chunk) => {
          if (sink && sink.write(chunk) === false) kill();
        });
      };
      pipe(child.stdout, stdout);
      pipe(child.stderr, stderr);
      if (stdin) {
        child.stdin.on('error', () => { /* the command stopped reading */ });
        child.stdin.end(stdin);
      }
      if (timeoutMs !== undefined && timeoutMs !== null) {
        timer = setTimeout(() => { timedOut = true; kill(); }, Math.max(0, timeoutMs));
      }
      if (signal) signal.addEventListener('abort', onAbort, { once: true });
    });
  }

  /**
   * `<binary> --version`, for the runtime the daemon names (runtime.js): the
   * runtime is the daemon's own binary, on this host, so the daemon's answer
   * to which release it is cannot be had any other way (`docker info` has the
   * path, not the release). No shell, an empty environment, a capped answer.
   * Never throws.
   * @param {string} binary - an absolute path
   * @returns {Promise<{exitCode:number|null, stdout:string, stderr:string, spawnError:string|null}>}
   */
  function runtimeVersion(binary, { timeoutMs = RUNTIME_VERSION_TIMEOUT_MS } = {}) {
    return new Promise((resolve) => {
      const out = new Capped(RUNTIME_VERSION_BYTES);
      let child;
      let timer = null;
      let settled = false;
      const finish = (exitCode, spawnError) => {
        if (settled) return;
        settled = true;
        if (timer) clearTimeout(timer);
        resolve({ exitCode, stdout: out.bytes().toString('utf8'), stderr: '', spawnError });
      };
      try {
        child = spawnImpl(binary, ['--version'], { env: {}, shell: false, windowsHide: true, stdio: ['ignore', 'pipe', 'ignore'] });
      } catch (err) {
        finish(null, err.message);
        return;
      }
      child.on('error', (err) => finish(null, err.message));
      child.on('close', (code) => finish(code, null));
      child.stdout.on('data', (chunk) => { out.write(chunk); });
      timer = setTimeout(() => {
        try { child.kill('SIGKILL'); } catch (_) { /* already gone */ }
        finish(null, `${binary} --version did not answer in time`);
      }, Math.max(0, timeoutMs));
    });
  }

  return { run, runtimeVersion, env: Object.freeze({ ...env }) };
}

/**
 * Run a control command and return its output as text, capped.
 * @returns {Promise<object>} run()'s result plus stdout, stderr (strings) and
 *   stdoutOverLimit.
 */
async function runText(docker, args, { maxBytes = CONTROL_OUTPUT_BYTES, ...opts } = {}) {
  const out = new Capped(maxBytes);
  const err = new Capped(64 * 1024);
  // Keep reading past the cap: only the bytes kept are bounded, and stopping
  // the CLI here would turn a long answer into a failure.
  const sink = (c) => ({ write: (chunk) => { c.write(chunk); return true; } });
  const res = await docker.run(args, { ...opts, stdout: sink(out), stderr: sink(err) });
  return {
    ...res,
    stdout: out.bytes().toString('utf8'),
    stderr: err.bytes().toString('utf8'),
    stdoutOverLimit: out.overLimit
  };
}

module.exports = { createDocker, runText, dockerChildEnv, isUnreachableText, CONTROL_OUTPUT_BYTES };
