/**
 * @fileoverview Pre-validation of submitted-work (bCID) archives.
 *
 * In a multi-CID evaluation the first CID is the requester's package (for a
 * bounty: the creator's evaluation package) and every further CID is a bCID
 * archive supplied by another party (for a bounty: the hunter's submitted
 * work). `@verdikta/common`'s `manifestParser.parseMultipleManifests` runs the
 * full `parse()` on every archive and throws a plain `Error` when a bCID
 * archive is malformed — e.g. `primary.filename` pointing at a markdown file.
 * The adapter used to turn that into an errored job run, so no arbiter ever
 * committed and the aggregator round could only time out (Base mainnet bounty
 * 59 / submission 0, 2026-09-15: 0 of 6 commits).
 *
 * A malformed bCID archive is a property of the CONTENT: every honest arbiter
 * sees the same bytes and reaches the same conclusion. That makes it safe to
 * settle the round with a deterministic verdict instead of aborting. A
 * transient failure (IPFS gateway timeout/429, AI provider outage, disk, RPC)
 * is NOT a property of the content and must never become a verdict against an
 * innocent party — those keep the errored (non-committing) path.
 *
 * This module draws that line. It only ever raises `MalformedArchiveError` for
 * checks that are pure functions of the archive bytes (plus the primary
 * manifest's bCID names). Anything else propagates as-is and stays transient.
 *
 * The checks deliberately reuse `@verdikta/common`'s own validator so that a
 * bCID archive this module accepts is one `parse()` will accept too, and one it
 * rejects is one `parse()` would have thrown on.
 */

const { markFetchFailure } = require('./decline');
const fs = require('fs');
const path = require('path');
const unzipper = require('unzipper');
const {
  assertBareCID, assertManifestReferences, assertPrimaryFileBudget, assertSafeManifest, assertZipRecordCount,
  extractEvidenceArchive, readEvidenceTextSync, isUnsafeEvidenceError, UnsafeEvidenceError
} = require('./evidenceBoundary');
const { WorkBudgetError, isWorkBudgetError, workBudgetFromEnv } = require('./workBudget');
const { assertJsonDepth, safeStringify } = require('./jsonDepth');

const FULL_SCORE = 1000000; // scores are micro-probabilities summing to 1,000,000

/** Stable identifiers for the check that failed (surface in the justification). */
const CHECKS = Object.freeze({
  NOT_A_ZIP: 'archive-not-a-zip',
  MANIFEST_MISSING: 'manifest-missing',
  MANIFEST_NOT_JSON: 'manifest-not-json',
  PRIMARY_MISSING: 'manifest-primary-missing',
  MANIFEST_SCHEMA: 'manifest-schema',
  PRIMARY_FILE_MISSING: 'primary-file-missing',
  PRIMARY_NOT_JSON: 'primary-not-json',
  PRIMARY_SCHEMA: 'primary-schema',
  NAME_MISMATCH: 'bcid-name-mismatch',
  UNSAFE_EVIDENCE: 'unsafe-evidence-reference',
  OVER_WORK_LIMITS: 'archive-over-work-limits'
});

/** The shape the bounty API builds and every arbiter accepts. */
const CONFORMING_MANIFEST_EXAMPLE = {
  version: '1.0',
  name: '<bCID name from the primary manifest, e.g. submittedWork>',
  primary: { filename: 'primary_query.json' },
  additional: [
    {
      name: 'content',
      type: 'utf8/file',
      filename: 'submission.md',
      description: 'The submitted work product'
    }
  ]
};

/**
 * Raised when an archive is malformed in a way every arbiter will see
 * identically. `archiveRole` is 'bCID' for submitted-work archives; the
 * primary (requester) archive is never classified here, so today it is always
 * 'bCID', but the field exists so callers never have to guess.
 */
// A reason quotes the archive (a manifest's name, a file name, the validator's message), and the
// archive's author chooses how long those are: a 40 MiB "name" made an 84 MB justification, which
// no arbiter could pin inside the reveal window (review 2026-12-02). So what is kept is bounded here,
// once, for the justification, the commit record and the log alike.
const MAX_REASON = 600;
const MAX_QUOTED_NAME = 200;

