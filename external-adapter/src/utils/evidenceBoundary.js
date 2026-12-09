/**
 * Filesystem admission boundary around @verdikta/common's evidence processing.
 * Common still owns manifest schemas and parsing. Until it provides confinement
 * itself, check inputs BEFORE calling it, and check files again when constructing
 * the AI payload. No paths from evidence are trusted.
 *
 * Extraction is done HERE, from the directory object the checks ran on
 * (extractEvidenceArchive): common's extractArchive reads the archive again with
 * its own, older unzipper (0.10.14 against this adapter's 0.12.3), and the two do
 * not decide "is this zip64" alike, so limits could be checked against one
 * central directory and another one written (review 2026-12-09, M8).
 */
const fs = require('fs');
const path = require('path');
const { pipeline } = require('stream/promises');
const unzipper = require('unzipper');
const { WorkBudgetError, workBudgetFromEnv, assertPrimaryContentBudget } = require('./workBudget');

// What a ZIP entry's path may be: a property of the archive's bytes, so the same on every arbiter.
// A component over 255 bytes cannot be created on any file system the node runs on (ENAMETOOLONG,
// which was an error no arbiter commits on, for a name the archive's author chose), and the whole
// path is held well under PATH_MAX because the extraction root is prefixed to it.
const MAX_ENTRY_NAME_BYTES = 255;
const MAX_ENTRY_PATH_BYTES = 1024;

class UnsafeEvidenceError extends Error {
  constructor(reason, { deterministic = false } = {}) {
    super(`Unsafe evidence: ${reason}`);
    this.name = 'UnsafeEvidenceError';
    this.code = 'UNSAFE_EVIDENCE';
    // Only syntax/ZIP-type checks are properties of the submitted bytes. A
    // runtime confinement failure must never become a verdict against a party.
    this.deterministic = deterministic;
  }
}

function isUnsafeEvidenceError(error) {
  return error instanceof UnsafeEvidenceError;
}

function assertRelativePath(value) {
  // ZIP/manifest paths are portable POSIX paths. Reject Windows drive/UNC/ADS
  // spellings as well, so the same archive is safe on every supported host.
  // eslint-disable-next-line no-control-regex -- reject NUL and control bytes in untrusted filenames
  const unsafeCharacters = /[\\:\x00-\x1f\x7f]/;
  if (typeof value !== 'string' || !value || unsafeCharacters.test(value) ||
      path.posix.isAbsolute(value) || path.win32.isAbsolute(value) ||
      value.split('/').includes('..') || !value.split('/').some(p => p && p !== '.')) {
    throw new UnsafeEvidenceError('file references must be relative paths without traversal', { deterministic: true });
  }
  return value;
}

function isWithin(root, candidate) {
  const relative = path.relative(root, candidate);
  return relative !== '' && relative !== '..' &&
    !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative);
}

/** Check every existing component, including the leaf, without following links. */
function resolveEvidenceFile(root, filename, { allowMissing = false } = {}) {
  assertRelativePath(filename);
  // Longer than any file system holds: a property of the name itself, so the same on every arbiter.
  // (Left to lstat, it was ENAMETOOLONG: an error no arbiter commits on, for a name the author chose.)
  if (Buffer.byteLength(filename) > 4096 || filename.split('/').some((part) => Buffer.byteLength(part) > 255)) {
    throw new UnsafeEvidenceError('a file name is too long', { deterministic: true });
  }
  if (!fs.lstatSync(root).isDirectory()) throw new UnsafeEvidenceError('evidence root is not a directory');
  const realRoot = fs.realpathSync(root);
  const target = path.resolve(realRoot, filename);
  if (!isWithin(realRoot, target)) throw new UnsafeEvidenceError('file is outside its evidence root');
  const parts = path.relative(realRoot, target).split(path.sep);
  let current = realRoot;
  for (let i = 0; i < parts.length; i++) {
    current = path.join(current, parts[i]);
    let stat;
    try {
      stat = fs.lstatSync(current);
    } catch (error) {
      if (allowMissing && error.code === 'ENOENT') return target;
      throw error;
    }
    if (stat.isSymbolicLink() || (stat.isFile() && stat.nlink !== 1)) {
      throw new UnsafeEvidenceError('evidence must contain only directories and single-link regular files');
    }
    // A directory where a file is named, or a file where a directory is: the shape of the archive
    // (extraction writes nothing but its own regular files and directories into a new folder), so
    // every arbiter sees it alike. It was a runtime error before, and a submitted archive holding a
    // directory called `additional_<cid>` or `manifest.json` made every arbiter error instead of
    // settle (review 2026-12-09, M7).
    const last = i === parts.length - 1;
    if (last ? stat.isDirectory() : stat.isFile()) {
      throw new UnsafeEvidenceError(last
        ? 'a file reference names a directory of the archive'
        : 'a file reference passes through a file of the archive', { deterministic: true });
    }
    if (last ? !stat.isFile() : !stat.isDirectory()) {
      throw new UnsafeEvidenceError('evidence must contain only directories and single-link regular files');
    }
  }
  return target;
}

