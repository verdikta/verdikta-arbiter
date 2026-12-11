/**
 * Review 2026-12-09, second round: regressions of that day's first fix round (the adapter extracting
 * archives itself), on the real boundary and the pinned @verdikta/common. Modelled on the reviewer's
 * scratch PoCs (p1.js / p1c.js, p2b.js, p7.js), scaled down.
 *
 *  1  a central-directory record declaring a compressed size of 0xffffffff with no zip64 field made
 *     unzipper copy the rest of the archive for every entry (entries x archive size);
 *  2  a manifest nested thousands of levels deep made JSON.stringify throw at a depth of the host's
 *     own, in the builder of the malformed-submission verdict;
 *  3  an empty directory entry beside a wrapper folder stopped the wrapper from being unwrapped.
 */
const fs = require('fs');
const os = require('os');
const path = require('path');
const zlib = require('zlib');
const { createClient, validator } = require('@verdikta/common');
const cidFor = require('../helpers/cid.cjs');
const { extractEvidenceArchive, assertSafeManifest, isUnsafeEvidenceError } = require('../../utils/evidenceBoundary');
const { CHECKS, validateBCIDArchive, fetchAndTriageArchives, buildMalformedSubmissionVerdict, MalformedArchiveError } = require('../../utils/bcidValidation');
const { DEFAULT_WORK_BUDGET, isWorkBudgetError } = require('../../utils/workBudget');
const { MAX_JSON_DEPTH, jsonDepthExceeds, valueDepthExceeds, safeStringify } = require('../../utils/jsonDepth');
const { jsonObject } = require('../../codeReview/archiveMembers');

const quiet = { info() {}, warn() {}, error() {}, debug() {} };
const { archiveService: commonArchiveService } = createClient({ logging: { level: 'error', console: false } });
// @verdikta/common's own checkout, where it sits beside this repository (the release after the installed one, while one is unpublished)
const beacon2 = (() => {
  try {
    const Service = require(path.resolve(__dirname, '../../../../../common/src/services/archiveService.js'));
    return new Service({ fetchFromIPFS: async () => { throw new Error('not used'); } }, quiet);
  } catch { return null; }
})();

/**
 * A ZIP written by hand. One entry per item: { name, data, deflate?, attr?, central?: { compressedSize?,
 * uncompressedSize?, offset? }, local?: { compressedSize? } }; `pad` bytes go between the entries and
 * the central directory.
 */
function zip(entries, { pad = 0 } = {}) {
  const locals = [];
  const centrals = [];
  let offset = 0;
  for (const e of entries) {
    const name = Buffer.from(e.name);
    const data = e.data || Buffer.alloc(0);
    const body = e.deflate ? zlib.deflateRawSync(data) : data;
    const method = e.deflate ? 8 : 0;
    const c = e.central || {};
    const l = e.local || {};
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0); local.writeUInt16LE(20, 4); local.writeUInt16LE(method, 8);
    local.writeUInt32LE((l.compressedSize === undefined ? body.length : l.compressedSize) >>> 0, 18);
    local.writeUInt32LE(data.length, 22); local.writeUInt16LE(name.length, 26);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0); central.writeUInt16LE(0x031e, 4); central.writeUInt16LE(20, 6); central.writeUInt16LE(method, 10);
    central.writeUInt32LE((c.compressedSize === undefined ? body.length : c.compressedSize) >>> 0, 20);
    central.writeUInt32LE((c.uncompressedSize === undefined ? data.length : c.uncompressedSize) >>> 0, 24);
    central.writeUInt16LE(name.length, 28);
    central.writeUInt32LE((e.attr === undefined ? 0x81a40000 : e.attr) >>> 0, 38);
    central.writeUInt32LE((c.offset === undefined ? offset : c.offset) >>> 0, 42);
    locals.push(local, name, body);
    centrals.push(central, name);
    offset += 30 + name.length + body.length;
  }
  const directory = Buffer.concat(centrals);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0); end.writeUInt16LE(entries.length, 8); end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(directory.length, 12); end.writeUInt32LE(offset + pad, 16);
  return Buffer.concat([...locals, Buffer.alloc(pad, 0x41), directory, end]);
}