function clip(text, max) {
  return text.length > max ? `${text.slice(0, max)}… (${text.length - max} more characters)` : text;
}

class MalformedArchiveError extends Error {
  constructor({ cid, archiveRole = 'bCID', expectedName, check, reason, manifest = null }) {
    super(`Malformed ${archiveRole} archive ${cid} (${check}): ${clip(String(reason), MAX_REASON)}`);
    this.name = 'MalformedArchiveError';
    this.archiveRole = archiveRole;
    this.cid = cid;
    this.expectedName = typeof expectedName === 'string' ? clip(expectedName, MAX_QUOTED_NAME) : expectedName;
    this.check = check;
    this.reason = clip(String(reason), MAX_REASON);
    this.manifest = manifest; // parsed manifest.json when one could be read, else null
  }
}

// Strictly this module's own class. @verdikta/common >= 1.7 throws its own
// `MalformedArchiveError` (same name) from parse()/validator; that one is NOT a
// classification made here, and until the adapter adopts it deliberately (#31
// follow-up) it must keep propagating as transient like any other library error.
function isMalformedArchiveError(error) {
  return error instanceof MalformedArchiveError;
}

/**
 * 'deterministic' when the failure is a property of the archive content that
 * every arbiter will reproduce; 'transient' for everything else (IPFS, AI
 * provider, disk, RPC, unknown). Only MalformedArchiveError is deterministic:
 * the default is transient because a wrong "deterministic" turns a flaky
 * gateway into a verdict against an innocent party, while a wrong "transient"
 * merely keeps today's behaviour.
 */
function classifyEvaluationError(error) {
  return isMalformedArchiveError(error) ? 'deterministic' : 'transient';
}

/**
 * Check that a fetched archive is a readable ZIP before anything touches the
 * disk. `unzipper.Open.buffer` only parses the central directory in memory, so
 * a failure here cannot be a disk or network problem. (Bounty 57's "archive"
 * was the markdown itself, pinned under the CID: 2302 bytes, no ZIP structure.)
 *
 * @throws {MalformedArchiveError}
 */
async function assertArchiveIsZip(archiveData, { cid, expectedName }) {
  // before unzipper: a declared record count over the limit is a WorkBudgetError (see evidenceBoundary)
  assertZipRecordCount(archiveData, workBudgetFromEnv().maxArchiveEntries);
  try {
    await unzipper.Open.buffer(archiveData);
  } catch (err) {
    throw new MalformedArchiveError({
      cid,
      expectedName,
      check: CHECKS.NOT_A_ZIP,
      reason: `the content behind the CID is not a ZIP archive (${archiveData.length} bytes, ` +
              `unzip: ${err && err.message ? err.message : 'unreadable'})`
    });
  }
}

/**
 * `@verdikta/common`'s validator reports every content problem as a plain Error
 * with one of these message prefixes (validator.js: validateManifest,
 * validatePrimaryFile, validateCompleteWorkflow). Anything else coming out of
 * it — a TypeError from a bug, an I/O error — is not a verdict about the
 * archive and must propagate as transient.
 */
const VALIDATOR_REJECTION = /^(Invalid manifest:|Invalid JSON in primary file:|Invalid primary file content:|Primary file outcomes count)/;
function isValidatorRejection(err) {
  return err instanceof Error && VALIDATOR_REJECTION.test(err.message);
}

/** The file's text, or null when it is not there. With a limit, sized before it is read. */
function readIfExists(root, filename, limit) {
  try {
    return readEvidenceTextSync(root, filename, limit);
  } catch (error) {
    if (error.code === 'ENOENT') return null;
    throw error;
  }
}

/**
 * An extraction failure that is a property of the archive's bytes, as the WorkBudgetError the
 * callers already turn into a verdict (bCID) or a requester error (primary); anything else as it
 * came. `ARCHIVE_ENTRY_COUNT` is @verdikta/common's plain Error for a declared entry count its own
 * check refuses (archiveService.js): the adapter's check is the stricter one and fires first, so
 * this is only reached if the two ever disagree again (review 2026-12-09, M7).
 */