/** A parser-generated absolute path must belong to an explicitly supplied root. */
function resolveAttachmentPath(roots, file) {
  if (!file.path) return resolveEvidenceFile(roots[0], file.filename);
  if (typeof file.path !== 'string' || !path.isAbsolute(file.path)) {
    throw new UnsafeEvidenceError('parsed attachment path must be absolute');
  }
  for (const root of roots) {
    // Accept the lexical spelling and the canonical spelling (/var vs
    // /private/var on macOS). Both are derived from trusted extraction roots.
    for (const base of [path.resolve(root), fs.realpathSync(root)]) {
      if (isWithin(base, file.path)) {
        return resolveEvidenceFile(root, path.relative(base, file.path));
      }
    }
  }
  throw new UnsafeEvidenceError('attachment is outside this request\'s evidence roots');
}

/**
 * Final read boundary: do not follow a swapped leaf or open a FIFO/device.
 * With `limit.maxBytes` the file is sized on its open handle and refused (WorkBudgetError) before
 * any of it is read: `limit.what` names it in the message.
 */
async function readEvidenceFile(roots, file, encoding, limit = {}) {
  const filename = resolveAttachmentPath(roots, file);
  const before = fs.lstatSync(filename);
  let handle;
  try {
    handle = await fs.promises.open(filename,
      fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
  } catch (error) {
    if (error.code === 'ELOOP') throw new UnsafeEvidenceError('evidence became a symbolic link');
    throw error;
  }
  try {
    const after = await handle.stat();
    if (!after.isFile() || after.nlink !== 1 || before.dev !== after.dev || before.ino !== after.ino) {
      throw new UnsafeEvidenceError('evidence file changed during read');
    }
    assertFileSize(after.size, limit);
    return await handle.readFile(encoding);
  } finally {
    await handle.close();
  }
}

function assertFileSize(size, { maxBytes, what = 'a file' } = {}) {
  if (Number.isFinite(maxBytes) && size > maxBytes) {
    throw new WorkBudgetError(`${what} is ${size} bytes (at most ${maxBytes})`);
  }
}

/**
 * The text of one evidence file, sized before it is read (see readEvidenceFile). Synchronous, for
 * the checks that run in order on one archive. A missing file is ENOENT, as from fs.
 */
function readEvidenceTextSync(root, filename, limit = {}) {
  const target = resolveEvidenceFile(root, filename);
  let fd;
  try {
    fd = fs.openSync(target, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
  } catch (error) {
    if (error.code === 'ELOOP') throw new UnsafeEvidenceError('evidence became a symbolic link');
    throw error;
  }
  try {
    const stat = fs.fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1) throw new UnsafeEvidenceError('evidence file changed during read');
    assertFileSize(stat.size, limit);
    return fs.readFileSync(fd, 'utf8');
  } finally {
    fs.closeSync(fd);
  }
}

let cidModule;
async function assertBareCID(value) {
  // The lexical check rules out URI fragments, paths, whitespace and percent
  // escapes; the CID library checks the entire multibase/multihash structure.
  if (typeof value !== 'string' || value.length > 512 || !/^[A-Za-z0-9]+$/.test(value)) {
    throw new UnsafeEvidenceError('expected a bare CID, without a path, query or fragment', { deterministic: true });
  }
  cidModule ||= import('multiformats/cid');
  const { CID } = await cidModule;
  try {
    CID.parse(value);
  } catch {
    throw new UnsafeEvidenceError('invalid CID', { deterministic: true });
  }
}

/** Preflight ALL references before common can read or download any of them. */
async function assertManifestReferences(manifest, root, budget = workBudgetFromEnv()) {
  if (!manifest || typeof manifest !== 'object') return; // schema validation remains common's job
  // Each hash reference is one download that common makes while parsing, before the attachment
  // budget is checked (services/aiClient.js), and one that is not pinned is retried for a minute. A
  // manifest may list no more of them than the attachments a run may read (review 2026-12-02: 1,000
  // references to a CID nobody pinned held an evaluation slot for 17 hours).
  let hashReferences = 0;
  for (const key of ['additional', 'support']) {
    if (!Array.isArray(manifest[key])) continue;
    for (const file of manifest[key]) if (file && typeof file === 'object' && file.hash !== undefined) hashReferences++;
  }
  if (hashReferences > budget.maxAttachments) {
    throw new WorkBudgetError(`the manifest references ${hashReferences} files by hash (at most ${budget.maxAttachments})`);
  }
  const sections = [
    ['primary', [manifest.primary]],
    ['additional', Array.isArray(manifest.additional) ? manifest.additional : []],
    ['support', Array.isArray(manifest.support) ? manifest.support : []]
  ];
  for (const [section, files] of sections) {
    for (const file of files) {
      if (!file || typeof file !== 'object') continue;
      if (Object.prototype.hasOwnProperty.call(file, 'path')) {
        throw new UnsafeEvidenceError('manifest entries cannot supply internal file paths', { deterministic: true });
      }
      if (file.filename !== undefined) resolveEvidenceFile(root, file.filename, { allowMissing: true });
      if (file.hash !== undefined) {
        const cid = typeof file.hash === 'object' && file.hash !== null ? file.hash.cid : file.hash;
        await assertBareCID(cid);
        // Common currently uses these names for downloads. Prevent a supplied
        // archive from placing a link at a future write destination as well.
        resolveEvidenceFile(root, `${section}_${cid}`, { allowMissing: true });
      }
    }
  }
}

/**
 * Size an archive's primary file before anything reads it whole, and bound its `references` and
 * `outcomes` (utils/workBudget.js). common reads the file with no limit, parses it, prints it and
 * joins a submission's references into every juror's prompt.
 *
 * A primary file named by `hash` is downloaded by common while it parses: with `fetchFromIPFS` it is
 * fetched here first (the handler's cached client, so common's own fetch is then served from memory)
 * and held to the same limits. Without one there is nothing to measure and null is returned.
 *
 * Throws WorkBudgetError over a limit. A fetch failure propagates as it came (transient). Text that
 * is not JSON is returned unparsed: saying so is the schema's job.
 * `role` ('primary' for the requester's package, else a submission) picks the limit on the references together.
 * @returns {Promise<{text: string, parsed?: object}|null>} null when there is no primary file to read
 */
async function assertPrimaryFileBudget(manifest, root, { budget = workBudgetFromEnv(), fetchFromIPFS, role = 'bCID' } = {}) {
  const primary = manifest && typeof manifest === 'object' && !Array.isArray(manifest) ? manifest.primary : null;
  if (!primary || typeof primary !== 'object') return null;
  const limit = { maxBytes: budget.maxPrimaryFileBytes, what: 'the primary file' };
  let text;
  if (typeof primary.filename === 'string') {
    try {
      text = readEvidenceTextSync(root, primary.filename, limit);
    } catch (error) {
      if (error.code === 'ENOENT') return null;
      throw error;
    }
  } else if (primary.hash !== undefined && typeof fetchFromIPFS === 'function') {
    const cid = typeof primary.hash === 'object' && primary.hash !== null ? primary.hash.cid : primary.hash;
    await assertBareCID(cid);
    const data = await fetchFromIPFS(cid);
    if (!Buffer.isBuffer(data)) return null;
    assertFileSize(data.length, limit);
    text = data.toString('utf8');
  } else {
    return null;
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    return { text };
  }
  assertPrimaryContentBudget(parsed, budget, role);
  return { text, parsed };
}

/**
 * The requester's package (and a single-CID archive), before common reads it: manifest.json sized
 * and its references confined, the primary file sized and bounded.
 */
async function assertSafeManifest(root, { budget = workBudgetFromEnv(), fetchFromIPFS } = {}) {
  const text = await readEvidenceFile([root], { filename: 'manifest.json' }, 'utf8',
    { maxBytes: budget.maxManifestBytes, what: 'manifest.json' });
  const manifest = JSON.parse(text);
  await assertManifestReferences(manifest, root, budget);
  await assertPrimaryFileBudget(manifest, root, { budget, fetchFromIPFS, role: 'primary' });
}

/**
 * Inflate every file entry once, counting the bytes and writing nothing, and stop at the cap. The
 * sizes a ZIP declares can be false, and entries may overlap (one compressed run read by many
 * entries), so only the inflated bytes are a bound on what extraction would write to disk.
 */
async function assertInflatedSize(entries, maxBytes) {
  let total = 0;
  for (const entry of entries) {
    if (entry.type === 'Directory') continue;
    await new Promise((resolve, reject) => {
      const stream = entry.stream();
      let done = false;
      const finish = (error) => {
        if (done) return;
        done = true;
        if (error) reject(error); else resolve();
      };
      stream.on('data', (chunk) => {
        total += chunk.length;
        if (total > maxBytes) {
          stream.destroy();
          finish(new WorkBudgetError(`the archive inflates to more than ${maxBytes} bytes`));
        }
      });
      stream.on('error', (error) => finish(unreadableEntry(error) || error));
      stream.on('end', () => finish());
      stream.on('close', () => finish());
    });
  }
}

/**
 * An entry the archive's own bytes make unreadable (a corrupt or truncated deflate stream, an
 * encrypted entry), as a deterministic error: the entries are read from a buffer in memory, so
 * these are no disk or network failure. Anything else is returned as null and stays what it was.
 */
function unreadableEntry(error) {
  const code = error && typeof error.code === 'string' && /^Z_[A-Z_]+$/.test(error.code) ? error.code : null;
  const known = error && ['FILE_ENDED', 'MISSING_PASSWORD', 'BAD_PASSWORD'].includes(error.message) ? error.message : null;
  if (!code && !known) return null;
  return new UnsafeEvidenceError(`a ZIP entry cannot be read (${code || known})`, { deterministic: true });
}

const ZIP_END_RECORD = Buffer.from([0x50, 0x4b, 0x05, 0x06]);
const ZIP64_END_RECORD = Buffer.from([0x50, 0x4b, 0x06, 0x06]);
const ZIP_TAIL_BYTES = 80; // where unzipper looks for the end record
const ZIP_RECORD_MIN_BYTES = 46;    // a central directory record without a name
const MAX_ZIP_RECORDS = 100000;     // @verdikta/common's own ceiling (archiveService.js)

/**
 * The one entry-count limit: the work budget's, and never more than the archive's bytes could hold
 * or than common allows. common 1.10.0-beacon.1 refuses on `min(100000, bytes / 46)` with a plain
 * Error, which is not a verdict; while this check allowed 2,000 whatever the size, a 592-byte
 * archive passed here and failed there, so nodes on different releases answered it differently
 * (review 2026-12-09, M7). Being the smaller of the two, this check always fires first.
 */
function zipEntryLimit(data, maxEntries) {
  return Math.min(maxEntries, MAX_ZIP_RECORDS, Math.floor(data.length / ZIP_RECORD_MIN_BYTES));
}

/**
 * Refuse a ZIP whose zip64 end record declares more entries than the limit, BEFORE unzipper sees it.
 * unzipper makes one promise per declared record before it reads any of them, so a 98-byte file
 * declaring 20,000,000 records ran the process out of memory, and the entry-count check below came
 * too late (review 2026-12-08). An ordinary end record holds at most 65,535, which is harmless.
 *
 * This does not follow unzipper's own arithmetic to the record it will read (a difference would be
 * a way past the check): if any end record in the tail asks for zip64, every zip64 end record
 * signature in the buffer is read as one, and the largest count decides. A stray signature in
 * compressed data can only matter in an archive that asks for zip64, and then only by refusing it.
 */
function assertZipRecordCount(data, maxEntries) {
  if (!Buffer.isBuffer(data)) return;
  const tail = data.subarray(Math.max(0, data.length - ZIP_TAIL_BYTES));
  let zip64 = false;
  for (let at = tail.indexOf(ZIP_END_RECORD); at !== -1 && !zip64; at = tail.indexOf(ZIP_END_RECORD, at + 1)) {
    if (at + 20 > tail.length) break;
    zip64 = tail.readUInt16LE(at + 4) === 0xffff || tail.readUInt16LE(at + 10) === 0xffff
      || tail.readUInt32LE(at + 16) === 0xffffffff;
  }
  if (!zip64) return;
  const limit = zipEntryLimit(data, maxEntries);
  for (let at = data.indexOf(ZIP64_END_RECORD); at !== -1; at = data.indexOf(ZIP64_END_RECORD, at + 1)) {
    if (at + 40 > data.length) break;
    const declared = data.readBigUInt64LE(at + 32);
    if (declared > BigInt(limit)) {
      throw new WorkBudgetError(limit < maxEntries
        ? `the archive declares ${declared} entries, more than its ${data.length} bytes can hold`
        : `the archive declares ${declared} entries (at most ${maxEntries})`);
    }
  }
}

/** A ZIP entry's path: relative, and short enough to exist on disk under the extraction root. */
function assertEntryPath(value) {
  assertRelativePath(value);
  if (Buffer.byteLength(value) > MAX_ENTRY_PATH_BYTES ||
      value.split('/').some((part) => Buffer.byteLength(part) > MAX_ENTRY_NAME_BYTES)) {
    throw new UnsafeEvidenceError(
      `a ZIP entry's path is too long (at most ${MAX_ENTRY_NAME_BYTES} bytes a name, ${MAX_ENTRY_PATH_BYTES} in all)`,
      { deterministic: true });
  }
}

/**
 * What extraction will write, decided from the inspected entries alone and before anything is
 * written: the directories (named, or implied by a file's path) and one entry per file path. A
 * path named twice keeps its last entry, as extraction in entry order always did. A path that is
 * both a file and a directory, or a file entry named like a directory, cannot be written and is a
 * property of the archive (it used to fail in the extractor: an error, not a verdict).
 */
function planExtraction(entries) {
  const directories = new Set();
  const files = new Map();
  for (const entry of entries) {
    assertEntryPath(entry.path);
    const kind = (entry.externalFileAttributes >>> 16) & 0xf000;
    if (kind !== 0 && kind !== 0x8000 && kind !== 0x4000) {
      throw new UnsafeEvidenceError('ZIP links and special files are not allowed', { deterministic: true });
    }
    const parts = entry.path.split('/').filter((part) => part && part !== '.');
    const relative = parts.join('/');
    for (let i = 1; i < parts.length; i++) directories.add(parts.slice(0, i).join('/'));
    if (entry.type === 'Directory') {
      directories.add(relative);
    } else {
      if (entry.path.endsWith('/')) {
        throw new UnsafeEvidenceError('a ZIP file entry is named like a directory', { deterministic: true });
      }
      files.set(relative, entry);
    }
  }
  for (const relative of files.keys()) {
    if (directories.has(relative)) {
      throw new UnsafeEvidenceError('a ZIP path is both a file and a directory', { deterministic: true });
    }
  }
  return { directories: [...directories], files: [...files] };
}

/** Write the planned entries, and nothing else, under `extractPath`. Failures here are the disk's. */
async function writeInspectedEntries(plan, extractPath) {
  await fs.promises.mkdir(extractPath, { recursive: true });
  for (const directory of plan.directories) {
    await fs.promises.mkdir(path.join(extractPath, ...directory.split('/')), { recursive: true });
  }
  for (const [relative, entry] of plan.files) {
    await pipeline(entry.stream(), fs.createWriteStream(path.join(extractPath, ...relative.split('/'))));
  }
}

// The step that writes, reachable for tests (a full disk, an extraction still running at a deadline).
const extraction = { write: writeInspectedEntries };

/**
 * An archive made with a parent folder around everything is read from that folder: the same rule,
 * on the same names, as @verdikta/common's ArchiveService.normalizeExtractedPath, which ran here
 * as part of its extractArchive.
 */
async function normalizeExtractedPath(extractPath) {
  const entries = (await fs.promises.readdir(extractPath, { withFileTypes: true }))
    .filter((entry) => !entry.name.startsWith('.') && !entry.name.startsWith('__MACOSX'));
  if (entries.length === 1 && entries[0].isDirectory()) {
    const nested = path.join(extractPath, entries[0].name);
    try {
      await fs.promises.access(path.join(nested, 'manifest.json'));
      return nested;
    } catch {
      // no manifest.json in the only folder: the archive's root is the root
    }
  }
  return extractPath;
}

/**
 * Inspect ZIP paths/types, entry count and inflated size, then write exactly the inspected entries.
 * `archiveService` is not used to extract (see the top of this file); the parameter stays so that
 * every caller still names the service whose archive this is.
 * @returns {Promise<string>} the directory to read the archive from
 */
async function extractEvidenceArchive(archiveService, data, name, destination, budget = workBudgetFromEnv()) {
  assertZipRecordCount(data, budget.maxArchiveEntries);
  const directory = await unzipper.Open.buffer(data);
  const entryLimit = Buffer.isBuffer(data) ? Math.max(1, zipEntryLimit(data, budget.maxArchiveEntries)) : budget.maxArchiveEntries;
  if (directory.files.length > entryLimit) {
    throw new WorkBudgetError(`the archive has ${directory.files.length} entries (at most ${entryLimit})`);
  }
  const plan = planExtraction(directory.files);
  let declared = 0;
  for (const entry of directory.files) declared += Number(entry.uncompressedSize) || 0;
  if (declared > budget.maxExtractedBytes) {
    throw new WorkBudgetError(`the archive declares ${declared} bytes (at most ${budget.maxExtractedBytes})`);
  }
  await assertInflatedSize(directory.files, budget.maxExtractedBytes);
  // name is supplied by the adapter, never by a manifest. Still reject any
  // path component before it becomes part of a path.
  assertRelativePath(name);
  if (name.includes('/')) throw new UnsafeEvidenceError('invalid archive name');
  const extractPath = path.join(destination, path.basename(name, path.extname(name)));
  await extraction.write(plan, extractPath);
  const extracted = await normalizeExtractedPath(extractPath);
  const realDestination = fs.realpathSync(destination);
  if (!fs.lstatSync(extracted).isDirectory() || !isWithin(realDestination, fs.realpathSync(extracted))) {
    throw new UnsafeEvidenceError('extractor returned a path outside its destination');
  }
  return extracted;
}

module.exports = {
  UnsafeEvidenceError, isUnsafeEvidenceError, assertBareCID, assertRelativePath,
  resolveEvidenceFile, resolveAttachmentPath, readEvidenceFile, readEvidenceTextSync,
  assertManifestReferences, assertSafeManifest, assertPrimaryFileBudget, assertZipRecordCount, extractEvidenceArchive,
  planExtraction, MAX_ENTRY_NAME_BYTES, MAX_ENTRY_PATH_BYTES,
  _extraction: extraction
};
