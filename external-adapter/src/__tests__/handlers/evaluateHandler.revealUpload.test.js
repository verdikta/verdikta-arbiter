// Review 2026-12-01: the justification is pinned inside the reveal window (120 s, of which the node
// needs up to about 30 s to see the request). A pinning service slow for 90 s made every promoted
// arbiter miss its reveal: -500 each, and a failed round. The reveal now gives the upload a limited
// time; past it the reveal goes out with the CID computed from the document's bytes, and the upload
// carries on. That CID is trusted only once this process has seen it equal the service's.
// The handler accepts only a real CID from the pinning service (review 2026-12-09): fixtures are CIDs too.
const mockJustificationCid = (label = '') => require('../helpers/cid.cjs')(`justification ${label}`);

const fs = require('fs');
const path = require('path');
const ethers = require('ethers');

jest.mock('../../services/aiClient');
const mockState = {};
jest.mock('@verdikta/common', () => {
  const actual = jest.requireActual('@verdikta/common');
  return {
    ...actual,
    createClient: (cfg) => {
      const client = actual.createClient({ ...cfg, logging: { level: 'error', console: false } });
      client.archiveService.getArchive = jest.fn();
      client.ipfsClient.uploadToIPFS = jest.fn();
      mockState.client = client;
      return client;
    }
  };
});

const cid = require('../helpers/cid.cjs');
const { singleBlockCidV0 } = require('../../utils/localCid');
const FIXTURES = path.join(__dirname, '..', 'integration', 'fixtures', 'bcid');
const PRIMARY = cid('BountyPrimary');
const NOT_JSON = cid('PrimaryNotJson');
const ARCHIVES = { [PRIMARY]: 'bounty-primary.zip', [NOT_JSON]: 'bcid-primary-not-json.zip' };
const AGG = '0x' + '0'.repeat(63) + '9';
const request = (cidString) => ({ id: 'job-1', data: { cid: cidString, aggId: AGG } });
const hex = (commitment) => BigInt(commitment).toString(16).padStart(64, '0');
const storeFile = (commitment) => path.join(process.env.COMMIT_STORE_DIR, `${hex(commitment)}.json`);
const stored = (commitment) => JSON.parse(fs.readFileSync(storeFile(commitment), 'utf8'));
const tick = (ms) => new Promise((r) => setTimeout(r, ms));

/** a fresh process, with a pinning service that behaves as `service(bytes)` says */
function boot(service) {
  let handler;
  jest.isolateModules(() => { handler = require('../../handlers/evaluateHandler'); });
  const { archiveService, ipfsClient } = mockState.client;
  archiveService.getArchive.mockImplementation(async (c) => fs.readFileSync(path.join(FIXTURES, ARCHIVES[c])));
  ipfsClient.uploadToIPFS.mockImplementation(async (file) => service(fs.readFileSync(file)));
  return handler;
}
const faithful = async (bytes) => singleBlockCidV0(bytes);       // what `ipfs add` and Pinata return
async function commit(handler) {
  const res = await handler(request(`1:${PRIMARY},${NOT_JSON}`));
  expect(res.statusCode).toBe(200);
  return res.data.aggregatedScore[0];
}
const reveal = (handler, commitment) => handler(request(`2:${hex(commitment)}`));
function opens(res, commitment) {
  const [, salt] = res.data.justificationCid.split(':');
  const onChain = ethers.utils.keccak256(ethers.utils.defaultAbiCoder.encode(
    ['bytes32', 'address', 'uint256[]', 'uint256'], [AGG, process.env.OPERATOR_ADDR, res.data.aggregatedScore, BigInt('0x' + salt)]));
  return BigInt(onChain).toString() === commitment;
}

beforeEach(() => {
  jest.spyOn(console, 'log').mockImplementation(() => {});
  process.env.EA_REVEAL_UPLOAD_WAIT_MS = '60';
  process.env.EA_BACKGROUND_UPLOAD_GAP_MS = '20';
});
afterEach(() => {
  console.log.mockRestore();
  delete process.env.EA_REVEAL_UPLOAD_WAIT_MS;
  delete process.env.EA_BACKGROUND_UPLOAD_GAP_MS;
});

test('a prompt upload: the reveal carries the service\'s CID, which is the one computed locally', async () => {
  const h = boot(faithful);
  const c = await commit(h);
  const res = await reveal(h, c);
  expect(res.statusCode).toBe(200);
  const entry = stored(c);
  expect(res.data.justificationCid.split(':')[0]).toBe(singleBlockCidV0(Buffer.from(entry.justificationJson)));
  expect(entry.justificationCid).toBe(res.data.justificationCid.split(':')[0]);
  expect(entry.uploadPending).toBeUndefined();
  expect(opens(res, c)).toBe(true);
  expect(h._localCidCalibration).toMatchObject({ trusted: true, checked: 1, mismatches: 0 });
});