function deterministicExtractionError(error) {
  if (!error || isWorkBudgetError(error) || error instanceof UnsafeEvidenceError) return error;
  const typed = COMMON_ARCHIVE_ERRORS[error.code];
  return typed ? Object.assign(typed(error), { cause: error }) : error;
}

/**
 * The codes @verdikta/common 1.10.0-beacon.2's extractArchive gives its MalformedArchiveError
 * (properties of the ZIP's own bytes), as the adapter's own classes, which the callers already turn
 * into a verdict for a submission and a refusal for the requester's package. Disk and other I/O
 * failures carry none of these codes and stay transient. The adapter extracts with its own code
 * (utils/evidenceBoundary.js), so this is reached only where common's extraction runs after all.
 */
const COMMON_ARCHIVE_ERRORS = Object.freeze({
  ARCHIVE_ENTRY_COUNT: () => new WorkBudgetError('the archive declares more entries than it can hold'),
  ARCHIVE_SIZE: () => new WorkBudgetError('the archive is larger than the extraction limit'),
  ARCHIVE_ENTRY_NAME: (error) => new UnsafeEvidenceError(`the archive has an entry name that cannot be extracted: ${briefReason(error)}`, { deterministic: true }),
  ARCHIVE_ENTRY_TYPE: (error) => new UnsafeEvidenceError(`the archive has an entry that is not a file or a directory: ${briefReason(error)}`, { deterministic: true }),
  ARCHIVE_UNREADABLE: (error) => new UnsafeEvidenceError(`the archive cannot be read as a ZIP: ${briefReason(error)}`, { deterministic: true })
});
const briefReason = (error) => String((error && (error.reason || error.message)) || '').replace(/[\u0000-\u001f\u007f]/g, ' ').slice(0, 200);

/**
 * Validate an EXTRACTED bCID archive the same way `manifestParser.parse` will,
 * but report a typed, deterministic error instead of a plain Error.
 *
 * @param {string} extractedPath - directory the archive was extracted to
 * @param {object} opts
 * @param {string} opts.cid
 * @param {string|undefined} opts.expectedName - the bCID name the primary manifest declares for this slot
 * @param {object} opts.validator - `@verdikta/common`'s validator (injected so the check and the parser agree)
 * @param {(cid: string) => Promise<Buffer>} [opts.fetchFromIPFS] - how a primary file named by `hash` is
 *   fetched, so that it is sized before common downloads and parses it; a failed fetch is transient
 * @param {object} [opts.budget] - the work limits (utils/workBudget.js)
 * @returns {Promise<{manifest: object}>}
 * @throws {MalformedArchiveError}
 */
