// Review 2026-12-01: a Chainlink direct-request job handles one request at a time, so with a
// synchronous bridge call a reveal waited behind any commit evaluation of the same job. Commits are
// now answered "pending" and the run resumed when the evaluation is done (services/asyncRuns.js).
const { createAsyncRuns, resumeUrl, maxConcurrentFromEnv } = require('../../services/asyncRuns');

const TASK = '0b7f6d0c-9d1e-4a55-9c3e-3a6f3b0c1d2e';
const URL_OK = `http://localhost:6688/v2/resume/${TASK}`;
const commit = (over = {}) => ({ id: 'job-1', data: { cid: '1:QmQuestion,QmWork', aggId: '0x07' }, responseURL: URL_OK, ...over });
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 20; i++) await tick(); }

function harness({ evaluate, maxConcurrent = 2, responses = [], env = {} } = {}) {
  const patches = [];
  const fetchImpl = jest.fn(async (url, init) => {
    patches.push({ url, method: init.method, body: JSON.parse(init.body) });
    const r = responses.length ? responses.shift() : { ok: true, status: 200 };
    if (r instanceof Error) throw r;
    return { ok: r.ok, status: r.status, text: async () => r.text || '' };
  });
  const runs = createAsyncRuns({ evaluate, maxConcurrent, fetchImpl, sleep: async () => {}, env });
  return { runs, patches, fetchImpl };
}

describe('which requests are answered asynchronously', () => {
  const { runs } = harness({ evaluate: async () => ({}) });
  it('a commit with the node\'s resume address', () => {
    expect(runs.shouldDefer(commit())).toBe(true);
  });
  it('not a reveal, a request without an address, or one with an address that is no resume URL', () => {
    expect(runs.shouldDefer(commit({ data: { cid: '2:' + 'a'.repeat(64), aggId: '0x07' } }))).toBe(false);
    expect(runs.shouldDefer(commit({ responseURL: '' }))).toBe(false);             // no BridgeResponseURL on the node
    expect(runs.shouldDefer(commit({ responseURL: undefined }))).toBe(false);      // a synchronous job
    for (const bad of ['http://localhost:6688/v2/jobs', 'file:///v2/resume/' + TASK, `http://localhost:6688/v2/resume/${TASK}?x=1`,
      `http://user:pw@localhost:6688/v2/resume/${TASK}`, 'http://localhost:6688/v2/resume/not-a-uuid', 'nonsense', 42]) {
      expect(runs.shouldDefer(commit({ responseURL: bad }))).toBe(false);
      expect(resumeUrl(bad, {})).toBeNull();
    }
    expect(runs.shouldDefer({ id: 'x', data: {}, responseURL: URL_OK })).toBe(false);
  });
  it('EA_ASYNC_COMMITS=0 keeps everything synchronous; EA_CHAINLINK_URL replaces the node\'s own address', () => {
    expect(harness({ evaluate: async () => ({}), env: { EA_ASYNC_COMMITS: '0' } }).runs.shouldDefer(commit())).toBe(false);
    expect(resumeUrl(URL_OK, { EA_CHAINLINK_URL: 'http://10.0.0.5:7000/' })).toBe(`http://10.0.0.5:7000/v2/resume/${TASK}`);
    expect(resumeUrl(URL_OK, {})).toBe(URL_OK);
    expect(maxConcurrentFromEnv({})).toBe(6);
    expect(maxConcurrentFromEnv({ EA_MAX_CONCURRENT_EVALUATIONS: '2' })).toBe(2);
    expect(maxConcurrentFromEnv({ EA_MAX_CONCURRENT_EVALUATIONS: '0' })).toBe(6);
  });
});

