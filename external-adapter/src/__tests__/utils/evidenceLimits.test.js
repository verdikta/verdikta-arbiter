/**
 * Review 2026-12-09, on the real boundary, validator and parser of the pinned @verdikta/common:
 *
 *  H2  a small submitted archive whose primary file (or manifest.json) is huge passed every check,
 *      and the adapter and common then read, parsed, printed and sent the whole of it. The two
 *      files are sized before they are read, `references` and `outcomes` are bounded, and the
 *      prompt has a ceiling.
 *  M7  extraction failures that are properties of the archive's bytes (a declared entry count its
 *      bytes cannot hold, a name no file system takes, a path that is both a file and a directory,
 *      a directory where a download would be written) were plain errors: no arbiter committed.
 *      For a submitted archive they are the malformed-submission verdict, for the requester's an
 *      error.
 *  M8  the adapter writes the entries it inspected; common's extractor (another unzipper) is not
 *      asked to read the archive again.
 *
 * Modelled on the reviewers' scratch PoCs (poc_bigprimary2.js, poc_refs.js, poc_zip.js), scaled down.
 */
const fs = require('fs');
const os = require('os');
const path = require('path');
const zlib = require('zlib');
const { createClient, validator } = require('@verdikta/common');
const cidFor = require('../helpers/cid.cjs');
const {
  assertSafeManifest, assertZipRecordCount, extractEvidenceArchive, isUnsafeEvidenceError,
  MAX_ENTRY_NAME_BYTES, MAX_ENTRY_PATH_BYTES
} = require('../../utils/evidenceBoundary');
const { CHECKS, validateBCIDArchive, fetchAndTriageArchives } = require('../../utils/bcidValidation');
const {
  DEFAULT_WORK_BUDGET, isWorkBudgetError, assertPrimaryContentBudget, assertPromptBudget
} = require('../../utils/workBudget');

const { archiveService: commonArchiveService, manifestParser } = createClient({ logging: { level: 'error', console: false } });
const quiet = { info() {}, warn() {}, error() {}, debug() {} };

function crc32(buffer) {
  let crc = ~0;
  for (let n = 0; n < buffer.length; n++) {
    let c = (crc ^ buffer[n]) & 0xff;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    crc = (crc >>> 8) ^ c;
  }
  return (~crc) >>> 0;
}

/**
 * A ZIP written by hand, so that names and structures a ZIP library would refuse can be made.
 * @param {Array<[string, Buffer, object?]>} files  name, data, { stored, corrupt, attr }
 * @param {{ zip64?: boolean }} [options] zip64: a zip64 end record and locator, and an end record asking for them
 */
function zip(files, { zip64 = false } = {}) {
  const locals = [];
  const centrals = [];
  let offset = 0;
  for (const [name, data, flags = {}] of files) {
    const n = Buffer.from(name);
    let body = flags.stored ? data : zlib.deflateRawSync(data, { level: 9 });
    if (flags.corrupt) body = Buffer.from(body).fill(0xff, 0, Math.min(8, body.length));
    const method = flags.stored ? 0 : 8;
    const crc = crc32(data);
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0); local.writeUInt16LE(20, 4); local.writeUInt16LE(method, 8);
    local.writeUInt32LE(crc, 14); local.writeUInt32LE(body.length, 18); local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(n.length, 26);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0); central.writeUInt16LE(20, 4); central.writeUInt16LE(20, 6);
    central.writeUInt16LE(method, 10); central.writeUInt32LE(crc, 16); central.writeUInt32LE(body.length, 20);
    central.writeUInt32LE(data.length, 24); central.writeUInt16LE(n.length, 28);
    central.writeUInt32LE((flags.attr === undefined ? 0x81a40000 : flags.attr) >>> 0, 38);
    central.writeUInt32LE(offset, 42);
    locals.push(local, n, body);
    centrals.push(central, n);
    offset += 30 + n.length + body.length;
  }
  const directory = Buffer.concat(centrals);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  if (!zip64) {
    end.writeUInt16LE(files.length, 8); end.writeUInt16LE(files.length, 10);
    end.writeUInt32LE(directory.length, 12); end.writeUInt32LE(offset, 16);
    return Buffer.concat([...locals, directory, end]);
  }
  const record = Buffer.alloc(56);
  record.writeUInt32LE(0x06064b50, 0); record.writeBigUInt64LE(44n, 4); record.writeUInt16LE(45, 12); record.writeUInt16LE(45, 14);
  record.writeBigUInt64LE(BigInt(files.length), 24); record.writeBigUInt64LE(BigInt(files.length), 32);
  record.writeBigUInt64LE(BigInt(directory.length), 40); record.writeBigUInt64LE(BigInt(offset), 48);
  const locator = Buffer.alloc(20);
  locator.writeUInt32LE(0x07064b50, 0); locator.writeBigUInt64LE(BigInt(offset + directory.length), 8); locator.writeUInt32LE(1, 16);
  end.writeUInt16LE(0xffff, 8); end.writeUInt16LE(0xffff, 10); end.writeUInt32LE(0xffffffff, 12); end.writeUInt32LE(0xffffffff, 16);
  return Buffer.concat([...locals, directory, record, locator, end]);
}

