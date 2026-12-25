// Review 2026-12-01: a Chainlink direct-request job handles one request at a time, so with a
// synchronous bridge call a reveal waited behind any commit evaluation of the same job. Commits are
// now answered "pending" and the run resumed when the evaluation is done (services/asyncRuns.js).
const { createAsyncRuns, resumeUrl, maxConcurrentFromEnv, maxQueueWaitFromEnv, maxQueuedFromEnv, maxEvaluationFromEnv, maxRoundEvaluationFromEnv } = require('../../services/asyncRuns');

const TASK = '0b7f6d0c-9d1e-4a55-9c3e-3a6f3b0c1d2e';
const URL_OK = `http://localhost:6688/v2/resume/${TASK}`;
const commit = (over = {}) => ({ id: 'job-1', data: { cid: '1:QmQuestion,QmWork', aggId: '0x07' }, responseURL: URL_OK, ...over });
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 20; i++) await tick(); }

function harness({ evaluate, maxConcurrent = 2, responses = [], env = {}, ...more } = {}) {
  const patches = [];
  const fetchImpl = jest.fn(async (url, init) => {
    patches.push({ url, method: init.method, body: JSON.parse(init.body) });
    const r = responses.length ? responses.shift() : { ok: true, status: 200 };
    if (r instanceof Error) throw r;
    return { ok: r.ok, status: r.status, text: async () => r.text || '' };
  });
  const runs = createAsyncRuns({ evaluate, maxConcurrent, fetchImpl, sleep: async () => {}, env, ...more });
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
    expect(maxConcurrentFromEnv({})).toBe(10);                                 // a node has up to 10 jobs
    expect(maxConcurrentFromEnv({ EA_MAX_CONCURRENT_EVALUATIONS: '2' })).toBe(2);
    expect(maxConcurrentFromEnv({ EA_MAX_CONCURRENT_EVALUATIONS: '0' })).toBe(10);
    expect(maxQueueWaitFromEnv({})).toBe(120_000);
    expect(maxQueueWaitFromEnv({ EA_MAX_QUEUE_WAIT_MS: '0' })).toBe(0);         // no limit
    expect(maxQueueWaitFromEnv({ EA_MAX_QUEUE_WAIT_MS: 'soon' })).toBe(120_000);
    expect(maxQueuedFromEnv({})).toBe(100);                                    // ten jobs, 16 rounds of six seats at once
    expect(maxQueuedFromEnv({ EA_MAX_CONCURRENT_EVALUATIONS: '4' })).toBe(40);
    expect(maxQueuedFromEnv({ EA_MAX_QUEUED_EVALUATIONS: '5' })).toBe(5);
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

  // Review 2026-12-01: the queue recorded no arrival time, never gave a request up and had no limit.
  it('the handler is told when the request arrived, not when its slot came free', async () => {
    let clock = 1_000_000;
    const seen = []; const releases = [];
    const { runs } = harness({ maxConcurrent: 1, now: () => clock,
      evaluate: (body, options) => new Promise((r) => { seen.push([body.id, options.receivedAt]); releases.push(() => r({ statusCode: 200 })); }) });
    runs.defer(commit({ id: 'a' }));
    clock += 5_000; runs.defer(commit({ id: 'b' }));
    clock += 60_000; releases[0](); await settle();                          // b starts 60 s after it arrived
    expect(seen).toEqual([['a', 1_000_000], ['b', 1_005_000]]);
    releases[1](); await settle();
  });

  it('a request that waited past the limit is not evaluated: its run is resumed with an error, and the next one starts', async () => {
    let clock = 0;
    const started = []; const releases = [];
    const { runs, patches } = harness({ maxConcurrent: 1, maxQueueWaitMs: 120_000, now: () => clock,
      evaluate: (body) => new Promise((r) => { started.push(body.id); releases.push(() => r({ statusCode: 200, data: { ok: body.id } })); }) });
    runs.defer(commit({ id: 'a' }));
    runs.defer(commit({ id: 'old', responseURL: URL_OK.replace(/.$/, 'f') }));
    clock = 100_000; runs.defer(commit({ id: 'fresh' }));
    clock = 120_001; releases[0](); await settle();                          // 'old' has waited 120.001 s, 'fresh' 20 s
    expect(started).toEqual(['a', 'fresh']);
    const lost = patches.find((p) => p.url.endsWith('f'));
    expect(lost.body).toEqual({ error: expect.stringMatching(/waited too long/) });
    expect(runs.stats()).toMatchObject({ expired: 1, running: 1, queued: 0 });
    releases[1](); await settle();
    expect(runs.stats()).toMatchObject({ expired: 1, resumed: 3, running: 0 });
  });

  it('exactly at the limit a request still runs, and with the limit at 0 it never expires', async () => {
    for (const [limit, wait, runsIt] of [[120_000, 120_000, true], [0, 10_000_000, true], [120_000, 120_001, false]]) {
      let clock = 0; const started = []; const releases = [];
      const { runs } = harness({ maxConcurrent: 1, maxQueueWaitMs: limit, now: () => clock,
        evaluate: (body) => new Promise((r) => { started.push(body.id); releases.push(() => r({ statusCode: 200 })); }) });
      runs.defer(commit({ id: 'a' })); runs.defer(commit({ id: 'b' }));
      clock = wait; releases[0](); await settle();
      expect(started.includes('b')).toBe(runsIt);
      if (runsIt) { releases[1](); await settle(); }
    }
  });

  it('a full queue refuses a commit at once; a free slot or a free place takes it again', async () => {
    const releases = [];
    const { runs } = harness({ maxConcurrent: 1, maxQueued: 2, evaluate: () => new Promise((r) => { releases.push(() => r({ statusCode: 200 })); }) });
    expect(runs.defer(commit({ id: 'a' }))).toEqual({ jobRunID: 'a', pending: true });   // runs
    expect(runs.defer(commit({ id: 'b' }))).not.toBeNull();                                // waits
    expect(runs.defer(commit({ id: 'c' }))).not.toBeNull();                                // waits
    expect(runs.defer(commit({ id: 'd' }))).toBeNull();                                    // refused
    expect(runs.stats()).toMatchObject({ running: 1, queued: 2, refused: 1, deferred: 3, maxQueued: 2 });
    releases[0](); await settle();
    expect(runs.defer(commit({ id: 'e' }))).not.toBeNull();
    for (let i = 1; i < 4; i++) { releases[i](); await settle(); }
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

  // Review 2026-12-02: an evaluation had no deadline. A manifest that kept the adapter fetching held
  // its slot for hours, and ten such requests stopped every commit on the node.
  it('an evaluation that has not answered by its deadline is given up: the run is resumed with an error and the slot is freed', async () => {
    let clock = 1_000_000;
    const seen = []; const releases = [];
    const { runs, patches } = harness({ maxConcurrent: 1, maxEvaluationMs: 40, now: () => clock,
      evaluate: (body, options) => new Promise((r) => {
        seen.push([body.id, options.deadlineAt]);
        if (body.id === 'stuck') releases.push(() => r({ statusCode: 200, data: body.id }));
        else r({ statusCode: 200, data: body.id });
      }) });
    runs.defer(commit({ id: 'stuck' }));
    runs.defer(commit({ id: 'next' }));
    expect(seen).toEqual([['stuck', 1_000_040]]);                             // told its deadline: arrival + the limit
    await new Promise((r) => setTimeout(r, 120)); await settle();
    expect(patches[0].body).toEqual({ error: 'The evaluation took too long' });
    expect(seen.map((s) => s[0])).toEqual(['stuck', 'next']);                 // the slot went to the next request
    expect(patches[1].body).toEqual({ value: { statusCode: 200, data: 'next' } });
    expect(runs.stats()).toMatchObject({ running: 0, resumed: 2, timedOut: 1, maxEvaluationMs: 40 });
    releases[0](); await settle();                                            // the late answer is dropped
    expect(patches).toHaveLength(2);
  });

  it('EA_MAX_EVALUATION_MS: 900 s by default, 0 for no limit', () => {
    expect(maxEvaluationFromEnv({})).toBe(900_000);
    expect(maxEvaluationFromEnv({ EA_MAX_EVALUATION_MS: '0' })).toBe(0);
    expect(maxEvaluationFromEnv({ EA_MAX_EVALUATION_MS: '120000' })).toBe(120_000);
    expect(maxEvaluationFromEnv({ EA_MAX_EVALUATION_MS: 'never' })).toBe(900_000);
  });

  // Dispatcher TODO item 16: a ceiling raised alone must not be cut by this limit.
  it('a request that carries its round\'s deadline may take CODE_REVIEW_MAX_DEADLINE_MS (7,140 s by default) plus the commit reserve and a minute; one without keeps EA_MAX_EVALUATION_MS; 0 stays no limit', () => {
    expect(maxEvaluationFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '3000000' })).toBe(900_000);
    expect(maxRoundEvaluationFromEnv({})).toBe(7_260_000);
    expect(maxRoundEvaluationFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '780000' })).toBe(900_000);
    expect(maxRoundEvaluationFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '3000000' })).toBe(3_120_000);
    expect(maxRoundEvaluationFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '3000000', EA_MAX_EVALUATION_MS: '5000000' })).toBe(5_000_000);
    expect(maxRoundEvaluationFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '3000000', EA_MAX_EVALUATION_MS: '0' })).toBe(0);
    expect(maxRoundEvaluationFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: 'long' })).toBe(7_260_000);
  });

  it('a long round: the evaluation is not given up at EA_MAX_EVALUATION_MS, only at the round\'s deadline or the long limit', async () => {
    let clock = 1_800_000_000_000;
    let release;
    const { runs, patches } = harness({ maxConcurrent: 1, maxEvaluationMs: 40, maxRoundEvaluationMs: 5_000, now: () => clock,
      evaluate: () => new Promise((r) => { release = () => r({ statusCode: 200, data: 'late but in time' }); }) });
    runs.defer(commit({ id: 'review', data: { cid: '1:QmQuestion,QmWork', aggId: '0x07', request: { deadline: 1_800_007_200 } } }));
    await new Promise((r) => setTimeout(r, 120)); await settle();
    expect(patches).toHaveLength(0);                       // past the 40 ms limit, and still running
    release(); await settle();
    expect(patches[0].body).toEqual({ value: { statusCode: 200, data: 'late but in time' } });
    expect(runs.stats()).toMatchObject({ timedOut: 0, resumed: 1 });
  });

  it('the round\'s deadline, when the request carries one, ends an evaluation before the limit does; the handler is told it and that the commit is deferred', async () => {
    let clock = 1_800_000_000_000;
    const seen = [];
    const { runs, patches } = harness({ maxConcurrent: 2, maxEvaluationMs: 900_000, now: () => clock,
      evaluate: (body, options) => new Promise((r) => {
        seen.push([body.id, options.deadlineAt, options.deferred, options.receivedAt]);
        if (body.id !== 'stuck') r({ statusCode: 200, data: body.id });
      }) });
    const withDeadline = (id, seconds) => commit({ id, data: { cid: '1:QmQuestion,QmWork', aggId: '0x07', request: { deadline: seconds } } });
    runs.defer(withDeadline('long', 1_800_007_200));     // a two-hour round: downloads keep the 900 s limit
    runs.defer(withDeadline('short', 1_800_000_300));    // 300 s left: the round's deadline comes first
    await settle();
    expect(seen).toEqual([['long', clock + 900_000, true, clock], ['short', 1_800_000_300_000, true, clock]]);
    expect(patches.map((p) => p.body)).toEqual([{ value: { statusCode: 200, data: 'long' } }, { value: { statusCode: 200, data: 'short' } }]);
    clock += 1000;
    runs.defer(withDeadline('stuck', 1_800_000_001));    // its round ends now: given up at once
    await new Promise((r) => setTimeout(r, 50)); await settle();
    expect(patches[2].body).toEqual({ error: 'The evaluation took too long' });
    expect(runs.stats()).toMatchObject({ running: 0, timedOut: 1 });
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

  it('answers 503 when every slot is busy and the queue is full; a reveal is still answered', async () => {
    const releases = [];
    const evaluate = jest.fn((body) => (String(body.data.cid).startsWith('2:')
      ? Promise.resolve({ jobRunID: body.id, statusCode: 200, data: { aggregatedScore: ['7'] } })
      : new Promise((r) => { releases.push(() => r({ statusCode: 200 })); })));
    const { runs } = harness({ evaluate, maxConcurrent: 1, maxQueued: 1 });
    const app = createApp({ evaluateHandler: evaluate, healthHandler: async () => ({ statusCode: 200 }), asyncRuns: runs });
    expect((await post(app, commit({ id: 'a' }))).body.pending).toBe(true);
    expect((await post(app, commit({ id: 'b' }))).body.pending).toBe(true);
    const full = await post(app, commit({ id: 'c' }));
    expect(full.status).toBe(503);
    expect(full.body).toMatchObject({ jobRunID: 'c', status: 'errored', statusCode: 503 });
    expect((await post(app, commit({ data: { cid: '2:' + 'a'.repeat(64), aggId: '0x07' } }))).body.data.aggregatedScore).toEqual(['7']);
    for (let i = 0; i < 2; i++) { releases[i](); await settle(); }
    expect(runs.stats()).toMatchObject({ refused: 1, resumed: 2, running: 0, queued: 0 });
  });
});
