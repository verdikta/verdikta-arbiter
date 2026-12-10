// Review 2026-12-01: with every gateway answering at once (429, 503, 404) the common fetch gave up
// in 3 to 5 seconds, and the adapter declined the round at once, for every seat of the node.
const { persistentFetch, persistMsFromEnv, isGatewayTrouble, isFinal } = require('../../services/persistentFetch');
const { declineFor, markFetchFailure, BLAME, MODE } = require('../../utils/decline');

const wrapped = (message, extra = {}) => {
  const cause = Object.assign(new Error(message), extra);
  const e = new Error(`Failed to fetch from IPFS after 3 attempts across 3 gateways: ${message}`);
  if (cause.code) e.code = cause.code;
  e.cause = cause;
  return e;
};

function clock() {
  let t = 0;
  return { now: () => t, sleep: async (ms) => { t += ms; }, at: () => t };
}

describe('persistentFetch', () => {
  it('keeps trying, with backoff, and returns the content when a gateway recovers', async () => {
    const c = clock();
    const waits = [];
    let calls = 0;
    const fetcher = jest.fn(async () => { calls++; if (calls < 5) throw wrapped('HTTP error! status: 429'); return Buffer.from('ok'); });
    const f = persistentFetch(fetcher, { persistMs: 60_000, now: c.now, sleep: async (ms) => { waits.push(ms); await c.sleep(ms); } });
    expect((await f('QmX')).toString()).toBe('ok');
    expect(fetcher).toHaveBeenCalledTimes(5);
    expect(waits).toEqual([2000, 4000, 8000, 10000]);
  });

  it('gives up with the last error once the time is spent, never sleeping past it', async () => {
    const c = clock();
    const fetcher = jest.fn(async () => { throw wrapped('HTTP error! status: 404'); });
    const f = persistentFetch(fetcher, { persistMs: 60_000, now: c.now, sleep: c.sleep });
    await expect(f('QmX')).rejects.toThrow(/status: 404/);
    expect(c.at()).toBe(60_000);
    expect(fetcher.mock.calls.length).toBeGreaterThan(6);
  });

  it('does not retry what retrying cannot change: too large, proven, or a malformed request', async () => {
    for (const e of [wrapped('too large', { code: 'IPFS_TOO_LARGE' }), wrapped('bad', { deterministic: true }), Object.assign(new Error('x'), { proven: true })]) {
      const c = clock();
      const fetcher = jest.fn(async () => { throw e; });
      await expect(persistentFetch(fetcher, { persistMs: 60_000, now: c.now, sleep: c.sleep })('QmX')).rejects.toBe(e);
      expect(fetcher).toHaveBeenCalledTimes(1);
      expect(isFinal(e)).toBe(true);
    }
  });

  it('persistMs 0 is one attempt (the tests\' setting); the default is 60 s', async () => {
    const fetcher = jest.fn(async () => { throw new Error('nope'); });
    await expect(persistentFetch(fetcher, { persistMs: 0 })('QmX')).rejects.toThrow('nope');
    expect(fetcher).toHaveBeenCalledTimes(1);
    expect(persistMsFromEnv({})).toBe(60_000);
    expect(persistMsFromEnv({ EA_FETCH_PERSIST_MS: '0' })).toBe(0);
    expect(persistMsFromEnv({ EA_FETCH_PERSIST_MS: '15000' })).toBe(15_000);
    expect(persistMsFromEnv({ EA_FETCH_PERSIST_MS: 'soon' })).toBe(60_000);
  });
});