async function validateBCIDArchive(extractedPath, { cid, expectedName, validator, fetchFromIPFS, budget = workBudgetFromEnv() }) {
  const fail = (check, reason, manifest = null) =>
    new MalformedArchiveError({ cid, expectedName, check, reason, manifest });
  // Over a size limit, or a shape of the archive that cannot be read as a file (a directory called
  // manifest.json): properties of the submitted bytes, named as their own checks. Anything else
  // (the disk, a runtime confinement failure) stays what it was.
  const classify = (error, manifest = null) => {
    if (isWorkBudgetError(error)) return fail(CHECKS.OVER_WORK_LIMITS, error.message, manifest);
    if (isUnsafeEvidenceError(error) && error.deterministic) return fail(CHECKS.UNSAFE_EVIDENCE, error.message, manifest);
    return error;
  };

  // 1. manifest.json must exist, be of a size worth reading (sized BEFORE it is read: H2), nest no
  //    deeper than any arbiter's stack can follow (counted on the text, BEFORE it is parsed), and be JSON
  let manifestText;
  try {
    manifestText = readIfExists(extractedPath, 'manifest.json',
      { maxBytes: budget.maxManifestBytes, what: 'manifest.json' });
  } catch (err) {
    throw classify(err);
  }
  if (manifestText === null) {
    throw fail(CHECKS.MANIFEST_MISSING, 'the archive contains no manifest.json');
  }
  try {
    assertJsonDepth(manifestText, 'manifest.json');
  } catch (err) {
    throw classify(err);
  }
  let manifest;
  try {
    manifest = JSON.parse(manifestText);
  } catch (err) {
    throw fail(CHECKS.MANIFEST_NOT_JSON, `manifest.json is not valid JSON: ${err.message}`);
  }

  // Must precede the shared validator, which itself checks file references.
  // Content-only security violations settle like other malformed bCIDs.
  try {
    await assertManifestReferences(manifest, extractedPath, budget);
  } catch (err) {
    if (!isUnsafeEvidenceError(err) || !err.deterministic) throw err;
    throw fail(CHECKS.UNSAFE_EVIDENCE, err.message, manifest);
  }

  // 2. It must declare a primary file (bounty 58 declared `files: [...]` instead)
  if (!manifest || typeof manifest !== 'object' || Array.isArray(manifest) ||
      !manifest.primary || typeof manifest.primary !== 'object') {
    throw fail(
      CHECKS.PRIMARY_MISSING,
      'manifest.json has no "primary" object; it must be {"primary": {"filename": "primary_query.json"}}',
      manifest
    );
  }

  // 3. Schema + file references, using the library's own validator so we agree with parse()
  if (typeof manifest.primary.filename === 'string' &&
      !fs.existsSync(path.join(extractedPath, manifest.primary.filename))) {
    throw fail(
      CHECKS.PRIMARY_FILE_MISSING,
      `primary.filename "${manifest.primary.filename}" is not in the archive`,
      manifest
    );
  }
  try {
    await validator.validateManifest(manifest, { extractedPath });
  } catch (err) {
    if (!isValidatorRejection(err)) throw err;
    throw fail(CHECKS.MANIFEST_SCHEMA, err.message, manifest);
  }

  // 4. The bCID name must match the slot the primary manifest reserved for it
  if (expectedName && manifest.name && manifest.name !== expectedName) {
    throw fail(
      CHECKS.NAME_MISMATCH,
      `manifest "name" is "${manifest.name}" but the primary manifest expects "${expectedName}"`,
      manifest
    );
  }

  // 5. The primary file must be a JSON object with a query (bounty 59 pointed it at markdown).
  //    A hash-referenced primary lives on IPFS; fetching it is the parser's job and a fetch
  //    failure is transient, so there is nothing deterministic left to check locally.
  //    Either way the file is sized before it is read or parsed, and its references and outcomes
  //    are bounded: common's schema bounds the query alone, and everything else in the file went
  //    into memory, the log and every juror's prompt (H2).
  let primaryFile;
  try {
    primaryFile = await assertPrimaryFileBudget(manifest, extractedPath, { budget, fetchFromIPFS, role: 'bCID' });
  } catch (err) {
    throw classify(err, manifest);
  }
  if (typeof manifest.primary.filename === 'string') {
    if (!primaryFile) throw fail(CHECKS.PRIMARY_FILE_MISSING, `primary.filename "${manifest.primary.filename}" is not in the archive`, manifest);
    const primaryText = primaryFile.text;
    try {
      JSON.parse(primaryText);
    } catch (err) {
      throw fail(
        CHECKS.PRIMARY_NOT_JSON,
        `primary file "${manifest.primary.filename}" is not valid JSON: ${err.message}`,
        manifest
      );
    }
    try {
      // validates {query: string, references?, outcomes?} and the NUMBER_OF_OUTCOMES cross-check
      await validator.validateCompleteWorkflow(manifest, primaryText);
    } catch (err) {
      if (!isValidatorRejection(err)) throw err;
      throw fail(CHECKS.PRIMARY_SCHEMA, err.message, manifest);
    }
  }

  return { manifest };
}

function provenOversizeOf(error) {
  for (let e = error, depth = 0; e && depth < 3; e = e.cause, depth++) {
    if (e.proven === true && e.code === 'IPFS_TOO_LARGE') return e;
  }
  return null;
}