describe('a deferred commit', () => {
  it('is answered pending at once, evaluated without the address, and resumed with the answer', async () => {
    let release; const seen = [];
    const answer = { jobRunID: 'job-1', statusCode: 200, status: 'success', data: { aggregatedScore: ['123'], justificationCid: '' } };
    const { runs, patches } = harness({ evaluate: async (body) => { seen.push(body); await new Promise((r) => { release = r; }); return answer; } });
    expect(runs.defer(commit())).toEqual({ jobRunID: 'job-1', pending: true });
    await settle();
    expect(seen).toEqual([{ id: 'job-1', data: { cid: '1:QmQuestion,QmWork', aggId: '0x07' } }]);   // no responseURL
    expect(patches).toEqual([]);
    release();
    await settle();
    expect(patches).toEqual([{ url: URL_OK, method: 'PATCH', body: { value: answer } }]);
    expect(runs.stats()).toMatchObject({ deferred: 1, resumed: 1, resumeFailed: 0, running: 0, queued: 0 });
  });

  it('a decline is an answer like any other; an errored evaluation resumes the run with an error', async () => {
    const decline = { jobRunID: 'j', statusCode: 200, status: 'success', data: { aggregatedScore: [2, 1], justificationCid: '' } };
    const a = harness({ evaluate: async () => decline });
    a.runs.defer(commit()); await settle();
    expect(a.patches[0].body).toEqual({ value: decline });

    const b = harness({ evaluate: async () => ({ jobRunID: 'j', statusCode: 500, status: 'errored', error: 'AI node unreachable' }) });
    b.runs.defer(commit()); await settle();
    expect(b.patches[0].body).toEqual({ error: 'AI node unreachable' });

    const c = harness({ evaluate: async () => { throw new Error('boom with internals'); } });
    c.runs.defer(commit()); await settle();
    expect(c.patches[0].body).toEqual({ error: 'Evaluation failed' });
  });

  it('at most maxConcurrent evaluate at once; the rest wait in arrival order', async () => {
    const started = []; const releases = [];
    const { runs } = harness({ maxConcurrent: 2, evaluate: (body) => new Promise((r) => { started.push(body.id); releases.push(() => r({ statusCode: 200 })); }) });
    for (const id of ['a', 'b', 'c', 'd']) runs.defer(commit({ id }));
    await settle();
    expect(started).toEqual(['a', 'b']);
    expect(runs.stats()).toMatchObject({ running: 2, queued: 2, maxQueued: 2 });
    releases[0](); await settle();
    expect(started).toEqual(['a', 'b', 'c']);
    releases[1](); releases[2](); await settle();
    expect(started).toEqual(['a', 'b', 'c', 'd']);
    releases[3](); await settle();
    expect(runs.stats()).toMatchObject({ running: 0, queued: 0, resumed: 4 });
  });

  it('the resume is tried again while the node is unreachable or not ready, and not when the node refuses the run', async () => {
    const down = harness({ evaluate: async () => ({ statusCode: 200 }), responses: [new Error('ECONNREFUSED'), { ok: false, status: 503 }, { ok: true, status: 200 }] });
    down.runs.defer(commit()); await settle(); await settle();
    expect(down.fetchImpl).toHaveBeenCalledTimes(3);
    expect(down.runs.stats()).toMatchObject({ resumed: 1, resumeFailed: 0 });

    const gone = harness({ evaluate: async () => ({ statusCode: 200 }), responses: [{ ok: false, status: 422, text: 'no such run' }] });
    gone.runs.defer(commit()); await settle(); await settle();
    expect(gone.fetchImpl).toHaveBeenCalledTimes(1);
    expect(gone.runs.stats()).toMatchObject({ resumed: 0, resumeFailed: 1 });
  });
});

describe('POST /evaluate', () => {
  const request = require('supertest');
  const { createApp } = require('../../app');
  const TOKEN = process.env.EA_API_TOKEN;
  const post = (app, body) => request(app).post('/evaluate').set('Authorization', `Bearer ${TOKEN}`).send(body);

  it('answers a commit with a resume address "pending", and a reveal or an address-less commit with the result', async () => {
    const evaluate = jest.fn(async (body) => ({ jobRunID: body.id, statusCode: 200, status: 'success', data: { aggregatedScore: ['7'], justificationCid: '' } }));
    const { runs, patches } = harness({ evaluate });
    const app = createApp({ evaluateHandler: evaluate, healthHandler: async () => ({ statusCode: 200 }), asyncRuns: runs });

    const pending = await post(app, commit());
    expect(pending.status).toBe(200);
    expect(pending.body).toEqual({ jobRunID: 'job-1', pending: true });
    await settle();
    expect(patches).toHaveLength(1);
    expect(patches[0].body.value.data.aggregatedScore).toEqual(['7']);

    const reveal = await post(app, commit({ data: { cid: '2:' + 'a'.repeat(64), aggId: '0x07' } }));
    expect(reveal.body.pending).toBeUndefined();
    expect(reveal.body.data.aggregatedScore).toEqual(['7']);
    const sync = await post(app, commit({ responseURL: '' }));
    expect(sync.body.data.aggregatedScore).toEqual(['7']);
    expect(patches).toHaveLength(1);                                // neither was resumed: both were answered in place

    // the credential comes first, as for every request
    expect((await request(app).post('/evaluate').send(commit())).status).toBe(401);
    expect((await request(app).get('/version')).body.asyncEvaluations).toMatchObject({ deferred: 1, resumed: 1 });
  });
});
