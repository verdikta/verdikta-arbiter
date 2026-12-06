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