const json = (value) => Buffer.from(JSON.stringify(value));
const SUBMISSION_MANIFEST = { version: '1.0', name: 'submittedWork', primary: { filename: 'primary_query.json' } };
const REQUEST_MANIFEST = {
  version: '1.0', primary: { filename: 'primary_query.json' }, bCIDs: { submittedWork: 'The work submitted by a hunter.' },
  juryParameters: { NUMBER_OF_OUTCOMES: 2, ITERATIONS: 1, AI_NODES: [{ AI_PROVIDER: 'OpenAI', AI_MODEL: 'gpt-4o', WEIGHT: 1, NO_COUNTS: 1 }] }
};
const REQUEST_PRIMARY = { query: 'Evaluate the submitted work against the rubric.', outcomes: ['DONT_FUND', 'FUND'], references: [] };
const submission = (primary, manifest = SUBMISSION_MANIFEST, extra = []) =>
  zip([['manifest.json', json(manifest)], ['primary_query.json', Buffer.isBuffer(primary) ? primary : json(primary)], ...extra]);
const requesterPackage = (primary = REQUEST_PRIMARY, manifest = REQUEST_MANIFEST) =>
  zip([['manifest.json', json(manifest)], ['primary_query.json', Buffer.isBuffer(primary) ? primary : json(primary)]]);

