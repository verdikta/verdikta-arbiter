/**
 * The CID a pinning service gives a small file, computed here without the service.
 *
 * `ipfs add` (and Pinata's pinFileToIPFS with its defaults) stores a file of at most one chunk
 * (262,144 bytes) as a single dag-pb block: a UnixFS "file" node holding the bytes. Its CIDv0 is the
 * base58 of the sha2-256 multihash of that block, so it follows from the bytes alone.
 *
 * Used by the reveal (handlers/evaluateHandler.js): the justification's CID can be put on chain
 * while its upload is still running. A pinning service is free to chunk or encode differently, so
 * the caller trusts this only after seeing it equal the CID an upload returned (calibration).
 */
const crypto = require('crypto');

const MAX_SINGLE_BLOCK_BYTES = 262144;
const B58 = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';

function varint(n) {
  const out = [];
  while (n >= 0x80) { out.push((n & 0x7f) | 0x80); n = Math.floor(n / 128); }
  out.push(n);
  return Buffer.from(out);
}

function base58(bytes) {
  let n = BigInt('0x' + (bytes.toString('hex') || '0'));
  let s = '';
  while (n > 0n) { s = B58[Number(n % 58n)] + s; n /= 58n; }
  for (const b of bytes) { if (b !== 0) break; s = '1' + s; }
  return s;
}

/**
 * @param {Buffer} content the file's bytes
 * @returns {string|null} its CIDv0 as `ipfs add` computes it, or null when the file is empty or
 *   larger than one chunk (several blocks: not computed here)
 */
function singleBlockCidV0(content) {
  if (!Buffer.isBuffer(content) || content.length === 0 || content.length > MAX_SINGLE_BLOCK_BYTES) return null;
  const len = varint(content.length);
  // UnixFS Data { Type = File (2), Data = content, filesize = length }
  const unixfs = Buffer.concat([Buffer.from([0x08, 0x02, 0x12]), len, content, Buffer.from([0x18]), len]);
  // PBNode { Data = unixfs } with no links
  const node = Buffer.concat([Buffer.from([0x0a]), varint(unixfs.length), unixfs]);
  const digest = crypto.createHash('sha256').update(node).digest();
  return base58(Buffer.concat([Buffer.from([0x12, 0x20]), digest]));
}

module.exports = { singleBlockCidV0, MAX_SINGLE_BLOCK_BYTES };
