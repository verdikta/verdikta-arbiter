// Review 2026-12-02 (fourth wave, "the content is the attacker"). What a stranger's archive could make
// this adapter do, and the bound now on each:
//  1. a manifest "name" or file name of any length was quoted whole into the justification (84 MB:
//     no arbiter could pin it inside the reveal window, and the commit records filled the heap);
//  2. a manifest could list any number of files by hash, each a download retried for a minute, and
//     an evaluation had no deadline (services/asyncRuns.test.js has the deadline);
//  3. poc.patch was turned into a string and split before its size was looked at.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { createClient, validator } = require('@verdikta/common');
const cidFor = require('../helpers/cid.cjs');
const { MalformedArchiveError, CHECKS, validateBCIDArchive, buildMalformedSubmissionVerdict } = require('../../utils/bcidValidation');
const { assertManifestReferences } = require('../../utils/evidenceBoundary');
const { isWorkBudgetError, DEFAULT_WORK_BUDGET } = require('../../utils/workBudget');
const { readMember, looksLikePatch } = require('../../codeReview/archiveMembers');
const { installCidFetchCache, runWithRequestContext } = require('../../services/cidFetchCache');

jest.mock('../../services/aiClient');
const evaluateHandler = require('../../handlers/evaluateHandler');

const MIB = 1024 * 1024;
let temp;
beforeEach(() => { temp = fs.mkdtempSync(path.join(os.tmpdir(), 'hostile-content-')); });
afterEach(() => { fs.rmSync(temp, { recursive: true, force: true }); });

describe('1. what an archive says about itself is quoted in part, never whole', () => {
  it('a reason and an expected name are kept to a few hundred characters', () => {
    const error = new MalformedArchiveError({ cid: 'QmX', expectedName: 'n'.repeat(5000), check: CHECKS.NAME_MISMATCH, reason: 'r'.repeat(MIB) });
    expect(error.reason.length).toBeLessThan(700);
    expect(error.reason).toMatch(/more characters\)$/);
    expect(error.expectedName.length).toBeLessThan(260);
    expect(error.message.length).toBeLessThan(1000);
    expect(new MalformedArchiveError({ cid: 'QmX', check: CHECKS.MANIFEST_MISSING, reason: 'short' }).reason).toBe('short');
  });

  it('a bCID whose manifest has a 4 MiB name, or names a 4 MiB primary file, gets a small verdict', async () => {
    const primaryManifest = { outcomes: ['DONT_FUND', 'FUND'] };
    for (const manifest of [
      { version: '1.0', name: 'A'.repeat(4 * MIB), primary: { filename: 'primary_query.json' } },
      { version: '1.0', name: 'work', primary: { filename: 'B'.repeat(4 * MIB) } }
    ]) {
      const root = fs.mkdtempSync(path.join(temp, 'bcid-'));
      fs.writeFileSync(path.join(root, 'manifest.json'), JSON.stringify(manifest));
      fs.writeFileSync(path.join(root, 'primary_query.json'), JSON.stringify({ query: 'the work' }));
      const error = await validateBCIDArchive(root, { cid: cidFor('big'), expectedName: 'submittedWork', validator }).then(() => null, (e) => e);
      expect(error).toBeInstanceOf(MalformedArchiveError);
      const verdict = buildMalformedSubmissionVerdict(primaryManifest, [error]);
      expect(verdict.scores.map((s) => s.score)).toEqual([1000000, 0]);
      expect(JSON.stringify(verdict).length).toBeLessThan(10000);
    }
  });

  it('whatever a result holds, its justification document fits one IPFS chunk and the scores are untouched', () => {
    const { _boundResult: boundResult, MAX_JUSTIFICATION_BYTES } = evaluateHandler;
    expect(MAX_JUSTIFICATION_BYTES).toBeLessThan(262144);
    const small = { scores: [{ outcome: 'A', score: 600000 }, { outcome: 'B', score: 400000 }], justification: 'because' };
    expect(boundResult(small)).toBe(small);

    const scores = [{ outcome: 'O'.repeat(50000), score: 123456 }, { outcome: 'B', score: 876544 }];
    for (const big of [
      { scores, justification: '\u0000'.repeat(3 * MIB) },                                   // 6 bytes each once in JSON
      { scores, justification: 'ok', model_results: [{ model: 'm', text: 'x'.repeat(MIB) }] },
      { scores, justification: 'ok', metadata: { verdict_source: 'malformed-bcid-archive', malformed_archives: [{ reason: 'y'.repeat(MIB) }] } },
      { scores, justification: 'ok', error: 'e'.repeat(MIB), warnings: ['w'.repeat(MIB)] }
    ]) {
      const bounded = boundResult(big);
      const bytes = Buffer.byteLength(JSON.stringify({ ...bounded, timestamp: new Date().toISOString(), arbiter: {} }, null, 2));
      expect(bytes).toBeLessThanOrEqual(MAX_JUSTIFICATION_BYTES);
      expect(bounded.scores.map((s) => s.score)).toEqual([123456, 876544]);
      expect(bounded.warnings.join(' ')).toMatch(/shortened/);
    }
    const kept = boundResult({ scores, justification: 'ok', metadata: { verdict_source: 'malformed-bcid-archive', malformed_archives: [{ reason: 'y'.repeat(MIB) }] } });
    expect(kept.metadata).toEqual({ verdict_source: 'malformed-bcid-archive' });

    // thousands of outcomes cannot be cut down without changing what was committed: refused
    const many = { scores: Array.from({ length: 20000 }, (_, i) => ({ outcome: `outcome-${i}`, score: 50 })), justification: 'x' };
    expect(() => boundResult(many)).toThrow(/too large/);
  });
});

