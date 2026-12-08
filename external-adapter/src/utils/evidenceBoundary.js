/**
 * Filesystem admission boundary around @verdikta/common's evidence processing.
 * Common still owns archive extraction, manifest schemas and parsing. Until it
 * provides confinement itself, check inputs BEFORE calling it, and check files
 * again when constructing the AI payload. No paths from evidence are trusted.
 */
const fs = require('fs');
const path = require('path');
const unzipper = require('unzipper');
const { WorkBudgetError, workBudgetFromEnv } = require('./workBudget');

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
    if (stat.isSymbolicLink() || (i < parts.length - 1 ? !stat.isDirectory() : !stat.isFile()) ||
        (stat.isFile() && stat.nlink !== 1)) {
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

/** Final read boundary: do not follow a swapped leaf or open a FIFO/device. */
async function readEvidenceFile(roots, file, encoding) {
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
    return await handle.readFile(encoding);
  } finally {
    await handle.close();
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

async function assertSafeManifest(root) {
  const text = await readEvidenceFile([root], { filename: 'manifest.json' }, 'utf8');
  await assertManifestReferences(JSON.parse(text), root);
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
      stream.on('error', (error) => finish(error));
      stream.on('end', () => finish());
      stream.on('close', () => finish());
    });
  }
}

const ZIP_END_RECORD = Buffer.from([0x50, 0x4b, 0x05, 0x06]);
const ZIP64_END_RECORD = Buffer.from([0x50, 0x4b, 0x06, 0x06]);
const ZIP_TAIL_BYTES = 80; // where unzipper looks for the end record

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
  for (let at = data.indexOf(ZIP64_END_RECORD); at !== -1; at = data.indexOf(ZIP64_END_RECORD, at + 1)) {
    if (at + 40 > data.length) break;
    const declared = data.readBigUInt64LE(at + 32);
    if (declared > BigInt(maxEntries)) {
      throw new WorkBudgetError(`the archive declares ${declared} entries (at most ${maxEntries})`);
    }
  }
}

/** Inspect ZIP paths/types, entry count and inflated size before letting the shared extractor touch the disk. */
async function extractEvidenceArchive(archiveService, data, name, destination, budget = workBudgetFromEnv()) {
  assertZipRecordCount(data, budget.maxArchiveEntries);
  const directory = await unzipper.Open.buffer(data);
  if (directory.files.length > budget.maxArchiveEntries) {
    throw new WorkBudgetError(`the archive has ${directory.files.length} entries (at most ${budget.maxArchiveEntries})`);
  }
  let declared = 0;
  for (const entry of directory.files) {
    declared += Number(entry.uncompressedSize) || 0;
    assertRelativePath(entry.path);
    const kind = (entry.externalFileAttributes >>> 16) & 0xf000;
    if (kind !== 0 && kind !== 0x8000 && kind !== 0x4000) {
      throw new UnsafeEvidenceError('ZIP links and special files are not allowed', { deterministic: true });
    }
  }
  if (declared > budget.maxExtractedBytes) {
    throw new WorkBudgetError(`the archive declares ${declared} bytes (at most ${budget.maxExtractedBytes})`);
  }
  await assertInflatedSize(directory.files, budget.maxExtractedBytes);
  // name is supplied by the adapter, never by a manifest. Still reject any
  // path component before it reaches common's path construction.
  assertRelativePath(name);
  if (name.includes('/')) throw new UnsafeEvidenceError('invalid archive name');
  const extracted = await archiveService.extractArchive(data, name, destination);
  const realDestination = fs.realpathSync(destination);
  if (!fs.lstatSync(extracted).isDirectory() || !isWithin(realDestination, fs.realpathSync(extracted))) {
    throw new UnsafeEvidenceError('extractor returned a path outside its destination');
  }
  return extracted;
}

module.exports = {
  UnsafeEvidenceError, isUnsafeEvidenceError, assertBareCID, assertRelativePath,
  resolveEvidenceFile, resolveAttachmentPath, readEvidenceFile,
  assertManifestReferences, assertSafeManifest, assertZipRecordCount, extractEvidenceArchive
};