/**
 * Fetch every archive of a multi-CID request, extract them, and triage the
 * bCID archives.
 *
 * Stage by stage:
 *  - fetch (IPFS, every archive concurrently): any failure propagates untouched — transient.
 *  - primary archive: extracted and manifest-checked with the library; any
 *    failure propagates untouched — the requester's package is never turned
 *    into a verdict (see PR discussion: the requester chose the outcomes and
 *    wrote the question, so "their archive is broken" has no honest default).
 *  - each bCID archive: in-memory ZIP check, extraction, then
 *    `validateBCIDArchive`. Deterministic problems are COLLECTED (so the
 *    justification can name every broken archive); transient ones propagate.
 *
 * In code-review mode (the primary manifest has `codeReview`) the bCIDs are the
 * claim and prior findings of a stake-attestation request, and the malformed
 * log line names the check only: a reason can quote the archive, and the
 * adapter's log must not become a copy of a claim (design §16).
 *
 * @returns {Promise<{extractedPaths: Object<string,string>, malformedBCIDs: MalformedArchiveError[],
 *   archiveData: Object<string,Buffer>, primaryManifestJson: object}>}
 */
async function fetchAndTriageArchives(cidArray, tempDir, { archiveService, validator, logger, runTag = '', checkPrimary, shouldStop, fetchFromIPFS }) {
  // how a primary file named by hash is fetched for sizing: the caller's (cached) client, else the service's own
  const fetchPrimaryFile = typeof fetchFromIPFS === 'function' ? fetchFromIPFS
    : (archiveService && archiveService.ipfsClient && typeof archiveService.ipfsClient.fetchFromIPFS === 'function'
      ? (cid) => archiveService.ipfsClient.fetchFromIPFS(cid) : undefined);
  for (const cid of cidArray) await assertBareCID(cid);
  // --- fetch everything first, concurrently: a gateway failure must surface before
  // any verdict logic runs, and no archive should queue behind another archive's
  // gateway retries. allSettled so we return only once every fetch has finished
  // (no request keeps running after the caller has moved on); the first failure
  // in CID order is the one reported, so the primary's error wins deterministically.
  const outcomes = await Promise.allSettled(cidArray.map((cid, i) => {
    logger.info(`${runTag} Fetching archive ${i + 1}/${cidArray.length}: ${cid}`);
    return archiveService.getArchive(cid);
  }));
  const archiveData = {};
  // A bCID whose own root block declares a file over the IPFS byte cap (@verdikta/common sets
  // `proven` only then) can be fetched by no arbiter: a property of the CID, not a transient miss.
  // Left as an error it grinds honest jurors the same way an over-limit archive did (sec6 e2e).
  const provenOversize = new Map();
  for (let i = 0; i < cidArray.length; i++) {
    if (outcomes[i].status === 'rejected') {
      const reason = outcomes[i].reason;
      const proven = i > 0 ? provenOversizeOf(reason) : null;
      if (proven) {
        provenOversize.set(cidArray[i], proven);
        continue;
      }
      // which input could not be fetched: a commit run declines on it (utils/decline.js)
      throw markFetchFailure(reason, i);
    }
    archiveData[cidArray[i]] = outcomes[i].value;
  }

  const extractedPaths = {};
  const extractOne = async (cid, index) => {
    // A caller that stopped waiting has removed tempDir: extract nothing back into it.
    if (typeof shouldStop === 'function' && shouldStop()) throw new Error('the archives arrived after the caller stopped waiting');
    const subDir = path.join(tempDir, `archive_${index}_${cid.substring(0, 10)}`);
    await fs.promises.mkdir(subDir, { recursive: true });
    try {
      return await extractEvidenceArchive(archiveService, archiveData[cid], `archive_${cid}.zip`, subDir);
    } catch (error) {
      throw deterministicExtractionError(error);
    }
  };

  // --- primary (requester) archive: library checks only, failures stay on the error path
  const primaryCid = cidArray[0];
  extractedPaths[primaryCid] = await extractOne(primaryCid, 0);
  await assertSafeManifest(extractedPaths[primaryCid], { fetchFromIPFS: fetchPrimaryFile });
  await archiveService.validateManifest(extractedPaths[primaryCid]);
  const primaryManifestJson = JSON.parse(
    readIfExists(extractedPaths[primaryCid], 'manifest.json')
  );
  const bCIDNames = Object.keys(primaryManifestJson.bCIDs || {});
  const codeReviewMode = Boolean(primaryManifestJson) && typeof primaryManifestJson === 'object'
    && Object.prototype.hasOwnProperty.call(primaryManifestJson, 'codeReview');
  // the caller may refuse the request from the primary manifest alone (it throws)
  if (typeof checkPrimary === 'function') checkPrimary(primaryManifestJson);

  // --- bCID archives
  const malformedBCIDs = [];
  for (let i = 1; i < cidArray.length; i++) {
    const cid = cidArray[i];
    const expectedName = bCIDNames[i - 1];
    if (provenOversize.has(cid)) {
      const size = provenOversize.get(cid).declaredSize;
      const classified = new MalformedArchiveError({ cid, expectedName, check: CHECKS.OVER_WORK_LIMITS,
        reason: `the archive declares ${Number.isFinite(size) ? `${size} bytes` : 'a size'}, over the IPFS download cap` });
      logger.warn(`${runTag} bCID archive ${cid} is malformed (${classified.check})${codeReviewMode ? '' : `: ${classified.reason}`}`);
      malformedBCIDs.push(classified);
      continue;
    }
    try {
      await assertArchiveIsZip(archiveData[cid], { cid, expectedName });
      extractedPaths[cid] = await extractOne(cid, i);
      await validateBCIDArchive(extractedPaths[cid], { cid, expectedName, validator, fetchFromIPFS: fetchPrimaryFile });
    } catch (err) {
      // Over the work limits (entries, declared or inflated size): a property of the bytes, the same
      // on every arbiter on the default EA_MAX_* limits. Left as an error, no arbiter committed and the
      // round failed for lack of commits, which costs every honest juror the no-commit penalty: a
      // hunter could pin such an archive to grind down the jurors' scores for a round's base fees
      // (sec5 e2e). As a malformed submission the round settles on the first outcome instead.
      const classified = isUnsafeEvidenceError(err) && err.deterministic
        ? new MalformedArchiveError({ cid, expectedName,
          check: CHECKS.UNSAFE_EVIDENCE, reason: err.message })
        : isWorkBudgetError(err)
          ? new MalformedArchiveError({ cid, expectedName, check: CHECKS.OVER_WORK_LIMITS, reason: err.message })
          : err;
      if (!isMalformedArchiveError(classified)) throw classified; // transient: keep today's behaviour
      logger.warn(`${runTag} bCID archive ${cid} is malformed (${classified.check})${codeReviewMode ? '' : `: ${classified.reason}`}`);
      malformedBCIDs.push(classified);
    }
  }

  return { extractedPaths, malformedBCIDs, archiveData, primaryManifestJson };
}

