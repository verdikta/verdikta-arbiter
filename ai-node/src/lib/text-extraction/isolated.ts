/**
 * Document parsers run in a child process, not in the AI node's own.
 *
 * mammoth (DOCX, DOC), pdf-parse (PDF) and textract (ODT, HTML, CSV) parse a file a stranger wrote,
 * synchronously and in memory. Inside the server a 62 KB DOCX froze every request for 13 s and added
 * 1.3 GiB, a 245 KB one aborted the process on its heap limit, and a 123 KB PDF held the event loop
 * for 25 s (review 2026-12-02). The 60 s extraction timeout was a timer in the same process, so it
 * could not fire while the parser ran, and nothing restarts an AI node that aborts. One submission
 * did this to every arbiter seated on its round.
 *
 * So each parse is a child (extract-worker.js in the AI node's directory) with:
 *   - a heap limit            AI_NODE_EXTRACT_HEAP_MB      (512)
 *   - a resident-memory limit AI_NODE_EXTRACT_RSS_MB       (1024; a ZIP inflates outside the heap)
 *   - a wall-clock limit      AI_NODE_EXTRACT_TIMEOUT_MS   (60000)
 *   - at most                 AI_NODE_EXTRACT_CONCURRENCY  (2) of them at once, the rest wait
 * Over a limit the child's whole process group is killed, and the file is reported as one whose text
 * could not be extracted, which the callers already handle. The child gets PATH and HOME only: no
 * provider key is in its environment.
 *
 * AI_NODE_EXTRACT_INLINE=1 calls the libraries in this process, as before (the handlers' own unit
 * tests mock them; not for a production node).
 */

import { spawn } from 'child_process';
import fs from 'fs';
import path from 'path';

export type ExtractLibrary = 'mammoth' | 'pdf-parse' | 'pdf-pages' | 'textract';

export interface IsolatedResult {
  text: string;
  numpages?: number;
}

const MAX_ANSWER_BYTES = 16 * 1024 * 1024;

function positiveInt(raw: string | undefined, fallback: number): number {
  const parsed = raw !== undefined && /^\d+$/.test(raw.trim()) ? Number(raw.trim()) : NaN;
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : fallback;
}

export function extractionLimits(env: NodeJS.ProcessEnv = process.env) {
  return {
    heapMb: positiveInt(env.AI_NODE_EXTRACT_HEAP_MB, 512),
    rssMb: positiveInt(env.AI_NODE_EXTRACT_RSS_MB, 1024),
    timeoutMs: positiveInt(env.AI_NODE_EXTRACT_TIMEOUT_MS, 60_000),
    concurrency: positiveInt(env.AI_NODE_EXTRACT_CONCURRENCY, 2),
  };
}

export function isolationOff(env: NodeJS.ProcessEnv = process.env): boolean {
  return env.AI_NODE_EXTRACT_INLINE === '1';
}

function workerPath(env: NodeJS.ProcessEnv = process.env): string {
  return env.AI_NODE_EXTRACT_WORKER || path.join(process.cwd(), 'extract-worker.js');
}

let running = 0;
const waiting: Array<() => void> = [];

async function withSlot<T>(limit: number, task: () => Promise<T>): Promise<T> {
  if (running >= limit) await new Promise<void>(resolve => waiting.push(resolve));
  else running++;
  try {
    return await task();
  } finally {
    const next = waiting.shift();
    if (next) next();          // the slot passes straight to the next in line
    else running--;
  }
}

/** The child's resident memory in MiB, or null when it cannot be read (not Linux, or already gone). */
function residentMb(pid: number): number | null {
  try {
    const match = /^VmRSS:\s+(\d+) kB/m.exec(fs.readFileSync(`/proc/${pid}/status`, 'utf8'));
    return match ? Number(match[1]) / 1024 : null;
  } catch {
    return null;
  }
}

function killGroup(pid: number | undefined): void {
  if (!pid) return;
  try { process.kill(-pid, 'SIGKILL'); } catch { /* gone already */ }
}

/**
 * Run one parser on one file in a child process.
 * @throws when the parser fails, or the child goes over a limit or dies
 */
export function runIsolated(library: ExtractLibrary, buffer: Buffer, mimeType: string,
  limits = extractionLimits()): Promise<IsolatedResult> {
  return withSlot(limits.concurrency, () => new Promise<IsolatedResult>((resolve, reject) => {
    const child = spawn(process.execPath, [`--max-old-space-size=${limits.heapMb}`, workerPath(), library, mimeType], {
      stdio: ['pipe', 'ignore', 'ignore', 'pipe'],
      detached: true,           // its own process group, so what it starts (pdftotext, antiword) dies with it
      env: { PATH: process.env.PATH ?? '', HOME: process.env.HOME ?? '' } as unknown as NodeJS.ProcessEnv,
    });
    let settled = false;
    let stopped: string | null = null;
    const chunks: Buffer[] = [];
    let received = 0;

    const stop = (reason: string) => {
      if (stopped === null) stopped = reason;
      killGroup(child.pid);
    };
    const timer = setTimeout(() => stop(`took longer than ${limits.timeoutMs} ms`), limits.timeoutMs);
    const watch = setInterval(() => {
      const mb = child.pid ? residentMb(child.pid) : null;
      if (mb !== null && mb > limits.rssMb) stop(`used more than ${limits.rssMb} MiB of memory`);
    }, 200);
    const finish = (error: Error | null, value?: IsolatedResult) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      clearInterval(watch);
      killGroup(child.pid);
      if (error) reject(error); else resolve(value as IsolatedResult);
    };

    const answerPipe = child.stdio[3] as NodeJS.ReadableStream;
    answerPipe.on('data', (chunk: Buffer) => {
      received += chunk.length;
      if (received > MAX_ANSWER_BYTES) stop('answered with more than the worker may send');
      else chunks.push(chunk);
    });
    answerPipe.on('error', () => {});
    child.stdin?.on('error', () => {});          // the child may die before it has read the file
    child.on('error', (error) => finish(new Error(`the extraction process could not be started: ${error.message}`)));
    child.on('close', (code, signal) => {
      if (stopped !== null) return finish(new Error(`the document parser ${stopped} and was stopped`));
      let answer: { ok?: boolean; text?: unknown; numpages?: unknown; error?: unknown } | null = null;
      try { answer = JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch { answer = null; }
      if (!answer || typeof answer !== 'object') {
        // no answer: the parser took the process down (out of heap is an abort, signal SIGABRT)
        return finish(new Error(`the document parser ended without an answer (${signal ?? `exit ${code}`}); the file may be too large when unpacked`));
      }
      if (answer.ok !== true) return finish(new Error(typeof answer.error === 'string' ? answer.error : 'the document parser failed'));
      finish(null, {
        text: typeof answer.text === 'string' ? answer.text : '',
        numpages: typeof answer.numpages === 'number' ? answer.numpages : undefined,
      });
    });
    child.stdin?.end(buffer);
  }));
}
