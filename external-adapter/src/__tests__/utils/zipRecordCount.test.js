/**
 * A ZIP's zip64 end record can declare any number of entries, and unzipper makes one promise per
 * declared entry before it reads one: 98 bytes declaring 20,000,000 ran the process out of memory.
 * The count is checked before unzipper sees the bytes (review 2026-12-08).
 */
const AdmZip = require('adm-zip');
const { assertZipRecordCount, extractEvidenceArchive } = require('../../utils/evidenceBoundary');
const { assertArchiveIsZip } = require('../../utils/bcidValidation');
const { isWorkBudgetError } = require('../../utils/workBudget');

/** A zip64 end record, its locator and an end record that asks for zip64: 98 bytes, no entries. */
function zip64Declaring(records, { prefix = Buffer.alloc(0) } = {}) {
  const rec = Buffer.alloc(56);
  rec.writeUInt32LE(0x06064b50, 0);
  rec.writeBigUInt64LE(44n, 4);
  rec.writeBigUInt64LE(BigInt(records), 24);
  rec.writeBigUInt64LE(BigInt(records), 32);
  rec.writeBigUInt64LE(BigInt(prefix.length), 48);
  const loc = Buffer.alloc(20);
  loc.writeUInt32LE(0x07064b50, 0);
  loc.writeBigUInt64LE(BigInt(prefix.length), 8);
  loc.writeUInt32LE(1, 16);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(0xffff, 8);
  end.writeUInt16LE(0xffff, 10);
  end.writeUInt32LE(0xffffffff, 12);
  end.writeUInt32LE(0xffffffff, 16);
  return Buffer.concat([prefix, rec, loc, end]);
}

describe('assertZipRecordCount', () => {
  it('refuses a zip64 end record declaring more entries than the limit', () => {
    expect(() => assertZipRecordCount(zip64Declaring(20000000), 2000)).toThrow(/declares 20000000 entries \(at most 2000\)/);
    try { assertZipRecordCount(zip64Declaring(2001), 2000); } catch (err) { expect(isWorkBudgetError(err)).toBe(true); }
    expect.assertions(2);
  });

  it('refuses it wherever the zip64 record sits in the buffer', () => {
    expect(() => assertZipRecordCount(zip64Declaring(5000000, { prefix: Buffer.alloc(300000, 7) }), 2000)).toThrow(/declares 5000000/);
  });

  it('lets a count within the limit, an ordinary ZIP and a non-ZIP through', () => {
    expect(() => assertZipRecordCount(zip64Declaring(2000), 2000)).not.toThrow();
    const zip = new AdmZip();
    zip.addFile('manifest.json', Buffer.from('{}'));
    expect(() => assertZipRecordCount(zip.toBuffer(), 2000)).not.toThrow();
    expect(() => assertZipRecordCount(Buffer.from('# just markdown'), 2000)).not.toThrow();
    expect(() => assertZipRecordCount(Buffer.alloc(0), 2000)).not.toThrow();
  });

  it('ignores a zip64 signature in a ZIP whose end record does not ask for zip64', () => {
    const zip = new AdmZip();
    zip.addFile('data.bin', zip64Declaring(20000000).subarray(0, 56));
    zip.getEntry('data.bin').header.method = 0; // stored, so the bytes appear as they are
    const bytes = zip.toBuffer();
    expect(bytes.includes(Buffer.from([0x50, 0x4b, 0x06, 0x06]))).toBe(true);
    expect(() => assertZipRecordCount(bytes, 2000)).not.toThrow();
  });
});

describe('the callers check before unzipper', () => {
  const big = zip64Declaring(20000000);

  it('extractEvidenceArchive answers at once with a work-budget error', async () => {
    const started = Date.now();
    await expect(extractEvidenceArchive({}, big, 'archive.zip', '/nonexistent')).rejects.toThrow(/declares 20000000 entries/);
    expect(Date.now() - started).toBeLessThan(1000);
  });

  it('assertArchiveIsZip does too (triage turns it into the over-work-limits verdict)', async () => {
    const err = await assertArchiveIsZip(big, { cid: 'QmX', expectedName: 'x' }).catch((e) => e);
    expect(isWorkBudgetError(err)).toBe(true);
  });
});