/**
 * The submitted archive whose attachments take a run over the attachment limits (count or bytes), or
 * null. Each side has HALF of the limits to itself (utils/workBudget.js halfAttachmentBudget), so
 * what a submission may attach never depends on what the requester attached. While the two shared
 * one budget, a requester whose package listed 20 attachments made every submission that attached
 * one file "over the work limits": a fixed verdict against the hunter, with no model call, that the
 * requester chose (review 2026-12-08).
 *
 * The requester's attachments are checked first and alone (`checkRequester`): over its half, it is
 * the requester's request (the WorkBudgetError propagates, no verdict). Then the bCIDs' attachments
 * are added in CID order against the submitted half (`checkSubmitted`), and the first that crosses a
 * limit is returned as a MalformedArchiveError, a property of the submitted bytes that every arbiter
 * on the default limits sees the same way. Both callbacks are aiClient.assertAttachmentBudget bound
 * to the run's paths and the half budget; only the requester's counts the primary manifest's
 * support files.
 */
function submissionOverAttachmentLimits({ requesterAttachments, bCIDManifests, checkRequester, checkSubmitted }) {
  checkRequester({ additional: [...requesterAttachments] });
  let additional = [];
  for (const item of bCIDManifests || []) {
    const files = (item && item.manifest && Array.isArray(item.manifest.additional)) ? item.manifest.additional : [];
    additional = [...additional, ...files.map(file => ({ ...file, evidenceSource: 'submitted' }))];
    try {
      checkSubmitted({ additional });
    } catch (err) {
      if (!isWorkBudgetError(err)) throw err;
      return new MalformedArchiveError({ cid: item.cid, expectedName: item.expectedName,
        check: CHECKS.OVER_WORK_LIMITS, reason: err.message });
    }
  }
  return null;
}

function truncate(text, max = 1500) {
  return clip(text, max);
}