const json = (value) => Buffer.from(JSON.stringify(value));
const SUBMISSION_MANIFEST = { version: '1.0', name: 'submittedWork', primary: { filename: 'primary_query.json' } };
const SUBMISSION_PRIMARY = { query: 'This is my submitted work, please evaluate it.' };
const REQUEST_MANIFEST = {
  version: '1.0', primary: { filename: 'primary_query.json' }, bCIDs: { submittedWork: 'The work submitted by a hunter.' },
  juryParameters: { NUMBER_OF_OUTCOMES: 2, ITERATIONS: 1, AI_NODES: [{ AI_PROVIDER: 'OpenAI', AI_MODEL: 'gpt-4o', WEIGHT: 1, NO_COUNTS: 1 }] }
};
const REQUEST_PRIMARY = { query: 'Evaluate the submitted work against the rubric.', outcomes: ['DONT_FUND', 'FUND'], references: [] };
const requesterPackage = () => zip([{ name: 'manifest.json', data: json(REQUEST_MANIFEST) }, { name: 'primary_query.json', data: json(REQUEST_PRIMARY) }]);
const submission = (manifest = json(SUBMISSION_MANIFEST), primary = json(SUBMISSION_PRIMARY)) =>
  zip([{ name: 'manifest.json', data: manifest }, { name: 'primary_query.json', data: primary }]);
const nested = (depth) => '['.repeat(depth) + ']'.repeat(depth);

function listFiles(root, prefix = '') {
  const out = [];
  for (const entry of fs.readdirSync(path.join(root, prefix), { withFileTypes: true })) {
    const relative = path.posix.join(prefix, entry.name);
    if (entry.isDirectory()) out.push(`${relative}/`, ...listFiles(root, relative));
    else out.push(relative);
  }
  return out.sort();
}