test('a slow pinning service does not cost the reveal: it goes out with the local CID and the upload finishes later', async () => {
  let release; let slow = false; let uploads = 0;
  const h = boot(async (bytes) => { uploads++; if (slow) await new Promise((r) => { release = r; }); return singleBlockCidV0(bytes); });
  await reveal(h, await commit(h));                               // one ordinary round calibrates
  expect(h._localCidCalibration.trusted).toBe(true);

  slow = true;
  const c = await commit(h);
  const started = Date.now();
  const res = await reveal(h, c);
  expect(Date.now() - started).toBeLessThan(2000);                 // not the minutes an upload can take
  expect(res.statusCode).toBe(200);
  expect(opens(res, c)).toBe(true);
  let entry = stored(c);
  expect(entry.uploadPending).toBe(true);
  expect(res.data.justificationCid.split(':')[0]).toBe(singleBlockCidV0(Buffer.from(entry.justificationJson)));

  // a second request for the same reveal (a retried run) gets the same answer and starts no second upload
  const again = await reveal(h, c);
  expect(again.data.justificationCid).toBe(res.data.justificationCid);
  expect(uploads).toBe(2);

  release();
  for (let i = 0; i < 100 && stored(c).uploadPending; i++) await tick(10);
  entry = stored(c);
  expect(entry.uploadPending).toBeUndefined();                     // pinned: the same bytes, the same CID
  expect(entry.justificationCid).toBe(res.data.justificationCid.split(':')[0]);
  expect((await reveal(h, c)).data.justificationCid).toBe(res.data.justificationCid);
});

test('an upload that fails after such a reveal is tried again in the background until it lands', async () => {
  let mode = 'ok'; let calls = 0;
  const h = boot(async (bytes) => { calls++; if (mode === 'down') throw new Error('Upload failed with status: 503'); return singleBlockCidV0(bytes); });
  await reveal(h, await commit(h));
  mode = 'down';
  const c = await commit(h);
  const res = await reveal(h, c);
  expect(res.statusCode).toBe(200);
  expect(opens(res, c)).toBe(true);
  expect(stored(c).uploadPending).toBe(true);
  await tick(120);
  const failedTries = calls;
  expect(failedTries).toBeGreaterThan(2);                          // still trying
  mode = 'ok';
  for (let i = 0; i < 100 && stored(c).uploadPending; i++) await tick(10);
  expect(stored(c).uploadPending).toBeUndefined();
  expect(stored(c).justificationCid).toBe(res.data.justificationCid.split(':')[0]);
});

test('before this process has seen its own CID agree with the service, the reveal waits for the upload as before', async () => {
  let release;
  const h = boot(async (bytes) => { await new Promise((r) => { release = r; }); return singleBlockCidV0(bytes); });
  const c = await commit(h);
  let done = false;
  const pending = reveal(h, c).then((r) => { done = true; return r; });
  await tick(250);                                                 // well past EA_REVEAL_UPLOAD_WAIT_MS
  expect(done).toBe(false);
  release();
  const res = await pending;
  expect(res.statusCode).toBe(200);
  expect(stored(c).uploadPending).toBeUndefined();
  expect(opens(res, c)).toBe(true);
});

test('a service that stores the document under another CID is never second-guessed', async () => {
  let release; let slow = false;
  const h = boot(async () => { if (slow) await new Promise((r) => { release = r; }); return mockJustificationCid('another layout'); });
  const first = await commit(h);
  expect((await reveal(h, first)).data.justificationCid.split(':')[0]).toBe(mockJustificationCid('another layout'));
  expect(h._localCidCalibration).toMatchObject({ trusted: false, mismatches: 1 });
  slow = true;
  const c = await commit(h);
  let done = false;
  const pending = reveal(h, c).then((r) => { done = true; return r; });
  await tick(250);
  expect(done).toBe(false);                                        // no local CID: it waits
  release();
  expect((await pending).data.justificationCid.split(':')[0]).toBe(mockJustificationCid('another layout'));
});

test('a failed upload with no reveal sent yet is an error, as before, and the next request tries again', async () => {
  let fail = true;
  const h = boot(async (bytes) => { if (fail) throw new Error('Upload failed with status: 500'); return singleBlockCidV0(bytes); });
  const c = await commit(h);
  const bad = await reveal(h, c);
  expect(bad.statusCode).toBeGreaterThanOrEqual(500);
  expect(stored(c).justificationCid).toBeUndefined();
  fail = false;
  const good = await reveal(h, c);
  expect(good.statusCode).toBe(200);
  expect(opens(good, c)).toBe(true);
});
