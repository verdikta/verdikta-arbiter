'use strict';

/**
 * A local IPFS for the claim suite: what @verdikta/common's real client asks of a
 * gateway and of Pinata, on loopback, with no key that means anything.
 *
 *   GET  /ipfs/<cid>                 the bytes, or 404
 *   GET  /ipfs/<cid>?format=car      the file's blocks as a CAR, as a trustless gateway serves them, so
 *                                    the client can check a file of more than one block against its CID
 *   POST /pinning/pinFileToIPFS      multipart "file", Authorization: Bearer <pinKey>; answers { IpfsHash }
 *
 * CIDs are real CIDv0s of the bytes. The EA is pointed here with IPFS_GATEWAY and
 * IPFS_PINNING_SERVICE. The client falls through to the public gateways on a miss, so
 * misses are counted, and a scenario that had any fails: none can pass by reaching the
 * network.
 */

const http = require('http');
const crypto = require('crypto');
const Hash = require('ipfs-only-hash');

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

/** The first part's bytes of a multipart body, or null. Binary safe. */
function firstPart(body, contentType) {
  const m = /boundary="?([^";]+)"?/i.exec(contentType || '');
  if (!m) return null;
  const delimiter = Buffer.from(`--${m[1]}`);
  const open = body.indexOf(delimiter);
  if (open < 0) return null;
  const headersEnd = body.indexOf('\r\n\r\n', open);
  if (headersEnd < 0) return null;
  const start = headersEnd + 4;
  const close = body.indexOf(Buffer.concat([Buffer.from('\r\n'), delimiter]), start);
  if (close < 0) return null;
  return body.subarray(start, close);
}

const CHUNK = 262144; // the importer's default chunk size
const MAX_LINKS = 174; // and its default links per node: one root over the leaves up to 174 chunks

function varint(n) {
  const out = [];
  let v = n;
  while (v >= 0x80) {
    out.push((v % 0x80) | 0x80);
    v = Math.floor(v / 0x80);
  }
  out.push(v);
  return Buffer.from(out);
}
const field = (tag, bytes) => Buffer.concat([Buffer.from([tag]), varint(bytes.length), bytes]);
const multihash = (block) => Buffer.concat([Buffer.from([0x12, 0x20]), crypto.createHash('sha256').update(block).digest()]);

/**
 * The blocks of a file as the default importer makes them for a CIDv0 (dag-pb, UnixFS leaves of
 * 256 KiB, one root), root first, as a CARv1. Null when the root is not `cid`: a file past one
 * root's links, which this local IPFS then serves in the plain form only.
 * @param {string} cid
 * @param {Buffer} bytes
 * @returns {Buffer|null}
 */
function carOf(cid, bytes) {
  const leaves = [];
  for (let at = 0; at < bytes.length || at === 0; at += CHUNK) {
    const data = bytes.subarray(at, at + CHUNK);
    const unixfs = Buffer.concat([Buffer.from([0x08, 0x02]), data.length ? field(0x12, data) : Buffer.alloc(0), Buffer.from([0x18]), varint(data.length)]);
    leaves.push({ size: data.length, block: field(0x0a, unixfs) });
  }
  if (leaves.length > MAX_LINKS) return null;
  const blocks = [];
  if (leaves.length === 1) {
    blocks.push({ hash: multihash(leaves[0].block), block: leaves[0].block });
  } else {
    const hashed = leaves.map((leaf) => ({ ...leaf, hash: multihash(leaf.block) }));
    const links = hashed.map((leaf) => field(0x12, Buffer.concat([field(0x0a, leaf.hash), Buffer.from([0x12, 0x00, 0x18]), varint(leaf.block.length)])));
    const unixfs = Buffer.concat([Buffer.from([0x08, 0x02, 0x18]), varint(bytes.length), ...hashed.map((leaf) => Buffer.concat([Buffer.from([0x20]), varint(leaf.size)]))]);
    const root = Buffer.concat([...links, field(0x0a, unixfs)]);
    blocks.push({ hash: multihash(root), block: root }, ...hashed);
  }
  if (bs58(blocks[0].hash) !== cid) return null;
  // {roots: [cid], version: 1} in DAG-CBOR; a CID is tag 42 over 0x00 and its bytes
  const header = Buffer.concat([Buffer.from('a165726f6f747381d82a582300', 'hex'), blocks[0].hash, Buffer.from('6776657273696f6e01', 'hex')]);
  header[0] = 0xa2;
  const parts = [varint(header.length), header];
  for (const { hash, block } of blocks) parts.push(varint(hash.length + block.length), hash, block);
  return Buffer.concat(parts);
}

const B58 = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';
function bs58(buffer) {
  let n = BigInt(`0x${buffer.toString('hex')}`);
  let out = '';
  while (n > 0n) {
    out = B58[Number(n % 58n)] + out;
    n /= 58n;
  }
  return out;
}

/**
 * @param {{ pinKey: string }} o
 * @returns {Promise<{ url: string, put: (b: Buffer) => Promise<string>, get: (cid: string) => Buffer|undefined,
 *   fetches: string[], misses: string[], pins: string[], close: () => Promise<void> }>}
 */
async function startLocalIpfs({ pinKey }) {
  const store = new Map();
  const fetches = [];
  const misses = [];
  const pins = [];

  const put = async (bytes) => {
    const cid = await Hash.of(bytes);
    store.set(cid, Buffer.from(bytes));
    return cid;
  };

  const server = http.createServer((req, res) => {
    const reply = (status, body, type = 'application/json') => {
      const payload = Buffer.isBuffer(body) ? body : Buffer.from(JSON.stringify(body));
      res.writeHead(status, { 'content-type': type, 'content-length': payload.length });
      res.end(payload);
    };
    const handle = async () => {
      const url = new URL(req.url, 'http://local');
      const fetched = /^\/ipfs\/([^/]+)$/.exec(url.pathname);
      if (req.method === 'GET' && fetched) {
        const bytes = store.get(fetched[1]);
        if (!bytes) {
          misses.push(fetched[1]);
          return reply(404, { error: 'not on this local IPFS' });
        }
        fetches.push(fetched[1]);
        const wantsCar = url.searchParams.get('format') === 'car' || /application\/vnd\.ipld\.car/.test(req.headers.accept || '');
        const car = wantsCar ? carOf(fetched[1], bytes) : null;
        if (car) return reply(200, car, 'application/vnd.ipld.car; version=1');
        return reply(200, bytes, 'application/octet-stream');
      }
      if (req.method === 'POST' && url.pathname === '/pinning/pinFileToIPFS') {
        if (req.headers.authorization !== `Bearer ${pinKey}`) return reply(401, { error: 'wrong or no pinning key' });
        const part = firstPart(await readBody(req), req.headers['content-type']);
        if (!part) return reply(400, { error: 'not a multipart upload' });
        const cid = await put(part);
        pins.push(cid);
        return reply(200, { IpfsHash: cid, PinSize: part.length, Timestamp: new Date().toISOString() });
      }
      return reply(404, { error: 'no such route' });
    };
    handle().catch((err) => reply(500, { error: err.message }));
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });

  return {
    url: `http://127.0.0.1:${server.address().port}`,
    put,
    get: (cid) => store.get(cid),
    fetches,
    misses,
    pins,
    close: () => new Promise((resolve) => {
      if (server.closeAllConnections) server.closeAllConnections();
      server.close(() => resolve());
    })
  };
}

module.exports = { startLocalIpfs };