describe('declines after a failed fetch', () => {
  it('content the gateways did not find is declined as unreachable, with the blame of its CID', () => {
    expect(declineFor(markFetchFailure(wrapped('HTTP error! status: 404'), 0), {})).toEqual([BLAME.QUESTION, MODE.UNREACHABLE]);
    expect(declineFor(markFetchFailure(wrapped('HTTP error! status: 404'), 1), {})).toEqual([BLAME.SUBMISSION, MODE.UNREACHABLE]);
    expect(declineFor(markFetchFailure(wrapped('HTTP error! status: 410'), 1), {})).toEqual([BLAME.SUBMISSION, MODE.UNREACHABLE]);
  });

  it('a timeout, a failed connection or an unverifiable body is not evidence that the content is absent: nobody is blamed', () => {
    for (const m of ['IPFS fetch timeout', 'The operation was aborted', 'This operation was aborted', 'request to https://ipfs.io/ipfs/QmX failed, reason: connect ECONNREFUSED',
      'socket hang up', 'getaddrinfo EAI_AGAIN gateway.pinata.cloud', 'IPFS fetch budget exhausted', 'IPFS fetch failed', 'Empty response received',
      'gateway did not serve a verifiable form (content-type text/html)', 'Unable to fetch archive from IPFS.']) {
      expect(declineFor(markFetchFailure(wrapped(m), 1), {})).toBeNull();
      expect(declineFor(markFetchFailure(wrapped(m), 0), {})).toBeNull();
    }
    // a 404 from one gateway beside a failing one is not a finding either
    expect(declineFor(markFetchFailure(wrapped('HTTP error! status: 503', { cause: new Error('HTTP error! status: 404') }), 1), {})).toBeNull();
  });

  it('gateways that rate-limit or fail say nothing about the content: the run stays errored, nobody is blamed', () => {
    for (const m of ['HTTP error! status: 429', 'HTTP error! status: 503', 'HTTP error! status: 500', 'Too Many Requests', 'rate limit exceeded']) {
      expect(isGatewayTrouble(wrapped(m))).toBe(true);
      expect(declineFor(markFetchFailure(wrapped(m), 1), {})).toBeNull();
      expect(declineFor(markFetchFailure(wrapped(m), 0), {})).toBeNull();
    }
    expect(isGatewayTrouble(wrapped('HTTP error! status: 404'))).toBe(false);
    expect(isGatewayTrouble(wrapped('archive has 5 files'))).toBe(false);
  });

  it('a size the CID proves is declined as too large, whatever else went wrong; a download that merely passed the cap is not', () => {
    expect(declineFor(markFetchFailure(wrapped('HTTP error! status: 503', { code: 'IPFS_TOO_LARGE', proven: true }), 0), {})).toEqual([BLAME.QUESTION, MODE.TOO_LARGE]);
    expect(declineFor(markFetchFailure(wrapped('HTTP error! status: 503', { code: 'IPFS_TOO_LARGE', proven: true }), 1), {})).toEqual([BLAME.SUBMISSION, MODE.TOO_LARGE]);
    expect(declineFor(markFetchFailure(wrapped('file too large', { code: 'IPFS_TOO_LARGE' }), 1), {})).toBeNull();
    expect(declineFor(markFetchFailure(wrapped('file too large', { code: 'IPFS_TOO_LARGE' }), 0), {})).toBeNull();
  });
});

