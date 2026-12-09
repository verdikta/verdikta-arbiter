// Unit tests for the submitted-work (bCID) archive classifier.
// No network: fixtures are extracted with the real @verdikta/common archive
// service and checked with its real validator, so what the classifier accepts
// is exactly what manifestParser.parse() accepts.

const fs = require('fs');
const os = require('os');
const path = require('path');
const { createClient, validator } = require('@verdikta/common');
const {
  CHECKS,
  MalformedArchiveError,
  isMalformedArchiveError,
  classifyEvaluationError,
  assertArchiveIsZip,
  validateBCIDArchive,
  fetchAndTriageArchives,
  submissionOverAttachmentLimits,
  buildMalformedSubmissionVerdict,
  FULL_SCORE
} = require('../../utils/bcidValidation');

const FIXTURES = path.join(__dirname, '..', 'integration', 'fixtures', 'bcid');
const fixture = (name) => fs.readFileSync(path.join(FIXTURES, name));

const { archiveService } = createClient({ logging: { level: 'error' } });
const quietLogger = { info() {}, warn() {}, error() {}, debug() {} };

describe('bcidValidation', () => {
  let tempDir;
  beforeEach(async () => {
    tempDir = await fs.promises.mkdtemp(path.join(os.tmpdir(), 'bcid-test-'));
  });
  afterEach(async () => {
    await fs.promises.rm(tempDir, { recursive: true, force: true });
  });

  async function extract(zipName) {
    return archiveService.extractArchive(fixture(zipName), `${zipName}`, tempDir);
  }

  describe('assertArchiveIsZip', () => {
    it('accepts a real ZIP', async () => {
      await expect(assertArchiveIsZip(fixture('bcid-conforming.zip'), { cid: 'c' })).resolves.toBeUndefined();
    });

    it('rejects the bounty-57 shape (markdown pinned as the archive) as deterministic', async () => {
      const err = await assertArchiveIsZip(fixture('bcid-not-a-zip.zip'), { cid: 'c57', expectedName: 'submittedWork' })
        .catch(e => e);
      expect(err).toBeInstanceOf(MalformedArchiveError);
      expect(err.check).toBe(CHECKS.NOT_A_ZIP);
      expect(err.archiveRole).toBe('bCID');
      expect(err.cid).toBe('c57');
      expect(classifyEvaluationError(err)).toBe('deterministic');
    });

    it('rejects an empty body', async () => {
      const err = await assertArchiveIsZip(Buffer.alloc(0), { cid: 'c' }).catch(e => e);
      expect(err.check).toBe(CHECKS.NOT_A_ZIP);
    });
  });

  describe('validateBCIDArchive', () => {
    it('accepts the conforming shape the bounty API builds', async () => {
      const extracted = await extract('bcid-conforming.zip');
      const { manifest } = await validateBCIDArchive(extracted, { cid: 'c', expectedName: 'submittedWork', validator });
      expect(manifest.primary.filename).toBe('primary_query.json');
    });

    it('bounty 59: primary.filename pointing at markdown → primary-not-json', async () => {
      const extracted = await extract('bcid-primary-not-json.zip');
      const err = await validateBCIDArchive(extracted, { cid: 'c59', expectedName: 'submittedWork', validator }).catch(e => e);
      expect(err).toBeInstanceOf(MalformedArchiveError);
      expect(err.check).toBe(CHECKS.PRIMARY_NOT_JSON);
      expect(err.reason).toMatch(/submission\.md.*not valid JSON/);
      expect(err.manifest).toEqual({ version: '1.0', name: 'submittedWork', primary: { filename: 'submission.md' } });
    });

    it('bounty 58: manifest with "files" but no "primary" → manifest-primary-missing', async () => {
      const extracted = await extract('bcid-no-primary.zip');
      const err = await validateBCIDArchive(extracted, { cid: 'c58', expectedName: 'submittedWork', validator }).catch(e => e);
      expect(err.check).toBe(CHECKS.PRIMARY_MISSING);
      expect(err.manifest.files).toHaveLength(1);
    });

    it('missing manifest.json → manifest-missing', async () => {
      const dir = path.join(tempDir, 'nomanifest');
      await fs.promises.mkdir(dir);
      await fs.promises.writeFile(path.join(dir, 'submission.md'), '# work');
      const err = await validateBCIDArchive(dir, { cid: 'c', validator }).catch(e => e);
      expect(err.check).toBe(CHECKS.MANIFEST_MISSING);
      expect(err.manifest).toBeNull();
    });

    it('manifest.json that is not JSON → manifest-not-json', async () => {
      const dir = path.join(tempDir, 'badjson');
      await fs.promises.mkdir(dir);
      await fs.promises.writeFile(path.join(dir, 'manifest.json'), '{ "version": "1.0", ');
      const err = await validateBCIDArchive(dir, { cid: 'c', validator }).catch(e => e);
      expect(err.check).toBe(CHECKS.MANIFEST_NOT_JSON);
    });

    it('primary.filename naming a file that is not in the archive → primary-file-missing', async () => {
      const dir = path.join(tempDir, 'nofile');
      await fs.promises.mkdir(dir);
      await fs.promises.writeFile(path.join(dir, 'manifest.json'),
        JSON.stringify({ version: '1.0', name: 'submittedWork', primary: { filename: 'primary_query.json' } }));
      const err = await validateBCIDArchive(dir, { cid: 'c', expectedName: 'submittedWork', validator }).catch(e => e);
      expect(err.check).toBe(CHECKS.PRIMARY_FILE_MISSING);
    });

    it('manifest failing the library schema (no version) → manifest-schema', async () => {
      const dir = path.join(tempDir, 'noversion');
      await fs.promises.mkdir(dir);
      await fs.promises.writeFile(path.join(dir, 'manifest.json'),
        JSON.stringify({ name: 'submittedWork', primary: { filename: 'p.json' } }));
      await fs.promises.writeFile(path.join(dir, 'p.json'), JSON.stringify({ query: 'a query long enough' }));
      const err = await validateBCIDArchive(dir, { cid: 'c', validator }).catch(e => e);
      expect(err.check).toBe(CHECKS.MANIFEST_SCHEMA);
      expect(err.reason).toMatch(/version/);
    });

    it('primary JSON without a query → primary-schema', async () => {
      const dir = path.join(tempDir, 'noquery');
      await fs.promises.mkdir(dir);
      await fs.promises.writeFile(path.join(dir, 'manifest.json'),
        JSON.stringify({ version: '1.0', name: 'submittedWork', primary: { filename: 'p.json' } }));
      await fs.promises.writeFile(path.join(dir, 'p.json'), JSON.stringify({ text: 'no query here' }));
      const err = await validateBCIDArchive(dir, { cid: 'c', validator }).catch(e => e);
      expect(err.check).toBe(CHECKS.PRIMARY_SCHEMA);
      expect(err.reason).toMatch(/query/);
    });

    it('bCID name that contradicts the primary manifest → bcid-name-mismatch', async () => {
      const extracted = await extract('bcid-conforming.zip');
      const err = await validateBCIDArchive(extracted, { cid: 'c', expectedName: 'defendantRebuttal', validator }).catch(e => e);
      expect(err.check).toBe(CHECKS.NAME_MISMATCH);
      expect(err.reason).toMatch(/"submittedWork".*"defendantRebuttal"/);
    });

    it('a bCID without a name is accepted for any slot (the library only checks names that are present)', async () => {
      const dir = path.join(tempDir, 'noname');
      await fs.promises.mkdir(dir);
      await fs.promises.writeFile(path.join(dir, 'manifest.json'),
        JSON.stringify({ version: '1.0', primary: { filename: 'p.json' } }));
      await fs.promises.writeFile(path.join(dir, 'p.json'), JSON.stringify({ query: 'a query long enough' }));
      await expect(validateBCIDArchive(dir, { cid: 'c', expectedName: 'submittedWork', validator })).resolves.toBeTruthy();
    });
  });

  describe('classifyEvaluationError — only content problems are deterministic', () => {
    const transientErrors = [
      ['IPFS fetch failure (archiveService wrapper)', new Error('Unable to fetch archive from IPFS.')],
      ['gateway 429', Object.assign(new Error('Request failed with status code 429'), { response: { status: 429 } })],
      ['gateway 504', Object.assign(new Error('Request failed with status code 504'), { response: { status: 504 } })],
      ['socket timeout', Object.assign(new Error('timeout of 30000ms exceeded'), { code: 'ECONNABORTED' })],
      ['AI provider error', new Error('PROVIDER_ERROR: Model not available')],
      ['disk', Object.assign(new Error('ENOSPC: no space left on device'), { code: 'ENOSPC' })],
      ['unknown', new Error('something else entirely')],
      ['not an error', undefined]
    ];
    it.each(transientErrors)('%s → transient', (_label, err) => {
      expect(classifyEvaluationError(err)).toBe('transient');
      expect(isMalformedArchiveError(err)).toBe(false);
    });

    it('MalformedArchiveError → deterministic', () => {
      const err = new MalformedArchiveError({ cid: 'c', check: CHECKS.PRIMARY_NOT_JSON, reason: 'x' });
      expect(classifyEvaluationError(err)).toBe('deterministic');
    });
  });

  describe('fetchAndTriageArchives', () => {
    const cid = require('../helpers/cid.cjs');
    const P = cid('primary'), C = cid('conforming'), M = cid('malformed'), N = cid('notzip');
    const buffers = {
      [P]: fixture('bounty-primary.zip'),
      [C]: fixture('bcid-conforming.zip'),
      [M]: fixture('bcid-primary-not-json.zip'),
      [N]: fixture('bcid-not-a-zip.zip')
    };
    const fetchingService = (overrides = {}) => ({
      getArchive: jest.fn(async (cid) => {
        if (overrides[cid]) throw overrides[cid];
        return buffers[cid];
      }),
      extractArchive: archiveService.extractArchive.bind(archiveService),
      validateManifest: archiveService.validateManifest.bind(archiveService)
    });
    const opts = (svc) => ({ archiveService: svc, validator, logger: quietLogger, runTag: '[t]' });

    it('conforming bCID: nothing malformed, both paths extracted', async () => {
      const r = await fetchAndTriageArchives([P, C], tempDir, opts(fetchingService()));
      expect(r.malformedBCIDs).toEqual([]);
      expect(fs.existsSync(path.join(r.extractedPaths[P], 'manifest.json'))).toBe(true);
      expect(fs.existsSync(path.join(r.extractedPaths[C], 'submission.md'))).toBe(true);
    });

    it('malformed bCIDs are collected with the slot name from the primary manifest', async () => {
      const r = await fetchAndTriageArchives([P, M], tempDir, opts(fetchingService()));
      expect(r.malformedBCIDs).toHaveLength(1);
      expect(r.malformedBCIDs[0].check).toBe(CHECKS.PRIMARY_NOT_JSON);
      expect(r.malformedBCIDs[0].expectedName).toBe('submittedWork');
      expect(r.malformedBCIDs[0].cid).toBe(M);
    });

    it('a non-ZIP bCID never touches the parser and is collected', async () => {
      const r = await fetchAndTriageArchives([P, N], tempDir, opts(fetchingService()));
      expect(r.malformedBCIDs.map(e => e.check)).toEqual([CHECKS.NOT_A_ZIP]);
      expect(r.extractedPaths[N]).toBeUndefined();
    });

    it('a bCID over the work limits is collected as malformed (a verdict every arbiter reaches), not left as an error', async () => {
      const AdmZip = require('adm-zip');
      const big = new AdmZip(fixture('bcid-conforming.zip'));
      for (let i = 0; i < 2001; i++) big.addFile(`pad/${i}.txt`, Buffer.from('x'));
      const B = cid('over-limits');
      const svc = fetchingService();
      svc.getArchive = jest.fn(async (c) => (c === B ? big.toBuffer() : buffers[c]));
      const r = await fetchAndTriageArchives([P, B], tempDir, opts(svc));
      expect(r.malformedBCIDs.map(e => e.check)).toEqual([CHECKS.OVER_WORK_LIMITS]);
      expect(r.malformedBCIDs[0].reason).toMatch(/at most 2000/);
    });

    it('a bCID whose CID proves it over the IPFS cap is collected as malformed; an unproven oversize stays transient', async () => {
      const O = cid('proven-oversize');
      const wrapped = Object.assign(new Error('Unable to fetch archive from IPFS.'), {
        code: 'IPFS_TOO_LARGE', proven: true, declaredSize: 80000000 });
      const r = await fetchAndTriageArchives([P, O], tempDir, opts(fetchingService({ [O]: wrapped })));
      expect(r.malformedBCIDs.map(e => [e.cid, e.check, e.expectedName]))
        .toEqual([[O, CHECKS.OVER_WORK_LIMITS, 'submittedWork']]);
      expect(r.malformedBCIDs[0].reason).toMatch(/declares 80000000 bytes/);
      expect(r.extractedPaths[O]).toBeUndefined();

      // proven only on the cause (an older wrapper): still recognised
      const nested = Object.assign(new Error('Unable to fetch archive from IPFS.'), {
        cause: Object.assign(new Error('x'), { code: 'IPFS_TOO_LARGE', proven: true }) });
      const r2 = await fetchAndTriageArchives([P, O], tempDir, opts(fetchingService({ [O]: nested })));
      expect(r2.malformedBCIDs.map(e => e.check)).toEqual([CHECKS.OVER_WORK_LIMITS]);

      // a body that merely ran past the cap proves nothing: a gateway can stream junk
      const unproven = Object.assign(new Error('Unable to fetch archive from IPFS.'), { code: 'IPFS_TOO_LARGE' });
      await expect(fetchAndTriageArchives([P, O], tempDir, opts(fetchingService({ [O]: unproven })))).rejects.toBe(unproven);

      // the primary is never turned into a verdict, proven or not
      await expect(fetchAndTriageArchives([O, C], tempDir, opts(fetchingService({ [O]: wrapped })))).rejects.toBe(wrapped);
    });

    it('the PRIMARY archive over the work limits still errors (never a verdict against the submitter)', async () => {
      const AdmZip = require('adm-zip');
      const big = new AdmZip(fixture('bounty-primary.zip'));
      for (let i = 0; i < 2001; i++) big.addFile(`pad/${i}.txt`, Buffer.from('x'));
      const Q = cid('primary-over-limits');
      const svc = fetchingService();
      svc.getArchive = jest.fn(async (c) => (c === Q ? big.toBuffer() : buffers[c]));
      await expect(fetchAndTriageArchives([Q, C], tempDir, opts(svc))).rejects.toThrow(/work limits/);
    });

    it('an extraction I/O error on the bCID propagates untouched and is NOT collected as malformed', async () => {
      const svc = fetchingService();
      const extraction = require('../../utils/evidenceBoundary')._extraction;
      const realWrite = extraction.write;
      const disk = Object.assign(new Error('ENOSPC: no space left on device, write'), { code: 'ENOSPC' });
      // the adapter's own writing step (evidenceBoundary.js): the bCID's folder is named after its CID
      const write = jest.spyOn(extraction, 'write').mockImplementation(async (plan, extractPath) => {
        if (extractPath.includes(M)) throw disk;
        return realWrite(plan, extractPath);
      });
      try {
        await expect(fetchAndTriageArchives([P, M], tempDir, opts(svc))).rejects.toBe(disk);
      } finally {
        write.mockRestore();
      }
    });

    it('a runtime confinement failure is not converted into a verdict about submitted bytes', async () => {
      const { UnsafeEvidenceError } = require('../../utils/evidenceBoundary');
      const svc = fetchingService();
      const extraction = require('../../utils/evidenceBoundary')._extraction;
      const realWrite = extraction.write;
      const unsafe = new UnsafeEvidenceError('extractor returned an unexpected directory');
      const write = jest.spyOn(extraction, 'write').mockImplementation(async (plan, extractPath) => {
        if (extractPath.includes(C)) throw unsafe;
        return realWrite(plan, extractPath);
      });
      try {
        await expect(fetchAndTriageArchives([P, C], tempDir, opts(svc))).rejects.toBe(unsafe);
      } finally {
        write.mockRestore();
      }
    });

    it('an unexpected error thrown by the library validator propagates (a bug is not a verdict)', async () => {
      const svc = fetchingService();
      const boom = new TypeError('validator exploded');
      const broken = { ...validator, validateManifest: async () => { throw boom; } };
      await expect(fetchAndTriageArchives([P, C], tempDir, { ...opts(svc), validator: broken })).rejects.toBe(boom);

      const broken2 = { ...validator, validateCompleteWorkflow: async () => { throw boom; } };
      await expect(fetchAndTriageArchives([P, C], tempDir, { ...opts(svc), validator: broken2 })).rejects.toBe(boom);
    });

    it('an IPFS failure on the bCID propagates untouched (transient wins)', async () => {
      const boom = new Error('Unable to fetch archive from IPFS.');
      await expect(fetchAndTriageArchives([P, M], tempDir, opts(fetchingService({ [M]: boom }))))
        .rejects.toBe(boom);
    });

    it('fetches every archive concurrently, so no archive queues behind another one\'s gateway retries', async () => {
      const started = [];
      let release;
      const bothStarted = new Promise((resolve) => { release = resolve; });
      const svc = fetchingService();
      svc.getArchive = jest.fn(async (cid) => {
        started.push(cid);
        if (started.length === 2) release();
        // Neither fetch resolves until both have begun: a sequential loop would hang here.
        await Promise.race([
          bothStarted,
          new Promise((_, reject) => setTimeout(() => reject(new Error('fetches ran sequentially')), 2000).unref())
        ]);
        return buffers[cid];
      });
      const r = await fetchAndTriageArchives([P, C], tempDir, opts(svc));
      expect(started).toEqual([P, C]);
      expect(r.malformedBCIDs).toEqual([]);
      expect(Object.keys(r.extractedPaths).sort()).toEqual([C, P].sort());
    });

    it('reports the first failure in CID order once every fetch has settled', async () => {
      const primaryBoom = new Error('primary gateway failure');
      const bcidBoom = new Error('bCID gateway failure');
      let bcidFinished = false;
      const svc = fetchingService();
      svc.getArchive = jest.fn(async (cid) => {
        if (cid === P) throw primaryBoom;
        await new Promise((resolve) => setTimeout(resolve, 50));
        bcidFinished = true;
        throw bcidBoom;
      });
      await expect(fetchAndTriageArchives([P, C], tempDir, opts(svc))).rejects.toBe(primaryBoom);
      expect(bcidFinished).toBe(true); // the slower fetch was awaited, not abandoned
    });

    it('a malformed PRIMARY archive is never classified: triage passes it through and the parser rejection is not one of ours', async () => {
      // bcid-primary-not-json.zip as the requester's package: valid manifest, primary file is markdown
      const r = await fetchAndTriageArchives([M, C], tempDir, opts(fetchingService()));
      expect(r.malformedBCIDs).toEqual([]);
      const { manifestParser } = createClient({ logging: { level: 'error' } });
      jest.spyOn(console, 'log').mockImplementation(() => {});
      const err = await manifestParser.parse(r.extractedPaths[M]).catch(e => e);
      console.log.mockRestore();
      expect(err).toBeInstanceOf(Error);
      expect(err.message).toMatch(/Invalid JSON in primary file/);
      // @verdikta/common >= 1.7 throws its own MalformedArchiveError here; it is not a
      // classification made by this module → errored path in the handler, no verdict
      expect(isMalformedArchiveError(err)).toBe(false);
    });
  });

  describe('submissionOverAttachmentLimits', () => {
    const { WorkBudgetError } = require('../../utils/workBudget');
    const atMost = (n) => (query) => { if (query.additional.length > n) throw new WorkBudgetError(`${query.additional.length} attachments (at most ${n})`); };
    const bcid = (cid, n) => ({ cid, expectedName: 'submittedWork', manifest: { additional: Array.from({ length: n }, (_, i) => ({ name: `f${i}`, filename: `f${i}.txt` })) } });

    const both = (n) => ({ checkRequester: atMost(n), checkSubmitted: atMost(n) });

    it('names the submission whose attachments cross the submitted limit, as a malformed archive', () => {
      const r = submissionOverAttachmentLimits({ requesterAttachments: [{ name: 'rubric' }], bCIDManifests: [bcid('QmA', 1), bcid('QmB', 4)], ...both(4) });
      expect(r).toBeInstanceOf(MalformedArchiveError);
      expect([r.cid, r.check, r.expectedName]).toEqual(['QmB', CHECKS.OVER_WORK_LIMITS, 'submittedWork']);
    });

    it('is null within the limits', () => {
      expect(submissionOverAttachmentLimits({ requesterAttachments: [{}], bCIDManifests: [bcid('QmA', 2)], ...both(4) })).toBeNull();
    });

    it('the requester over its limits is the request\'s error, not a verdict', () => {
      expect(() => submissionOverAttachmentLimits({ requesterAttachments: [{}, {}, {}], bCIDManifests: [bcid('QmA', 1)], ...both(2) }))
        .toThrow(WorkBudgetError);
    });

    // review 2026-12-08: with one shared budget, a requester's 20 attachments made every submission
    // that attached one file "over the work limits", a fixed verdict against the hunter
    it('what the requester attached never counts against a submission', () => {
      const full = Array.from({ length: 4 }, () => ({ name: 'rubric' }));
      expect(submissionOverAttachmentLimits({ requesterAttachments: full, bCIDManifests: [bcid('QmA', 4)], ...both(4) })).toBeNull();
    });

    it('the real halves: 10 and 10 of the default 20 pass, an 11th on either side does not', () => {
      const { DEFAULT_WORK_BUDGET, halfAttachmentBudget } = require('../../utils/workBudget');
      const half = halfAttachmentBudget(DEFAULT_WORK_BUDGET);
      expect([half.maxAttachments, half.maxAttachmentBytes]).toEqual([10, 20 * 1024 * 1024]);
      const files = (n) => Array.from({ length: n }, () => ({ name: 'f' }));
      const run = (requester, submitted) => submissionOverAttachmentLimits({
        requesterAttachments: files(requester), bCIDManifests: [bcid('QmA', submitted)],
        checkRequester: atMost(half.maxAttachments), checkSubmitted: atMost(half.maxAttachments)
      });
      expect(run(10, 10)).toBeNull();
      expect(run(10, 11)).toBeInstanceOf(MalformedArchiveError);
      expect(() => run(11, 1)).toThrow(WorkBudgetError);
    });
  });

  describe('buildMalformedSubmissionVerdict', () => {
    const primaryManifest = { outcomes: ['DONT_FUND', 'FUND'], prompt: 'q' };
    const err = new MalformedArchiveError({
      cid: 'QmX', expectedName: 'submittedWork', check: CHECKS.PRIMARY_NOT_JSON,
      reason: 'primary file "submission.md" is not valid JSON: Unexpected token #',
      manifest: { version: '1.0', name: 'submittedWork', primary: { filename: 'submission.md' } }
    });

    it('puts the whole 1,000,000 on the FIRST outcome, derived from the primary manifest', () => {
      const v = buildMalformedSubmissionVerdict(primaryManifest, [err]);
      expect(v.scores).toEqual([{ outcome: 'DONT_FUND', score: FULL_SCORE }, { outcome: 'FUND', score: 0 }]);
      expect(v.scores.reduce((s, x) => s + x.score, 0)).toBe(FULL_SCORE);

      const other = buildMalformedSubmissionVerdict({ outcomes: ['Reject', 'Accept', 'Revise'] }, [err]);
      expect(other.scores.map(s => s.score)).toEqual([FULL_SCORE, 0, 0]);
      expect(other.scores[0].outcome).toBe('Reject');
    });

    it('scores a one-number question 0, never the top score: a malformed submission earns nothing', () => {
      const v = buildMalformedSubmissionVerdict({ outcomes: ['completeness'] }, [err]);
      expect(v.scores).toEqual([{ outcome: 'completeness', score: 0 }]);
      expect(v.justification).toContain('scores it 0');
    });

    it('is deterministic: identical input → identical output', () => {
      const a = buildMalformedSubmissionVerdict(primaryManifest, [err]);
      const b = buildMalformedSubmissionVerdict(primaryManifest, [err]);
      expect(a).toEqual(b);
    });

    it('justification names the failed check, the manifest found and the conforming shape', () => {
      const { justification, metadata } = buildMalformedSubmissionVerdict(primaryManifest, [err]);
      expect(justification).toContain('Verdict: DONT_FUND');
      expect(justification).toContain(CHECKS.PRIMARY_NOT_JSON);
      expect(justification).toContain('"filename":"submission.md"');
      expect(justification).toContain('"filename":"primary_query.json"');
      expect(justification).toContain('Submitted-work (bCID) archives');
      expect(metadata.verdict_source).toBe('malformed-bcid-archive');
      expect(metadata.malformed_archives[0]).toMatchObject({ cid: 'QmX', check: CHECKS.PRIMARY_NOT_JSON });
    });
  });
});