describe('review 2026-12-09: sizes, counts and structures decided before anything is read whole', () => {
  let temp;
  let commonExtract;
  const P = cidFor('limits-primary');
  const S = cidFor('limits-submission');

  beforeEach(() => {
    temp = fs.mkdtempSync(path.join(os.tmpdir(), 'evidence-limits-'));
    commonExtract = jest.spyOn(commonArchiveService, 'extractArchive');
  });
  afterEach(() => {
    jest.restoreAllMocks();
    fs.rmSync(temp, { recursive: true, force: true });
  });

  /** The triage of [requester package, submission], with the real common service and validator. */
  function triage(blobs, extra = {}) {
    const service = {
      getArchive: async (cid) => blobs[cid],
      extractArchive: commonArchiveService.extractArchive.bind(commonArchiveService),
      validateManifest: commonArchiveService.validateManifest.bind(commonArchiveService)
    };
    return fetchAndTriageArchives([P, S], temp, { archiveService: service, validator, logger: quiet, runTag: '[t]', ...extra });
  }

  /** Every string a spied reader returned or a spied printer was given, by length. */
  function longest(spy, pick) {
    let max = 0;
    for (const item of pick(spy)) {
      for (const value of Array.isArray(item) ? item : [item]) {
        if (typeof value === 'string' || Buffer.isBuffer(value)) max = Math.max(max, value.length);
      }
    }
    return max;
  }

  describe('H2: a huge primary file or manifest in a small archive', () => {
    // poc_bigprimary2.js at 2 MiB instead of 16: megabyte references around an ordinary query
    const megabyte = 'Ā' + 'A'.repeat(1024 * 1024 - 2);
    const bigPrimary = json({ query: 'An ordinary summary of the submitted work.', references: [megabyte, megabyte] });

    it('a submission: the malformed verdict, with the file never read, parsed or printed', async () => {
      const archive = submission(bigPrimary);
      expect(archive.length).toBeLessThan(32 * 1024);       // a few KB on IPFS
      expect(bigPrimary.length).toBeGreaterThan(2 * 1024 * 1024);

      const read = jest.spyOn(fs, 'readFileSync');
      const parse = jest.spyOn(JSON, 'parse');
      const printed = jest.spyOn(console, 'log').mockImplementation(() => {});
      const result = await triage({ [P]: requesterPackage(), [S]: archive });

      expect(result.malformedBCIDs).toHaveLength(1);
      expect(result.malformedBCIDs[0].check).toBe(CHECKS.OVER_WORK_LIMITS);
      expect(result.malformedBCIDs[0].reason).toMatch(/the primary file is \d+ bytes \(at most 524288\)/);
      expect(result.malformedBCIDs[0].reason.length).toBeLessThan(700);
      // nothing of that size went through a whole-file read, a JSON.parse or a console.log
      expect(longest(read, (spy) => spy.mock.results.map((r) => r.value))).toBeLessThanOrEqual(DEFAULT_WORK_BUDGET.maxPrimaryFileBytes);
      expect(longest(parse, (spy) => spy.mock.calls.map((c) => c[0]))).toBeLessThanOrEqual(DEFAULT_WORK_BUDGET.maxPrimaryFileBytes);
      expect(longest(printed, (spy) => spy.mock.calls)).toBeLessThanOrEqual(DEFAULT_WORK_BUDGET.maxPrimaryFileBytes);
    });

    it('the requester\'s package: an error (a 400, no verdict), also before the file is read', async () => {
      const read = jest.spyOn(fs, 'readFileSync');
      const error = await triage({ [P]: requesterPackage(bigPrimary), [S]: submission({ query: 'The submitted work, in full.' }) }).catch((e) => e);
      expect(isWorkBudgetError(error)).toBe(true);
      expect(error.statusCode).toBe(400);
      expect(error.message).toMatch(/the primary file is \d+ bytes/);
      expect(longest(read, (spy) => spy.mock.results.map((r) => r.value))).toBeLessThanOrEqual(DEFAULT_WORK_BUDGET.maxPrimaryFileBytes);
    });

    it('a single-CID archive is held to the same sizes (assertSafeManifest)', async () => {
      const root = await extractEvidenceArchive({}, requesterPackage(bigPrimary), 'archive.zip', temp);
      const error = await assertSafeManifest(root).catch((e) => e);
      expect(isWorkBudgetError(error)).toBe(true);
    });

    it('manifest.json over its size: the same two answers', async () => {
      const fat = { ...SUBMISSION_MANIFEST, note: 'x'.repeat(DEFAULT_WORK_BUDGET.maxManifestBytes) };
      const parse = jest.spyOn(JSON, 'parse');
      const result = await triage({ [P]: requesterPackage(), [S]: submission({ query: 'The submitted work, in full.' }, fat) });
      expect(result.malformedBCIDs.map((e) => e.check)).toEqual([CHECKS.OVER_WORK_LIMITS]);
      expect(result.malformedBCIDs[0].reason).toMatch(/manifest\.json is \d+ bytes \(at most 524288\)/);
      expect(result.malformedBCIDs[0].manifest).toBeNull(); // it was never parsed
      expect(longest(parse, (spy) => spy.mock.calls.map((c) => c[0]))).toBeLessThan(DEFAULT_WORK_BUDGET.maxManifestBytes);

      const error = await triage({
        [P]: requesterPackage(REQUEST_PRIMARY, { ...REQUEST_MANIFEST, note: 'x'.repeat(DEFAULT_WORK_BUDGET.maxManifestBytes) }),
        [S]: submission({ query: 'The submitted work, in full.' })
      }).catch((e) => e);
      expect(isWorkBudgetError(error)).toBe(true);
    });

    it('files at the limits pass: queries of 32,000 and 10,000 characters, references of as much again together, outcomes of 200', async () => {
      const full = {
        query: 'q'.repeat(32000),
        references: Array.from({ length: DEFAULT_WORK_BUDGET.maxReferences }, () => 'r'.repeat(DEFAULT_WORK_BUDGET.maxReferenceChars)),
        outcomes: ['a'.repeat(DEFAULT_WORK_BUDGET.maxOutcomeChars), 'b'.repeat(DEFAULT_WORK_BUDGET.maxOutcomeChars)]
      };
      expect(json(full).length).toBeLessThan(DEFAULT_WORK_BUDGET.maxPrimaryFileBytes);
      // 64 x 500 = 32,000: the requester's references together, at their limit. A submission's is 10,000.
      const work = { query: 'w'.repeat(10000), references: Array.from({ length: 20 }, () => 'r'.repeat(500)) };
      const result = await triage({ [P]: requesterPackage(full), [S]: submission(work) });
      expect(result.malformedBCIDs).toEqual([]);
    });

    // The values @verdikta/common 1.10.0-beacon.2 chose (its src/utils/limits.js): the two must draw one line.
    it('the defaults are common\'s: 512 KiB files, 64 x 500 references, outcomes of 200, a prompt of 1,000,000', () => {
      expect(DEFAULT_WORK_BUDGET).toMatchObject({
        maxManifestBytes: 512 * 1024, maxPrimaryFileBytes: 512 * 1024,
        maxReferences: 64, maxReferenceChars: 500, maxOutcomeChars: 200, maxPromptChars: 1000000,
        maxArchiveEntries: 2000, maxExtractedBytes: 256 * 1024 * 1024
      });
      expect(require('../../utils/workBudget').REFERENCES_TOTAL_CHARS).toEqual({ primary: 32000, bCID: 10000 });
      expect(require('../../utils/evidenceBoundary')).toMatchObject({ MAX_ENTRY_NAME_BYTES: 255, MAX_ENTRY_PATH_BYTES: 1024 });
    });

    it('the references together have the budget of the role\'s query: 10,000 for a submission, 32,000 for the requester', async () => {
      const references = (total) => Array.from({ length: Math.ceil(total / 500) }, (_, i) => 'r'.repeat(Math.min(500, total - i * 500)));
      const over = await triage({ [P]: requesterPackage(), [S]: submission({ query: 'Here is my submitted work, please evaluate.', references: references(10001) }) });
      expect(over.malformedBCIDs.map((e) => e.check)).toEqual([CHECKS.OVER_WORK_LIMITS]);
      expect(over.malformedBCIDs[0].reason).toMatch(/references in the primary file are 10001 characters together \(at most 10000\)/);
      // the same references are within the requester's budget
      const ok = await triage({ [P]: requesterPackage({ ...REQUEST_PRIMARY, references: references(10001) }), [S]: submission({ query: 'The submitted work, in full.' }) });
      expect(ok.malformedBCIDs).toEqual([]);
      expect(() => assertPrimaryContentBudget({ references: references(32000) }, DEFAULT_WORK_BUDGET, 'primary')).not.toThrow();
      expect(() => assertPrimaryContentBudget({ references: references(32000) })).toThrow(/at most 10000/);
    });

    it('a primary file named by hash is sized through the fetcher before common downloads it', async () => {
      const H = cidFor('limits-hash-primary');
      const manifest = { ...SUBMISSION_MANIFEST, primary: { hash: H } };
      const archive = zip([['manifest.json', json(manifest)]]);
      const fetchFromIPFS = jest.fn(async () => bigPrimary);
      const result = await triage({ [P]: requesterPackage(), [S]: archive }, { fetchFromIPFS });
      expect(fetchFromIPFS).toHaveBeenCalledWith(H);
      expect(result.malformedBCIDs.map((e) => e.check)).toEqual([CHECKS.OVER_WORK_LIMITS]);

      // a fetch that fails is not a property of the archive: it stays an error
      const offline = Object.assign(new Error('gateway timeout'), { code: 'ETIMEDOUT' });
      await expect(triage({ [P]: requesterPackage(), [S]: archive }, { fetchFromIPFS: async () => { throw offline; } }))
        .rejects.toBe(offline);
    });
  });

  describe('H2: references and outcomes (poc_refs.js)', () => {
    const filler = 'lorem ipsum dolor sit amet '.repeat(40);
    const manyReferences = Array.from({ length: 600 }, (_, i) => `ref ${i}`);
    const longReference = [`ref 0: ${filler}`];

    // Under @verdikta/common 1.10.0-beacon.1 its schema accepted all three, which is why the adapter bounds them
    // itself; from beacon.2 common draws the same lines (its src/utils/limits.js), as a malformed archive.
    it.each([
      ['600 references', () => ({ references: manyReferences }), /"references" must contain less than or equal to 64 items/],
      ['one reference of 1,087 characters', () => ({ references: longReference }), /"references\[0\]" length must be less than or equal to 500 characters/],
      ['a primary file over 512 KiB', () => ({ references: Array.from({ length: 600 }, (_, i) => `ref ${i}: ${filler}`) }), /the primary file is \d+ bytes; the limit is 524288/]
    ])('common\'s own schema refuses %s too, with the adapter\'s limits', async (_label, more, message) => {
      const text = JSON.stringify({ query: 'Here is my submitted work, please evaluate.', ...more() });
      const refused = await validator.validatePrimaryFile(text, { archiveRole: 'bCID' }).catch((e) => e);
      expect(refused).toBeInstanceOf(Error);
      expect(refused.name).toBe('MalformedArchiveError');
      expect(refused.message).toMatch(message);
    });

    it.each([
      ['more references than the limit', { references: manyReferences }, /lists 600 references \(at most 64\)/],
      ['a reference longer than the limit', { references: longReference }, /a reference in the primary file is \d+ characters \(at most 500\)/],
      ['an outcome longer than the limit', { outcomes: ['DONT_FUND', 'F'.repeat(201)] }, /an outcome in the primary file is 201 characters \(at most 200\)/]
    ])('%s: a submission is malformed, a requester package is refused', async (_name, fields, message) => {
      const result = await triage({ [P]: requesterPackage(), [S]: submission({ query: 'Here is my submitted work, please evaluate.', ...fields }) });
      expect(result.malformedBCIDs.map((e) => e.check)).toEqual([CHECKS.OVER_WORK_LIMITS]);
      expect(result.malformedBCIDs[0].reason).toMatch(message);

      const error = await triage({ [P]: requesterPackage({ ...REQUEST_PRIMARY, ...fields }), [S]: submission({ query: 'The submitted work, in full.' }) }).catch((e) => e);
      expect(isWorkBudgetError(error)).toBe(true);
      expect(error.message).toMatch(message);
    });

    it('what a submission can add to the prompt is bounded, and the prompt has a ceiling', async () => {
      const work = {
        query: 'w'.repeat(10000),
        references: Array.from({ length: 20 }, () => 'r'.repeat(DEFAULT_WORK_BUDGET.maxReferenceChars))
      };
      expect(() => assertPrimaryContentBudget(work)).not.toThrow();
      jest.spyOn(console, 'log').mockImplementation(() => {});
      const primary = { prompt: 'Evaluate the work.', references: [], outcomes: ['DONT_FUND', 'FUND'], bCIDs: { submittedWork: 'the work' }, models: [], iterations: 1 };
      const combined = await manifestParser.constructCombinedQuery(primary,
        [{ expectedName: 'submittedWork', manifest: { name: 'submittedWork', prompt: work.query, references: work.references } }], '');
      // one submission at every limit is about a tenth of the ceiling
      expect(combined.prompt.length).toBeLessThan(50000);
      expect(() => assertPromptBudget(combined.prompt)).not.toThrow();
      expect(() => assertPromptBudget('p'.repeat(DEFAULT_WORK_BUDGET.maxPromptChars))).not.toThrow();
      let error;
      try { assertPromptBudget('p'.repeat(DEFAULT_WORK_BUDGET.maxPromptChars + 1)); } catch (e) { error = e; }
      expect(isWorkBudgetError(error)).toBe(true);
      expect(error.message).toMatch(/the prompt is 1000001 characters \(at most 1000000\)/);
    });
  });

  describe('M7: deterministic extraction failures are a verdict for a submission, an error for the requester', () => {
    // poc_zip.js: 592 bytes, a zip64 archive of three members, one of which holds a zip64 end-record
    // signature with 1500 in its count field. Under the adapter's old limit (2,000), over common's (bytes / 46).
    function strayCountArchive(manifest = SUBMISSION_MANIFEST, primary = { query: 'An honest-looking submission text.' }) {
      const stray = Buffer.alloc(56);
      stray.writeUInt32LE(0x06064b50, 0);
      stray.writeBigUInt64LE(1500n, 32);
      return zip([['manifest.json', json(manifest), { stored: true }], ['primary_query.json', json(primary), { stored: true }],
        ['notes.bin', stray, { stored: true }]], { zip64: true });
    }

    // @verdikta/common 1.10.0-beacon.1 refused this archive with ARCHIVE_ENTRY_COUNT, a plain Error. beacon.2 reads
    // the end record the archive's own locator names, so the stray one inside notes.bin is data and the archive
    // extracts. The adapter reads every zip64 end-record signature as one (assertZipRecordCount's comment), answers
    // before common is asked, and so gives the same verdict on either release.
    it('the reviewer\'s archive: common extracts it, and the adapter\'s own check answers first with a verdict', async () => {
      const archive = strayCountArchive();
      expect(archive.length).toBeLessThan(1024);
      const common = await commonArchiveService.extractArchive(archive, 'archive_x.zip', temp).catch((e) => e);
      expect(typeof common).toBe('string');
      expect(fs.existsSync(path.join(common, 'notes.bin'))).toBe(true);
      commonExtract.mockClear();

      let own;
      try { assertZipRecordCount(archive, DEFAULT_WORK_BUDGET.maxArchiveEntries); } catch (e) { own = e; }
      expect(isWorkBudgetError(own)).toBe(true);

      const result = await triage({ [P]: requesterPackage(), [S]: archive });
      expect(result.malformedBCIDs.map((e) => e.check)).toEqual([CHECKS.OVER_WORK_LIMITS]);
      expect(result.malformedBCIDs[0].reason).toMatch(/declares 1500 entries, more than its \d+ bytes can hold/);

      const asPrimary = await triage({ [P]: strayCountArchive(REQUEST_MANIFEST, REQUEST_PRIMARY), [S]: submission({ query: 'The submitted work, in full.' }) }).catch((e) => e);
      expect(isWorkBudgetError(asPrimary)).toBe(true);
    });

    it('common\'s ARCHIVE_ENTRY_COUNT, should it ever be the one to answer, is the same verdict and not a transient error', async () => {
      const extraction = require('../../utils/evidenceBoundary')._extraction;
      const realWrite = extraction.write;
      jest.spyOn(extraction, 'write').mockImplementation(async (plan, extractPath) => {
        if (extractPath.includes(S)) {
          throw Object.assign(new Error('Failed to extract archive: it declares 1500 entries, more than its 592 bytes can hold.'), { code: 'ARCHIVE_ENTRY_COUNT' });
        }
        return realWrite(plan, extractPath);
      });
      const result = await triage({ [P]: requesterPackage(), [S]: submission({ query: 'The submitted work, in full.' }) });
      expect(result.malformedBCIDs.map((e) => e.check)).toEqual([CHECKS.OVER_WORK_LIMITS]);
    });

    // @verdikta/common 1.10.0-beacon.2's extractArchive throws its MalformedArchiveError with these codes.
    it.each([
      ['ARCHIVE_ENTRY_COUNT', CHECKS.OVER_WORK_LIMITS],
      ['ARCHIVE_SIZE', CHECKS.OVER_WORK_LIMITS],
      ['ARCHIVE_ENTRY_NAME', CHECKS.UNSAFE_EVIDENCE],
      ['ARCHIVE_ENTRY_TYPE', CHECKS.UNSAFE_EVIDENCE],
      ['ARCHIVE_UNREADABLE', CHECKS.UNSAFE_EVIDENCE]
    ])('common\'s typed archive error %s is the verdict %s for a submission, a refusal for the requester, never transient', async (code, check) => {
      const extraction = require('../../utils/evidenceBoundary')._extraction;
      const realWrite = extraction.write;
      let failFor = S;
      const typed = () => Object.assign(new Error(`Failed to extract archive: ${code}\u0007 ${'x'.repeat(5000)}`), { name: 'MalformedArchiveError', check: code.toLowerCase().replace(/_/g, '-'), code });
      const spy = jest.spyOn(extraction, 'write').mockImplementation(async (plan, extractPath) => {
        if (extractPath.includes(failFor)) throw typed();
        return realWrite(plan, extractPath);
      });
      try {
        const result = await triage({ [P]: requesterPackage(), [S]: submission({ query: 'The submitted work, in full.' }) });
        expect(result.malformedBCIDs.map((e) => e.check)).toEqual([check]);
        expect(result.malformedBCIDs[0].reason.length).toBeLessThan(400);
        expect(result.malformedBCIDs[0].reason).not.toMatch(/[\u0000-\u001f]/);
        failFor = P;
        const asPrimary = await triage({ [P]: requesterPackage(), [S]: submission({ query: 'The submitted work, in full.' }) }).catch((e) => e);
        expect(isWorkBudgetError(asPrimary) || (asPrimary.name === 'UnsafeEvidenceError' && asPrimary.deterministic === true)).toBe(true);
        // an error with no such code (a full disk) stays what it was
        const disk = Object.assign(new Error('ENOSPC: no space left on device'), { code: 'ENOSPC' });
        spy.mockImplementation(async () => { throw disk; });
        await expect(triage({ [P]: requesterPackage(), [S]: submission({ query: 'The submitted work, in full.' }) })).rejects.toBe(disk);
      } finally {
        spy.mockRestore();
      }
    });

    const tooLongName = `${'n'.repeat(MAX_ENTRY_NAME_BYTES + 1)}.txt`;
    const tooLongPath = Array.from({ length: 6 }, () => 'd'.repeat(200)).join('/') + '/f.txt';
    const DOWNLOAD = cidFor('limits-download');
    const cases = [
      ['an entry name of more than 255 bytes', [[tooLongName, Buffer.from('x')]], SUBMISSION_MANIFEST, /path is too long/],
      ['an entry path of more than 1,024 bytes', [[tooLongPath, Buffer.from('x')]], SUBMISSION_MANIFEST, /path is too long/],
      ['a path that is both a file and a directory', [['notes', Buffer.from('a file')], ['notes/more.txt', Buffer.from('inside it')]], SUBMISSION_MANIFEST, /both a file and a directory/],
      ['a file entry named like a directory', [['folder/', Buffer.from('not empty')]], SUBMISSION_MANIFEST, /named like a directory/],
      ['a directory where an attachment would be downloaded', [[`additional_${DOWNLOAD}/x.txt`, Buffer.from('x')]],
        { ...SUBMISSION_MANIFEST, additional: [{ name: 'evidence', type: 'ipfs/cid', hash: DOWNLOAD }] }, /names a directory/],
      ['a directory named as the primary file', [['work/primary.json', Buffer.from('{}')]],
        { ...SUBMISSION_MANIFEST, primary: { filename: 'work' } }, /names a directory/],
      ['an entry whose compressed data is corrupt', [['notes.txt', Buffer.from('some text that deflates. '.repeat(40)), { corrupt: true }]], SUBMISSION_MANIFEST, /cannot be read \(Z_[A-Z_]+\)/]
    ];
    expect(Buffer.byteLength(tooLongPath)).toBeGreaterThan(MAX_ENTRY_PATH_BYTES);

    it.each(cases)('%s', async (_name, extra, manifest, message) => {
      const fetchFromIPFS = jest.fn(async () => { throw new Error('no download may be started'); });
      const archive = submission({ query: 'The submitted work, in full.' }, manifest, extra);
      const result = await triage({ [P]: requesterPackage(), [S]: archive }, { fetchFromIPFS });
      expect(result.malformedBCIDs).toHaveLength(1);
      expect(result.malformedBCIDs[0].check).toBe(CHECKS.UNSAFE_EVIDENCE);
      expect(result.malformedBCIDs[0].reason).toMatch(message);
      expect(fetchFromIPFS).not.toHaveBeenCalled();

      // the same bytes as the requester's package: an error that names the cause, never a verdict
      const requesterManifest = { ...REQUEST_MANIFEST, ...(manifest.additional ? { additional: manifest.additional } : {}),
        ...(manifest.primary.filename === 'work' ? { primary: { filename: 'work' } } : {}) };
      const asPrimary = await triage({
        [P]: zip([['manifest.json', json(requesterManifest)], ['primary_query.json', json(REQUEST_PRIMARY)], ...extra]),
        [S]: submission({ query: 'The submitted work, in full.' })
      }, { fetchFromIPFS }).catch((e) => e);
      expect(isUnsafeEvidenceError(asPrimary)).toBe(true);
      expect(asPrimary.deterministic).toBe(true);
      expect(asPrimary.message).toMatch(message);
    });

    it('a structure that cannot be written is refused before anything is written', async () => {
      const archive = zip([['notes', Buffer.from('a file')], ['notes/more.txt', Buffer.from('inside it')]]);
      await expect(extractEvidenceArchive({}, archive, 'archive.zip', temp)).rejects.toMatchObject({ deterministic: true });
      expect(fs.readdirSync(temp)).toEqual([]);
    });

    it('a symbolic link in the extraction folder is still a runtime failure, never a verdict', async () => {
      const root = await extractEvidenceArchive({}, submission({ query: 'The submitted work, in full.' }), 'archive.zip', temp);
      fs.rmSync(path.join(root, 'primary_query.json'));
      fs.symlinkSync('/etc/hostname', path.join(root, 'primary_query.json'));
      const error = await validateBCIDArchive(root, { cid: S, expectedName: 'submittedWork', validator }).catch((e) => e);
      expect(isUnsafeEvidenceError(error)).toBe(true);
      expect(error.deterministic).toBe(false);
    });
  });

  describe('M8: what was inspected is what is written', () => {
    it('writes exactly the inspected entries, with their bytes, and never asks common to read the archive', async () => {
      const files = [
        ['manifest.json', json(SUBMISSION_MANIFEST)],
        ['primary_query.json', json({ query: 'The submitted work, in full.' })],
        ['docs/', Buffer.alloc(0), { stored: true, attr: 0x41ed0000 }],
        ['docs/report.md', Buffer.from('# Report\n')],
        ['docs/deep/./data.bin', Buffer.from([0, 1, 2, 3, 255]), { stored: true }],
        ['empty.txt', Buffer.alloc(0)]
      ];
      const root = await extractEvidenceArchive(commonArchiveService, zip(files), 'archive_x.zip', temp);
      expect(root).toBe(path.join(temp, 'archive_x'));
      const onDisk = [];
      const walk = (dir, prefix = '') => {
        for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
          const relative = prefix + entry.name;
          if (entry.isDirectory()) walk(path.join(dir, entry.name), `${relative}/`);
          else onDisk.push([relative, fs.readFileSync(path.join(dir, entry.name)).toString('hex'), entry.isFile()]);
        }
      };
      walk(root);
      expect(onDisk.sort()).toEqual([
        ['docs/deep/data.bin', '00010203ff', true],
        ['docs/report.md', Buffer.from('# Report\n').toString('hex'), true],
        ['empty.txt', '', true],
        ['manifest.json', json(SUBMISSION_MANIFEST).toString('hex'), true],
        ['primary_query.json', json({ query: 'The submitted work, in full.' }).toString('hex'), true]
      ].sort());
      expect(commonExtract).not.toHaveBeenCalled();
    });

    it('a name listed twice keeps its last entry, as extraction in entry order always did', async () => {
      const root = await extractEvidenceArchive({}, zip([['a.txt', Buffer.from('first, and longer')], ['a.txt', Buffer.from('last')]]), 'archive.zip', temp);
      expect(fs.readFileSync(path.join(root, 'a.txt'), 'utf8')).toBe('last');
    });

    it('an archive wrapped in one folder is read from that folder, as common\'s extractor returned it', async () => {
      const wrapped = zip([['package/manifest.json', json(SUBMISSION_MANIFEST)], ['package/primary_query.json', json({ query: 'The submitted work, in full.' })],
        ['__MACOSX/._package', Buffer.from('x')]]);
      const own = await extractEvidenceArchive({}, wrapped, 'archive.zip', temp);
      expect(own).toBe(path.join(temp, 'archive', 'package'));
      const other = fs.mkdtempSync(path.join(os.tmpdir(), 'evidence-limits-common-'));
      try {
        const theirs = await commonArchiveService.extractArchive(wrapped, 'archive.zip', other);
        expect(path.relative(other, theirs)).toBe(path.relative(temp, own));
      } finally {
        fs.rmSync(other, { recursive: true, force: true });
      }
    });

    it('the whole path through triage uses the adapter\'s extraction for both archives', async () => {
      const result = await triage({ [P]: requesterPackage(), [S]: submission({ query: 'The submitted work, in full.' }) });
      expect(result.malformedBCIDs).toEqual([]);
      expect(commonExtract).not.toHaveBeenCalled();
      expect(fs.existsSync(path.join(result.extractedPaths[S], 'primary_query.json'))).toBe(true);
    });
  });
});
