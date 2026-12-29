// GET /health and GET /version report the code-review mode, so an operator
// (and the doctor) can see dev trust is on, or refused, without reading env.

jest.mock('../handlers/evaluateHandler', () => {
  const handler = jest.fn(async (body) => ({ jobRunID: body.id, statusCode: 200, status: 'success', data: {} }));
  handler.fetchCache = { stats: () => ({ entries: 0 }) };
  return handler;
});

const supertest = require('supertest');
const { codeReview } = require('@verdikta/common');
const { createApp, createHttpServer, serverTimeoutMs } = require('../app');
const { loadCodeReviewConfig } = require('../codeReview/config');

const DEV_KEY = codeReview.createDevBuilderKey();
const TOKEN = 'runner-token-0123456789abcdef0123456789abcdef';
const DEV_ENV = {
  CODE_REVIEW_ENABLED: 'true',
  CODE_RUNNER_URL: 'http://127.0.0.1:8090',
  CODE_RUNNER_TOKEN: TOKEN,
  CODE_REVIEW_TRUST: 'dev',
  CODE_REVIEW_DEV_KEYS: DEV_KEY.publicKey,
  NETWORK_CHAIN_ID: '84532'
};

afterAll(() => loadCodeReviewConfig({}));

describe('the HTTP server\'s socket timeout (A4b)', () => {
  it('matches the 840 s job timeout by default', () => {
    expect(serverTimeoutMs({})).toBe(840000);
    const server = createHttpServer(createApp(), {});
    expect(server.timeout).toBe(840000);
    expect(server.maxConnections).toBe(1000);
  });

  it('SERVER_TIMEOUT sets it', () => {
    expect(serverTimeoutMs({ SERVER_TIMEOUT: '900000' })).toBe(900000);
    expect(createHttpServer(createApp(), { SERVER_TIMEOUT: '900000' }).timeout).toBe(900000);
  });

  it('a value that is not a number takes the default', () => {
    expect(serverTimeoutMs({ SERVER_TIMEOUT: 'later' })).toBe(840000);
  });
});

describe('GET /health', () => {
  it('reports production trust and code review off by default', async () => {
    loadCodeReviewConfig({});
    const res = await supertest(createApp()).get('/health');
    expect(res.status).toBe(200);
    expect(res.body.status).toBe('ok');
    expect(res.body.codeReview).toMatchObject({ enabled: false, ready: false, trust: 'production' });
  });

  it('shows dev trust when CODE_REVIEW_TRUST=dev is active', async () => {
    loadCodeReviewConfig(DEV_ENV);
    const res = await supertest(createApp()).get('/health');
    expect(res.body.codeReview).toMatchObject({ enabled: true, ready: true, trust: 'dev', devKeyCount: 1, chainId: 84532 });
    expect(JSON.stringify(res.body)).not.toContain(TOKEN);
  });

  it('shows dev trust refused on Base mainnet', async () => {
    loadCodeReviewConfig({ ...DEV_ENV, NETWORK_CHAIN_ID: '8453' });
    const res = await supertest(createApp()).get('/health');
    expect(res.body.codeReview).toMatchObject({ ready: false, trust: 'dev-refused', chainId: 8453 });
  });
});

describe('GET /version', () => {
  it('carries the same code-review block', async () => {
    loadCodeReviewConfig(DEV_ENV);
    const res = await supertest(createApp()).get('/version');
    expect(res.body.service).toBe('verdikta-external-adapter');
    expect(res.body.codeReview).toMatchObject({ trust: 'dev', ready: true });
  });

  // Review 2026-12-09: the endpoint has no credential and the adapter listens on every interface
  // (the Chainlink container reaches it over the host's address). The detail is for the host's own tools.
  it('gives a caller from another host liveness only: no versions, counters or settings', async () => {
    loadCodeReviewConfig(DEV_ENV);
    const res = await supertest(createApp({ isLocalPeer: () => false })).get('/version');
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ service: 'verdikta-external-adapter', status: 'ok' });
  });

  it('tells a local caller by the socket\'s address, never by a header', () => {
    const { isLocalPeer } = require('../app');
    for (const remoteAddress of ['127.0.0.1', '127.8.0.3', '::1', '::ffff:127.0.0.1']) {
      expect(isLocalPeer({ socket: { remoteAddress } })).toBe(true);
    }
    for (const remoteAddress of ['172.17.0.2', '::ffff:172.17.0.2', '10.0.0.5', '203.0.113.9', '2001:db8::1', '1270.0.0.1', '', undefined]) {
      expect(isLocalPeer({ socket: { remoteAddress }, headers: { 'x-forwarded-for': '127.0.0.1' } })).toBe(false);
    }
    expect(isLocalPeer({})).toBe(false);
  });
});

describe('POST /evaluate', () => {
  it('still routes to the handler', async () => {
    const res = await supertest(createApp()).post('/evaluate').set('Authorization', `Bearer ${process.env.EA_API_TOKEN}`).send({ id: 'x', data: { cid: 'Qm' } });
    expect(res.status).toBe(200);
    expect(res.body.jobRunID).toBe('x');
  });
});

// Whether the arbiter can evaluate (health/readiness.js), as the routes show and use it.
describe('readiness in the routes', () => {
  const auth = `Bearer ${process.env.EA_API_TOKEN}`;
  const notReady = {
    status: () => ({ ready: false, enabled: true, reason: 'the AI Node does not answer' }),
    describe: () => ({ ready: false, enabled: true, reason: 'the AI Node does not answer', modelsDown: [] })
  };

  it('GET /health gives only whether it can evaluate; GET /version gives a local caller the reason', async () => {
    expect((await supertest(createApp()).get('/health')).body.ready).toBe(true);          // no readiness state: ready
    const app = createApp({ readiness: notReady, isLocalPeer: () => true });
    const health = (await supertest(app).get('/health')).body;
    expect(health.ready).toBe(false);
    expect(JSON.stringify(health)).not.toMatch(/AI Node/);
    expect((await supertest(app).get('/version')).body.readiness).toMatchObject({ ready: false, reason: 'the AI Node does not answer' });
    const far = createApp({ readiness: notReady, isLocalPeer: () => false });
    expect((await supertest(far).get('/version')).body.readiness).toBeUndefined();
  });

  it('POST /evaluate answers the pause job, behind the service credential, and leaves a health call open', async () => {
    const app = createApp({ readiness: notReady });
    const key = '0x' + '33'.repeat(32);
    const body = { id: 'p', data: { pauseKey: key, paused: false, byNode: false } };
    expect((await supertest(app).post('/evaluate').send(body)).status).toBe(401);
    const res = await supertest(app).post('/evaluate').set('Authorization', auth).send(body);
    expect(res.status).toBe(200);
    expect(res.body.data).toEqual({ act: true, paused: true });
    const call = await supertest(app).post('/evaluate').set('Authorization', auth).send({ id: 'h', data: { healthKey: key, head: key } });
    expect(call.body.data).toEqual({ answer: false, reason: 'not ready: the AI Node does not answer' });
  });
});