describe('2. a manifest may reference only as many files by hash as a run may read', () => {
  const entry = (i) => ({ name: `file${i}`, type: 'ipfs/cid', hash: cidFor(`ref-${i}`) });
  it('at the limit it passes; one more is a work-budget refusal, before any fetch', async () => {
    const max = DEFAULT_WORK_BUDGET.maxAttachments;
    const at = { primary: { filename: 'primary_query.json' }, additional: Array.from({ length: max - 2 }, (_, i) => entry(i)), support: [entry('s1'), entry('s2')] };
    await expect(assertManifestReferences(at, temp)).resolves.toBeUndefined();
    const over = { ...at, support: [...at.support, entry('s3')] };
    const error = await assertManifestReferences(over, temp).then(() => null, (e) => e);
    expect(isWorkBudgetError(error)).toBe(true);
    expect(error.message).toMatch(/references 21 files by hash \(at most 20\)/);
    // the same CID listed many times counts each time: each listing is a fetch
    const repeated = { primary: { filename: 'primary_query.json' }, additional: Array.from({ length: 1000 }, () => entry('same')) };
    await expect(assertManifestReferences(repeated, temp)).rejects.toThrow(/1000 files by hash/);
    // files inside the archive are not counted here (the attachment budget counts them later)
    const local = { primary: { filename: 'primary_query.json' }, additional: Array.from({ length: 100 }, (_, i) => ({ name: `f${i}`, type: 'text/plain', filename: `f${i}.txt` })) };
    await expect(assertManifestReferences(local, temp)).resolves.toBeUndefined();
  });

  it('a bCID over the limit settles as a malformed submission, like any other over the work limits', async () => {
    fs.writeFileSync(path.join(temp, 'manifest.json'), JSON.stringify({
      version: '1.0', name: 'submittedWork', primary: { filename: 'primary_query.json' },
      additional: Array.from({ length: 21 }, (_, i) => entry(i))
    }));
    fs.writeFileSync(path.join(temp, 'primary_query.json'), JSON.stringify({ query: 'q' }));
    const error = await validateBCIDArchive(temp, { cid: cidFor('many'), expectedName: 'submittedWork', validator }).then(() => null, (e) => e);
    expect(isWorkBudgetError(error)).toBe(true);     // fetchAndTriageArchives classes it OVER_WORK_LIMITS
  });

  it('an evaluation past its deadline starts no further IPFS fetch', async () => {
    const client = { fetchFromIPFS: jest.fn(async () => Buffer.from('bytes')) };
    installCidFetchCache(client, { ttlMs: 0, persistMs: 0 });
    await expect(runWithRequestContext({ runTag: '[t]', deadlineAt: Date.now() + 60000 }, () => client.fetchFromIPFS(cidFor('a')))).resolves.toEqual(Buffer.from('bytes'));
    const late = await runWithRequestContext({ runTag: '[t]', deadlineAt: Date.now() - 1 }, () => client.fetchFromIPFS(cidFor('b'))).then(() => null, (e) => e);
    expect(late.code).toBe('EVALUATION_DEADLINE');
    await expect(client.fetchFromIPFS(cidFor('c'))).resolves.toEqual(Buffer.from('bytes'));       // no request context: no deadline
  });
});

describe('3. a claim member is sized before it is read, and a patch is recognised without copying it', () => {
  it('readMember does not read a member over maxBytes', async () => {
    fs.writeFileSync(path.join(temp, 'poc.patch'), Buffer.alloc(5000, 0x0a));
    expect(await readMember(temp, 'poc.patch', { maxBytes: 4999 })).toEqual({ status: 'oversize', size: 5000 });
    expect((await readMember(temp, 'poc.patch', { maxBytes: 5000 })).status).toBe('ok');
    expect((await readMember(temp, 'poc.patch')).status).toBe('ok');
  });

  it('looksLikePatch: the same answers as before', () => {
    const yes = ['diff --git a/x b/x\n', 'junk\ndiff --git a/x b/x\nmore', '--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n', 'x\r\n--- a\r\n+++ b\r\n@@ -1 +1 @@\r\n'];
    const no = ['', 'plain text', ' diff --git a b\n', 'diff --git onlyone\n', '--- a\n+++ b\n', '--- a\nx\n+++ b\n@@ \n', 'xdiff --git a b', 'diff --git a b\0'];
    for (const text of yes) expect(looksLikePatch(Buffer.from(text, 'latin1'))).toBe(true);
    for (const text of no) expect(looksLikePatch(Buffer.from(text, 'latin1'))).toBe(false);
    expect(looksLikePatch(null)).toBe(false);
  });

  it('64 MiB of newlines is answered in place (it aborted the process under a 512 MiB heap)', () => {
    const before = process.memoryUsage().heapUsed;
    const member = Buffer.alloc(64 * MIB, 0x0a);
    const started = Date.now();
    expect(looksLikePatch(member)).toBe(false);
    expect(Date.now() - started).toBeLessThan(5000);
    expect(process.memoryUsage().heapUsed - before).toBeLessThan(32 * MIB);
  });
});