/**
 * Build the deterministic verdict for a request whose bCID archive(s) are
 * malformed. Same shape as `aiClient.evaluate` returns, so the normal
 * commit / reveal / upload tail of the handler needs no special case.
 *
 * The whole score goes to the FIRST outcome of the requester's primary
 * manifest (for bounties that is DONT_FUND; it is derived, never hard-coded).
 * Every arbiter running this code produces the identical vector, which is what
 * the aggregator's commit-reveal clustering needs to converge.
 *
 * A one-number question (exactly one outcome: a single score from 0 to 1,000,000,
 * never scaled; verdikta-common MANIFEST_SPECIFICATION.md) scores 0 instead.
 * There the first outcome is the only one, and the full score would be the TOP
 * score: a malformed submission must earn nothing.
 */
function buildMalformedSubmissionVerdict(primaryManifest, malformedBCIDs) {
  const outcomes = Array.isArray(primaryManifest.outcomes) && primaryManifest.outcomes.length > 0
    ? primaryManifest.outcomes
    : ['outcome1', 'outcome2'];
  const oneNumber = outcomes.length === 1;
  const scores = outcomes.map((outcome, index) => ({ outcome, score: index === 0 && !oneNumber ? FULL_SCORE : 0 }));

  // Nothing here may throw, whatever the archive held: a throw is an errored run on this arbiter
  // beside a verdict on the others. A manifest reaches this point only with its nesting bounded
  // (validateBCIDArchive checks the text before parsing it); safeStringify does not rely on that,
  // and `plain` writes anything that is not a string the same way (a nested array in a template
  // literal is a recursive join).
  const plain = (value) => (typeof value === 'string' ? value : safeStringify(value));
  const firstOutcome = plain(outcomes[0]);
  const details = malformedBCIDs.map((err) => {
    const lines = [
      `- Archive "${plain(err.expectedName || 'bCID')}" (CID ${plain(err.cid)})`,
      `  Failed check: ${plain(err.check)}`,
      `  Reason: ${truncate(plain(err.reason), MAX_REASON + 60)}`
    ];
    if (err.manifest) {
      lines.push(`  manifest.json found: ${truncate(safeStringify(err.manifest))}`);
    }
    return lines.join('\n');
  }).join('\n');

  const justification = [
    oneNumber
      ? `Verdict: ${firstOutcome} = 0 (deterministic, not an AI judgement).`
      : `Verdict: ${firstOutcome} (deterministic, not an AI judgement).`,
    '',
    'The submitted-work archive could not be evaluated because it is malformed. ' +
    'Every arbiter applies the same structural checks before any AI model sees the ' +
    (oneNumber
      ? `content, so the round scores it 0 for "${firstOutcome}" instead of stalling.`
      : `content, so the round settles on the first outcome ("${firstOutcome}") instead of stalling.`),
    '',
    'What was wrong:',
    details,
    '',
    'What a submitted-work archive must look like: a ZIP containing manifest.json of the form',
    JSON.stringify(CONFORMING_MANIFEST_EXAMPLE),
    'where primary_query.json is a JSON object with a "query" string (the work summary or the ' +
    'work itself) and the work product is attached under "additional". The "name" must equal ' +
    'the bCID name the evaluation package declares. See ' +
    'external-adapter/doc/MANIFEST_SPECIFICATION.md, section "Submitted-work (bCID) archives". ' +
    'Resubmitting a conforming archive will be evaluated by the AI panel.'
  ].join('\n');

  return {
    scores,
    justification,
    metadata: {
      verdict_source: 'malformed-bcid-archive',
      malformed_archives: malformedBCIDs.map((err) => ({
        cid: err.cid,
        expectedName: err.expectedName,
        check: err.check,
        reason: err.reason
      }))
    }
  };
}

module.exports = {
  CHECKS,
  CONFORMING_MANIFEST_EXAMPLE,
  FULL_SCORE,
  MalformedArchiveError,
  isMalformedArchiveError,
  classifyEvaluationError,
  assertArchiveIsZip,
  submissionOverAttachmentLimits,
  validateBCIDArchive,
  fetchAndTriageArchives,
  buildMalformedSubmissionVerdict
};