describe('review 2026-12-09, second round', () => {
  let temp;
  const P = cidFor('round2-primary');
  const S = cidFor('round2-submission');

  beforeEach(() => { temp = fs.mkdtempSync(path.join(os.tmpdir(), 'evidence-round2-')); });
  afterEach(() => { jest.restoreAllMocks(); fs.rmSync(temp, { recursive: true, force: true }); });

  const triage = (archives) => fetchAndTriageArchives([P, S], temp, {
    archiveService: { getArchive: async (cid) => archives[cid], validateManifest: (dir) => commonArchiveService.validateManifest(dir) },
    validator, logger: quiet
  });
  const refusal = async (archive) => {
    const error = await extractEvidenceArchive({}, archive, 'archive.zip', temp).catch((e) => e);
    expect(isUnsafeEvidenceError(error)).toBe(true);
    expect(error.deterministic).toBe(true);
    expect(fs.readdirSync(temp)).toEqual([]);
    return error.message;
  };

  describe('1: every record must describe bytes the archive holds', () => {
    const tricked = (count, pad) => zip(Array.from({ length: count }, (_, i) => ({
      name: i === 0 ? 'manifest.json' : `f${i}.txt`, data: Buffer.from('{}'), central: { compressedSize: 0xffffffff }
    })), { pad });

    it('the reviewer\'s archive (compressed size 0xffffffff, no zip64 field, in every record) is refused as malformed before any entry is opened', async () => {
      // unfixed, each of the 600 entries copied the 4 MB that follow it: over 4 s on the machine this was written on
      const archive = tricked(600, 4 * 1024 * 1024);
      const unzipper = require('unzipper');
      const realOpen = unzipper.Open.buffer;
      let streams = 0;
      let undefinedSizes = 0;
      jest.spyOn(unzipper.Open, 'buffer').mockImplementation(async (data) => {
        const directory = await realOpen(data);
        for (const entry of directory.files) {
          if (entry.compressedSize === undefined) undefinedSizes += 1; // what unzipper 0.12.3 leaves
          const stream = entry.stream;
          entry.stream = (...args) => { streams += 1; return stream(...args); };
        }
        return directory;
      });
      const started = process.hrtime.bigint();
      const message = await refusal(archive);
      const ms = Number(process.hrtime.bigint() - started) / 1e6;
      expect(message).toMatch(/a ZIP entry cannot be read \(it declares a size or an offset that is not a number\)/);
      expect(undefinedSizes).toBe(600);
      expect(streams).toBe(0);
      expect(ms).toBeLessThan(2000);
    });

    it('as a submission it is the malformed verdict, as the requester\'s package a refusal: never a retry', async () => {
      const result = await triage({ [P]: requesterPackage(), [S]: tricked(20, 4096) });
      expect(result.malformedBCIDs.map((e) => e.check)).toEqual([CHECKS.UNSAFE_EVIDENCE]);
      const asPrimary = await triage({ [P]: tricked(20, 4096), [S]: submission() }).catch((e) => e);
      expect(isUnsafeEvidenceError(asPrimary) && asPrimary.deterministic).toBe(true);
    });

    it.each([
      ['an uncompressed size of 0xffffffff with no zip64 field',
        () => zip([{ name: 'a.txt', data: Buffer.from('{}'), central: { uncompressedSize: 0xffffffff } }]), /not a number/],
      ['a local-header offset of 0xffffffff with no zip64 field',
        () => zip([{ name: 'a.txt', data: Buffer.from('{}'), central: { offset: 0xffffffff } }]), /not a number/],
      ['an offset past the archive',
        () => zip([{ name: 'a.txt', data: Buffer.from('{}'), central: { offset: 100000 } }]), /does not point at a local file header/],
      ['an offset where no local header is',
        () => zip([{ name: 'a.txt', data: Buffer.from('some text that is long enough to point into') , central: { offset: 34 } }]), /does not point at a local file header/],
      ['compressed data that runs past the end of the archive',
        () => zip([{ name: 'a.txt', data: Buffer.from('hello'), central: { compressedSize: 5000 } }]), /runs past the end/],
      ['a compressed size larger than the archive',
        () => zip([{ name: 'a.txt', data: Buffer.from('hello'), central: { compressedSize: 0x7fffffff } }]), /runs past the end/],
      ['0 compressed bytes in the record and 0xffffffff in the local header (unzipper then reads the local header\'s size)',
        () => zip([{ name: 'a.txt', local: { compressedSize: 0xffffffff } }]), /local header declares a size that is not a number/]
    ])('%s is refused as malformed', async (_label, make, message) => {
      expect(await refusal(make())).toMatch(message);
    });

    it('entries that share one compressed run are refused: together they declare more than the archive holds', async () => {
      const big = Buffer.alloc(256 * 1024, 7);
      const archive = zip([{ name: 'a.bin', data: big }, ...Array.from({ length: 200 }, (_, i) => (
        { name: `b${i}.bin`, central: { offset: 0, compressedSize: big.length, uncompressedSize: big.length } }))]);
      const started = process.hrtime.bigint();
      expect(await refusal(archive)).toMatch(/more compressed bytes together than the archive holds/);
      expect(Number(process.hrtime.bigint() - started) / 1e6).toBeLessThan(2000);
    });

    it('ordinary archives pass: stored, deflated, empty files, a directory entry, a large gap before the directory', async () => {
      const archive = zip([
        { name: 'manifest.json', data: json(SUBMISSION_MANIFEST), deflate: true },
        { name: 'primary_query.json', data: json(SUBMISSION_PRIMARY) },
        { name: 'empty.txt' },
        { name: 'docs/', attr: 0x41ed0000 },
        { name: 'docs/zeros.bin', data: Buffer.alloc(100000), deflate: true }
      ], { pad: 64 * 1024 });
      const root = await extractEvidenceArchive({}, archive, 'archive.zip', temp);
      expect(listFiles(root)).toEqual(['docs/', 'docs/zeros.bin', 'empty.txt', 'manifest.json', 'primary_query.json']);
      expect(fs.statSync(path.join(root, 'docs/zeros.bin')).size).toBe(100000);
      expect(JSON.parse(fs.readFileSync(path.join(root, 'manifest.json'), 'utf8'))).toEqual(SUBMISSION_MANIFEST);
    });

    it('each entry is inflated once, to disk, against the cap; what was written is removed when the cap is passed', async () => {
      const first = { name: 'a.bin', data: Buffer.alloc(300 * 1024, 1), deflate: true };
      const lying = { name: 'b.bin', data: Buffer.alloc(900 * 1024, 2), deflate: true, central: { uncompressedSize: 1 } };
      const streams = [];
      const unzipper = require('unzipper');
      const realOpen = unzipper.Open.buffer;
      jest.spyOn(unzipper.Open, 'buffer').mockImplementation(async (data) => {
        const directory = await realOpen(data);
        for (const entry of directory.files) {
          const stream = entry.stream;
          entry.stream = (...args) => { streams.push(entry.path); return stream(...args); };
        }
        return directory;
      });
      const budget = { ...DEFAULT_WORK_BUDGET, maxExtractedBytes: 1024 * 1024 };
      const ok = await extractEvidenceArchive({}, zip([first, { name: 'c.txt', data: Buffer.from('c') }]), 'fits.zip', temp, budget);
      expect(streams).toEqual(['a.bin', 'c.txt']); // once each
      expect(listFiles(ok)).toEqual(['a.bin', 'c.txt']);
      const error = await extractEvidenceArchive({}, zip([first, lying]), 'over.zip', temp, budget).catch((e) => e);
      expect(isWorkBudgetError(error)).toBe(true);
      expect(error.message).toMatch(/inflates to more than 1048576 bytes/);
      expect(fs.readdirSync(temp)).toEqual(['fits']);
    });

    it('a corrupt entry is still the archive\'s fault, and a disk failure still the disk\'s; neither leaves files behind', async () => {
      const corrupt = zip([{ name: 'ok.txt', data: Buffer.from('fine') }, { name: 'bad.bin', data: Buffer.alloc(5000, 3), deflate: true }]);
      corrupt.fill(0xff, 30 + 'ok.txt'.length + 4 + 30 + 'bad.bin'.length, 30 + 'ok.txt'.length + 4 + 30 + 'bad.bin'.length + 8);
      expect(await refusal(corrupt)).toMatch(/a ZIP entry cannot be read \(Z_/);
      fs.writeFileSync(path.join(temp, 'blocked'), 'a file where the folder would go');
      const disk = await extractEvidenceArchive({}, submission(), 'blocked.zip', temp).catch((e) => e);
      expect(isUnsafeEvidenceError(disk) || isWorkBudgetError(disk)).toBe(false);
      expect(['EEXIST', 'ENOTDIR']).toContain(disk.code);
    });
  });

  describe('3: a directory exists when a file is in it', () => {
    const wrapped = [
      { name: 'work/manifest.json', data: json(SUBMISSION_MANIFEST) },
      { name: 'work/primary_query.json', data: json(SUBMISSION_PRIMARY) }
    ];
    const dir = (name) => ({ name, attr: 0x41ed0000 });

    it('the reviewer\'s archive: a wrapper folder beside an empty top-level directory is read from the wrapper, and is a valid submission', async () => {
      const archive = zip([...wrapped, dir('notes/')]);
      const root = await extractEvidenceArchive({}, archive, 'archive.zip', temp);
      expect(path.relative(temp, root)).toBe(path.join('archive', 'work'));
      expect(fs.existsSync(path.join(temp, 'archive', 'notes'))).toBe(false);
      await expect(validateBCIDArchive(root, { cid: S, expectedName: 'submittedWork', validator })).resolves.toBeTruthy();
      const result = await triage({ [P]: requesterPackage(), [S]: archive });
      expect(result.malformedBCIDs).toEqual([]);
    });

    const shapes = {
      'a wrapper folder': [...wrapped],
      'a wrapper folder and an empty sibling directory': [...wrapped, dir('notes/')],
      'a wrapper folder named by its own entry first': [dir('work/'), ...wrapped],
      'duplicate names (the last one is kept)': [{ name: 'manifest.json', data: Buffer.from('first, and longer') }, { name: 'manifest.json', data: json(SUBMISSION_MANIFEST) },
        { name: 'primary_query.json', data: json(SUBMISSION_PRIMARY) }],
      'nested empty directories': [{ name: 'manifest.json', data: json(SUBMISSION_MANIFEST) }, dir('a/'), dir('a/b/'), dir('a/b/c/'), { name: 'd/e/f.txt', data: Buffer.from('f') }],
      'a wrapper, nested empty directories and macOS metadata': [...wrapped, dir('work/empty/'), dir('other/deep/'), { name: '__MACOSX/._work', data: Buffer.from('x') }, { name: '.DS_Store', data: Buffer.from('y') }],
      'no wrapper: two folders with files': [{ name: 'one/manifest.json', data: json(SUBMISSION_MANIFEST) }, { name: 'two/readme.txt', data: Buffer.from('r') }]
    };
    const extractors = [['@verdikta/common (installed)', commonArchiveService],
      ...(beacon2 ? [['@verdikta/common (checkout)', beacon2]] : [])];

    it.each(Object.keys(shapes))('%s: the same root and the same files as common\'s extractArchive', async (shape) => {
      const archive = zip(shapes[shape]);
      const own = await extractEvidenceArchive({}, archive, 'archive.zip', temp);
      for (const [label, service] of extractors) {
        const other = fs.mkdtempSync(path.join(os.tmpdir(), 'evidence-round2-common-'));
        try {
          const theirs = await service.extractArchive(archive, 'archive.zip', other);
          expect([label, path.relative(other, theirs)]).toEqual([label, path.relative(temp, own)]);
          expect([label, listFiles(path.join(other, 'archive'))]).toEqual([label, listFiles(path.join(temp, 'archive'))]);
          for (const file of listFiles(own).filter((name) => !name.endsWith('/'))) {
            expect(fs.readFileSync(path.join(theirs, file)).equals(fs.readFileSync(path.join(own, file)))).toBe(true);
          }
        } finally {
          fs.rmSync(other, { recursive: true, force: true });
        }
      }
    });

    it('a directory entry still cannot share its name with a file', async () => {
      expect(await refusal(zip([{ name: 'notes', data: Buffer.from('a file') }, dir('notes/')]))).toMatch(/both a file and a directory/);
    });
  });

  describe('2: JSON nesting is bounded on the text, before anything parses it', () => {
    it('the scan: exact for JSON, blind to brackets inside strings, linear, and never recursive', () => {
      expect(MAX_JSON_DEPTH).toBe(32);
      expect(jsonDepthExceeds(nested(32))).toBe(false);
      expect(jsonDepthExceeds(nested(33))).toBe(true);
      expect(jsonDepthExceeds('{"a":'.repeat(32) + '1' + '}'.repeat(32))).toBe(false);
      expect(jsonDepthExceeds('{"a":'.repeat(33) + '1' + '}'.repeat(33))).toBe(true);
      expect(jsonDepthExceeds(JSON.stringify({ text: '['.repeat(500), quoted: '\\"[[[[\\\\', list: ['{'.repeat(100)] }))).toBe(false);
      expect(jsonDepthExceeds(JSON.stringify(Array.from({ length: 5000 }, () => [[1]])))).toBe(false); // wide is not deep
      expect(jsonDepthExceeds('"an unclosed string [[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[')).toBe(false);
      expect(jsonDepthExceeds(']]]]' + nested(32))).toBe(false);
      const started = process.hrtime.bigint();
      expect(jsonDepthExceeds(`${'[]'.repeat(250000)}${'['.repeat(40)}`)).toBe(true);
      expect(jsonDepthExceeds('['.repeat(512 * 1024))).toBe(true);
      expect(Number(process.hrtime.bigint() - started) / 1e6).toBeLessThan(500);
    });

    it.each([33, 4000, 100000])('a submitted manifest.json nested %i deep is the malformed verdict, and is never parsed', async (depth) => {
      const parse = jest.spyOn(JSON, 'parse');
      const root = await extractEvidenceArchive({}, submission(Buffer.from(nested(depth))), 'archive.zip', temp);
      const error = await validateBCIDArchive(root, { cid: S, expectedName: 'submittedWork', validator }).catch((e) => e);
      expect(parse).not.toHaveBeenCalled();
      parse.mockRestore();
      expect(error).toBeInstanceOf(MalformedArchiveError);
      expect(error.check).toBe(CHECKS.OVER_WORK_LIMITS);
      expect(error.reason).toMatch(/manifest\.json nests arrays and objects more than 32 deep/);
      expect(error.manifest).toBeNull();
      const verdict = buildMalformedSubmissionVerdict({ outcomes: ['DONT_FUND', 'FUND'] }, [error]);
      expect(verdict.scores.map((s) => s.score)).toEqual([1000000, 0]);
    });

    it('the reviewer\'s depths near the stringify limit (4000, 4150, 4300) all give the one verdict', async () => {
      const verdicts = [];
      for (const depth of [4000, 4150, 4300]) {
        const dir = fs.mkdtempSync(path.join(temp, 'd-'));
        fs.writeFileSync(path.join(dir, 'manifest.json'), nested(depth));
        const error = await validateBCIDArchive(dir, { cid: S, expectedName: 'submittedWork', validator }).catch((e) => e);
        verdicts.push(JSON.stringify(buildMalformedSubmissionVerdict({ outcomes: ['DONT_FUND', 'FUND'] }, [error])));
      }
      expect(new Set(verdicts).size).toBe(1);
    });

    it('a submission whose valid manifest carries a deep extra key, and one whose primary file is deep: the same verdict', async () => {
      const manifest = Buffer.from(`{"version":"1.0","name":"submittedWork","primary":{"filename":"primary_query.json"},"x":${nested(2000)}}`);
      const primary = Buffer.from(`{"query":"This is my submitted work, please evaluate it.","x":${nested(2000)}}`);
      const result = await triage({ [P]: requesterPackage(), [S]: submission(manifest) });
      expect(result.malformedBCIDs.map((e) => [e.check, e.reason])).toEqual([[CHECKS.OVER_WORK_LIMITS, expect.stringMatching(/manifest\.json nests/)]]);
      const second = await triage({ [P]: requesterPackage(), [S]: submission(undefined, primary) });
      expect(second.malformedBCIDs.map((e) => [e.check, e.reason])).toEqual([[CHECKS.OVER_WORK_LIMITS, expect.stringMatching(/the primary file nests/)]]);
    });

    it('the requester\'s package is refused (an error, no verdict) BEFORE common\'s parser can print it; 32 deep passes', async () => {
      const dir = fs.mkdtempSync(path.join(temp, 'p-'));
      const write = (depth) => fs.writeFileSync(path.join(dir, 'manifest.json'), `{"version":"1.0","primary":{"filename":"primary_query.json"},"x":${nested(depth)}}`);
      fs.writeFileSync(path.join(dir, 'primary_query.json'), JSON.stringify(REQUEST_PRIMARY));
      write(2000);
      const error = await assertSafeManifest(dir, {}).catch((e) => e);
      expect(isWorkBudgetError(error)).toBe(true);
      expect(error.message).toMatch(/manifest\.json nests arrays and objects more than 32 deep/);
      write(31); // 32 with the manifest's own object
      await expect(assertSafeManifest(dir, {})).resolves.toBeUndefined();
      write(32);
      await expect(assertSafeManifest(dir, {})).rejects.toThrow(/more than 32 deep/);
      fs.writeFileSync(path.join(dir, 'manifest.json'), JSON.stringify({ version: '1.0', primary: { filename: 'primary_query.json' } }));
      fs.writeFileSync(path.join(dir, 'primary_query.json'), `{"query":"Evaluate the submitted work.","x":${nested(2000)}}`);
      await expect(assertSafeManifest(dir, {})).rejects.toThrow(/the primary file nests arrays and objects more than 32 deep/);
    });

    it('a claim\'s JSON member is held to the same depth, as its own problem and not as the engine\'s parse error', () => {
      expect(jsonObject(Buffer.from(`{"a":${nested(31)}}`))).toHaveProperty('value');
      expect(jsonObject(Buffer.from(`{"a":${nested(32)}}`))).toEqual({ problem: 'nests arrays and objects more than 32 deep' });
      expect(jsonObject(Buffer.from(`{"a":${nested(200000)}}`))).toEqual({ problem: 'nests arrays and objects more than 32 deep' });
    });

    it('the verdict builder cannot throw, whatever it is handed', () => {
      let deep = [];
      for (let i = 0; i < 200000; i++) deep = [deep]; // JSON.stringify(deep) throws RangeError on every host
      expect(() => JSON.stringify(deep)).toThrow(RangeError);
      const cyclic = { name: 'x' }; cyclic.self = cyclic;
      const hostile = [
        Object.assign(new MalformedArchiveError({ cid: S, expectedName: 'submittedWork', check: CHECKS.MANIFEST_SCHEMA, reason: 'r' }), { manifest: deep }),
        Object.assign(new MalformedArchiveError({ cid: S, expectedName: 'submittedWork', check: CHECKS.MANIFEST_SCHEMA, reason: 'r' }), { manifest: cyclic }),
        Object.assign(new MalformedArchiveError({ cid: S, expectedName: 'submittedWork', check: CHECKS.MANIFEST_SCHEMA, reason: 'r' }), { manifest: { n: 10n } }),
        { cid: deep, expectedName: deep, check: deep, reason: deep, manifest: { ok: true } }
      ];
      const verdict = buildMalformedSubmissionVerdict({ outcomes: [deep, 'FUND'] }, hostile);
      expect(verdict.scores.map((s) => s.score)).toEqual([1000000, 0]);
      expect(verdict.justification).toContain('manifest.json found: [not shown: nested more than 64 deep]');
      expect(verdict.justification).toContain('manifest.json found: [not shown: it cannot be written as JSON]');
      expect(verdict.justification).toContain('manifest.json found: {"ok":true}');
      expect(verdict.justification.length).toBeLessThan(20000);
      // and an ordinary manifest is written as before
      const plain = buildMalformedSubmissionVerdict({ outcomes: ['DONT_FUND', 'FUND'] },
        [new MalformedArchiveError({ cid: S, expectedName: 'submittedWork', check: CHECKS.PRIMARY_MISSING, reason: 'no primary', manifest: { files: ['a.md'] } })]);
      expect(plain.justification).toContain('manifest.json found: {"files":["a.md"]}');
      expect(plain.justification).toContain('Verdict: DONT_FUND (deterministic, not an AI judgement).');
    });

    it('safeStringify and valueDepthExceeds walk without the stack', () => {
      let deep = {};
      for (let i = 0; i < 300000; i++) deep = { deep };
      expect(valueDepthExceeds(deep, 64)).toBe(true);
      expect(valueDepthExceeds(JSON.parse(nested(64)), 64)).toBe(false);
      expect(valueDepthExceeds(JSON.parse(nested(65)), 64)).toBe(true);
      expect(valueDepthExceeds('text', 0)).toBe(false);
      expect(safeStringify(deep)).toBe('[not shown: nested more than 64 deep]');
      expect(safeStringify({ a: [1, 'two'] })).toBe('{"a":[1,"two"]}');
      expect(safeStringify(undefined)).toBe('undefined');
      expect(safeStringify({ toJSON() { throw new Error('no'); } })).toBe('[not shown: it cannot be written as JSON]');
    });
  });
});