// Review 2026-12-09, second round (the reviewer's p9.js): common's sweep surfaces only the LAST
// gateway's error, so which gateway happened to be asked last decided whether a hunter was blamed.
describe('a decline needs not-found from every gateway that was asked', () => {
  const IPFSClient = require('@verdikta/common/src/services/ipfsClient.js');
  const { recordGatewayOutcomes } = require('../../services/persistentFetch');
  const quiet = { info() {}, warn() {}, error() {}, debug() {} };
  const CID = 'bafkreigh2akiscaildcqabsyg3dfr6chu3fgpregiymsck7e7aqa4s52zy';
  const [P, I, D] = IPFSClient.DEFAULT_IPFS_GATEWAYS;
  const timeout = () => Object.assign(new Error('The user aborted a request.'), { name: 'AbortError' });

  /** The real client of the pinned common, each gateway answering from `answers` (a status, or an Error to throw). */
  async function failedFetch(answers, { persistMs = 0, rounds = null } = {}) {
    const client = new IPFSClient({ retryOptions: { retries: 1, minTimeout: 1, maxTimeout: 2, factor: 1 }, maxFetchMs: 5000 }, quiet);
    let round = 0;
    client._tryGateway = async ({ gateway }) => {
      const a = (rounds ? rounds[Math.min(round, rounds.length - 1)] : answers)[gateway];
      if (a instanceof Error) throw a;
      if (a === 429) client._cooldownFrom(gateway, { headers: { get: () => '60' } });
      return { error: new Error(`HTTP error! status: ${a}`) };
    };
    const c = clock();
    const fetcher = async (cid) => { try { return await client.fetchFromIPFS(cid); } finally { round++; } };
    const fetch = persistentFetch(fetcher, { persistMs, now: c.now, sleep: c.sleep, recorder: recordGatewayOutcomes(client) });
    const error = await fetch(CID).catch((e) => e);
    // archiveService.getArchive wraps what the client threw
    return Object.assign(new Error('Unable to fetch archive from IPFS.'), { cause: error });
  }
  const decline = (error) => declineFor(markFetchFailure(error, 1), {});

  it('every gateway says 404 (or 410): declined, as before', async () => {
    const error = await failedFetch({ [P]: 404, [I]: 404, [D]: 410 });
    expect(error.cause.gatewayOutcomes.map((o) => o.status)).toEqual([404, 404, 410]);
    expect(error.cause.gatewayOutcomes.map((o) => o.host)).toEqual([P, I, D].map((g) => new URL(g).host));
    expect(decline(error)).toEqual([BLAME.SUBMISSION, MODE.UNREACHABLE]);
  });

  it('the last gateway says 404 or 410 after the others were rate-limited, failed or timed out: nobody is blamed', async () => {
    expect(decline(await failedFetch({ [P]: 429, [I]: 504, [D]: 404 }))).toBeNull();
    const error = await failedFetch({ [P]: 429, [I]: timeout(), [D]: 410 });
    expect(error.cause.message).toMatch(/status: 410/); // all the cause chain says
    expect(error.cause.gatewayOutcomes).toEqual(expect.arrayContaining([{ host: new URL(I).host, code: 'TIMEOUT' }]));
    expect(decline(error)).toBeNull();
    expect(decline(await failedFetch({ [P]: 404, [I]: Object.assign(new Error('connect ECONNREFUSED'), { code: 'ECONNREFUSED' }), [D]: 404 }))).toBeNull();
  });

  it('the order of the gateways no longer matters: trouble last is not a decline either', async () => {
    expect(decline(await failedFetch({ [P]: 404, [I]: 404, [D]: 504 }))).toBeNull();
  });

  it('over the attempts each gateway\'s latest answer counts: a rate-limited gateway that is then skipped stays trouble, one that recovers to 404 does not', async () => {
    const skipped = await failedFetch(null, { persistMs: 3000, rounds: [{ [P]: 429, [I]: 404, [D]: 404 }, { [P]: 404, [I]: 404, [D]: 404 }] });
    // P cools down for 60 s and is not asked again: its last word is the 429
    expect(skipped.cause.gatewayOutcomes.find((o) => o.host === new URL(P).host)).toEqual({ host: new URL(P).host, status: 429 });
    expect(decline(skipped)).toBeNull();
    const recovered = await failedFetch(null, { persistMs: 3000, rounds: [{ [P]: 404, [I]: timeout(), [D]: 404 }, { [P]: 404, [I]: 404, [D]: 404 }] });
    expect(decline(recovered)).toEqual([BLAME.SUBMISSION, MODE.UNREACHABLE]);
  });

  it('common 1.10.0-beacon.2\'s own list (`gateways` on the fetch error) is read the same way; with no list the last error decides, as before', () => {
    const withList = (gateways) => Object.assign(new Error('Unable to fetch archive from IPFS.'), { cause: Object.assign(wrapped('HTTP error! status: 404'), { gateways }) });
    expect(decline(withList([{ host: 'a', status: 404 }, { host: 'b', status: 410 }]))).toEqual([BLAME.SUBMISSION, MODE.UNREACHABLE]);
    expect(decline(withList([{ host: 'a', status: 404 }, { host: 'b', code: 'TIMEOUT' }]))).toBeNull();
    expect(decline(withList([{ host: 'a', status: 404 }, { host: 'b', status: 429 }]))).toBeNull();
    expect(decline(withList([]))).toBeNull();
    expect(decline(wrapped('HTTP error! status: 404'))).toEqual([BLAME.SUBMISSION, MODE.UNREACHABLE]);
    // the list never widens: every gateway 404 in the list, but the chain shows trouble or no not-found
    expect(declineFor(markFetchFailure(Object.assign(wrapped('HTTP error! status: 503'), { gateways: [{ host: 'a', status: 404 }] }), 1), {})).toBeNull();
    expect(declineFor(markFetchFailure(Object.assign(wrapped('socket hang up'), { gateways: [{ host: 'a', status: 404 }] }), 1), {})).toBeNull();
  });

  it('a client without _tryGateway is left alone, and nothing is recorded', () => {
    expect(recordGatewayOutcomes({ fetchFromIPFS() {} })).toBeNull();
    expect(recordGatewayOutcomes(null)).toBeNull();
  });
});
