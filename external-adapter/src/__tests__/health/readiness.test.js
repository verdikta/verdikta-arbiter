// Whether the arbiter can evaluate (health/readiness.js), and what the health and pause handlers do
// with it: no health answer while it cannot, a pause asked for, and both undone when it can again.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { createReadiness, settingsFromEnv, parseClasses } = require('../../health/readiness');
const { createHealthHandler, createPauseHandler, isPauseRequest, isHealthRequest } = require('../../health/healthHandler');
const { createChain } = require('../../health/chainStore');

const CLASS = {
  128: [{ provider: 'openai', model: 'a' }, { provider: 'openai', model: 'b' }, { provider: 'anthropic', model: 'c' }],
  129: [{ provider: 'ollama', model: 'l' }],
};

function setup(overrides = {}) {
  const t = { now: 1_000_000, aiNode: true, down: new Set(), probes: [], probeThrows: false };
  const logs = [];
  const logger = { info: (m) => logs.push(['info', m]), warn: (m) => logs.push(['warn', m]), error: (m) => logs.push(['error', m]) };
  const r = createReadiness({
    settings: { ...settingsFromEnv({ READINESS_CLASSES: '128' }), ...overrides },
    now: () => t.now,
    logger,
    checkAiNode: async () => { if (!t.aiNode) throw new Error('connect ECONNREFUSED'); },
    probeModels: async (models) => {
      t.probes.push(models.map((m) => `${m.provider}:${m.model}`));
      if (t.probeThrows) throw new Error('HTTP 404');
      return models.map((m) => ({ ...m, ok: !t.down.has(`${m.provider}:${m.model}`), error: 'gone' }));
    },
    classModels: (id) => CLASS[id] || null,
  });
  const ticks = async (n, seconds = 30) => { for (let i = 0; i < n; i++) { t.now += seconds * 1000; await r.probeOnce(); } };
  return { r, t, logs, ticks };
}

describe('settings', () => {
  it('reads the classes and the limits, and refuses a class id that is not a number', () => {
    expect(parseClasses(' 128, 131 ,128')).toEqual(['128', '131']);
    expect(parseClasses(undefined)).toEqual([]);
    expect(() => parseClasses('128, core')).toThrow(/"core" is not a class id/);
    expect(settingsFromEnv({})).toMatchObject({ enabled: true, classes: [], strict: false, probeSeconds: 30, modelProbeSeconds: 300, fails: 3, recoveries: 3 });
    expect(settingsFromEnv({ READINESS: 'OFF', READINESS_STRICT: '1', READINESS_PROBE_SECONDS: '1', READINESS_FAILS: '5' }))
      .toMatchObject({ enabled: false, strict: true, probeSeconds: 30, fails: 5 });
  });
});

describe('the AI Node signal', () => {
  it('is lost after three failures in a row and regained after three successes in a row', async () => {
    const { r, t, ticks } = setup({ classes: [] });
    await ticks(3);
    expect(r.status().ready).toBe(true);
    t.aiNode = false;
    await ticks(2);
    expect(r.status().ready).toBe(true);                    // two failures are not enough
    t.aiNode = true; await ticks(1);                        // an answer in between starts the count again
    t.aiNode = false; await ticks(2);
    expect(r.status().ready).toBe(true);
    await ticks(1);
    expect(r.status()).toMatchObject({ ready: false, reason: 'the AI Node does not answer (connect ECONNREFUSED)' });
    t.aiNode = true;
    await ticks(2);
    expect(r.status().ready).toBe(false);
    t.aiNode = false; await ticks(1); t.aiNode = true; await ticks(2);
    expect(r.status().ready).toBe(false);
    await ticks(1);
    expect(r.status()).toEqual({ ready: true, enabled: true, reason: null });
  });

  it('READINESS=off: always ready, nothing probed', async () => {
    const { r, t, ticks } = setup({ enabled: false });
    t.aiNode = false;
    await ticks(10);
    expect(r.status()).toEqual({ ready: true, enabled: false, reason: null });
    expect(t.probes).toEqual([]);
  });
});

describe('the model signal (READINESS_CLASSES)', () => {
  it('probes every model of the classes at the interval, and in between only the providers with a model down', async () => {
    const { t, ticks } = setup();
    await ticks(1);
    expect(t.probes).toEqual([['openai:a', 'openai:b', 'anthropic:c']]);
    await ticks(9);                                         // 300 s have not passed since
    expect(t.probes.length).toBe(1);
    await ticks(1);
    expect(t.probes.length).toBe(2);
    t.down.add('openai:a');
    await ticks(13);                                        // found at the next full probe, then its provider is followed
    expect(t.probes[2]).toEqual(['openai:a', 'openai:b', 'anthropic:c']);
    expect(t.probes.slice(3, 6)).toEqual([['openai:a', 'openai:b'], ['openai:a', 'openai:b'], ['openai:a', 'openai:b']]);
  });

  it('models missing while another of the class answers stay ready, a whole provider too; a class with none left does not', async () => {
    const { r, t, ticks, logs } = setup();
    t.down.add('openai:a');
    await ticks(4);
    expect(r.status().ready).toBe(true);
    expect(r.describe().modelsDown).toEqual([{ model: 'openai:a', error: 'gone' }]);
    expect(logs.some(([, m]) => /openai:a does not answer \(gone\)/.test(m))).toBe(true);
    // a whole provider gone: the other provider's model still answers
    t.down.add('openai:b');
    await ticks(3);
    expect(r.status().ready).toBe(true);
    expect(r.describe().modelsDown.map((m) => m.model)).toEqual(['openai:a', 'openai:b']);
    // no model of the class left: no answer is possible
    t.down.add('anthropic:c');
    await ticks(13);                                        // found at the next full probe, then three failures
    expect(r.status()).toMatchObject({ ready: false, reason: 'class 128: no model answers' });
    t.down.delete('openai:b');
    await ticks(3);
    expect(r.status().ready).toBe(true);
  });

  it('READINESS_STRICT=1: any model down is not ready', async () => {
    const { r, t, ticks } = setup({ strict: true });
    t.down.add('openai:a');
    await ticks(4);
    expect(r.status()).toMatchObject({ ready: false, reason: 'class 128: openai:a does not answer' });
  });

  it('a probe that fails as a whole judges no model, and a class the map does not hold is not probed', async () => {
    const { r, t, ticks, logs } = setup({ classes: ['128', '999'] });
    t.probeThrows = true;
    await ticks(20, 300);
    expect(r.status().ready).toBe(true);
    expect(r.describe()).toMatchObject({ classes: ['128'], unknownClasses: ['999'], modelsProbed: 3, modelsDown: [] });
    expect(logs.some(([, m]) => /the model probe failed: HTTP 404/.test(m))).toBe(true);
    expect(logs.some(([, m]) => /READINESS_CLASSES names 999/.test(m))).toBe(true);
  });

  it('a failed evaluation brings the next probe forward and changes nothing else', async () => {
    const { r, t, ticks } = setup();
    await ticks(1);
    for (let i = 0; i < 50; i++) r.evaluationFailed();      // whatever a requester sends, as often as it likes
    expect(r.status().ready).toBe(true);
    await ticks(1);
    expect(t.probes.length).toBe(2);                        // at the next tick, not 300 s later
    await ticks(1);
    expect(t.probes.length).toBe(2);
    expect(r.status().ready).toBe(true);
  });

  it('the models are not probed while the AI Node does not answer', async () => {
    const { t, ticks } = setup();
    t.aiNode = false;
    await ticks(20, 300);
    expect(t.probes).toEqual([]);
  });
});

describe('coming back', () => {
  it('waits for the deadline of a round whose commit failed, and no longer than three hours', async () => {
    const { r, t, ticks } = setup({ classes: [] });
    t.aiNode = false;
    r.commitFailed(t.now + 20 * 60 * 1000);                 // a round that ends in 20 minutes
    r.commitFailed(t.now + 5 * 60 * 1000);                  // an earlier one does not shorten it
    r.commitFailed(null); r.commitFailed(t.now - 1);        // no deadline, or one that has passed: nothing
    await ticks(3);
    expect(r.status().ready).toBe(false);
    t.aiNode = true;
    await ticks(3);                                         // able again after 3 minutes in all
    const s = r.status();
    expect(s.ready).toBe(false);
    expect(s.reason).toMatch(/^able to evaluate again, waiting \d+ s for the deadline/);
    expect(r.describe().holdUntil).not.toBeNull();
    t.now += 17 * 60 * 1000 + 1000;
    expect(r.status().ready).toBe(true);
    expect(r.describe().holdUntil).toBeNull();
    // a deadline far away is cut to three hours
    t.aiNode = false;
    r.commitFailed(t.now + 100 * 3600 * 1000);
    await ticks(3);
    t.aiNode = true;
    await ticks(3);
    t.now += 3 * 3600 * 1000;
    expect(r.status().ready).toBe(true);
  });

  it('a failed commit while the arbiter stays ready holds nothing back', async () => {
    const { r, t, ticks } = setup({ classes: [] });
    r.commitFailed(t.now + 3600 * 1000);
    await ticks(2);
    expect(r.status().ready).toBe(true);
  });
});

describe('the health handler', () => {
  const key = '0x' + '11'.repeat(32);
  it('leaves a call open while the arbiter is not ready, and answers it when it is', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'readiness-'));
    try {
      const head = createChain(key, { dir, length: 50 });
      let state = { ready: false, reason: 'the AI Node does not answer' };
      const handler = createHealthHandler({ dir, readiness: { status: () => state } });
      const ask = () => handler({ id: 'job', data: { healthKey: key, head } });
      expect((await ask()).data).toEqual({ answer: false, reason: 'not ready: the AI Node does not answer' });
      expect((await ask()).data.answer).toBe(false);        // again and again: nothing was handed out
      state = { ready: true, reason: null };
      const answered = await ask();
      expect(answered.data.answer).toBe(true);
      expect(answered.data.preimage).toMatch(/^0x[0-9a-f]{64}$/);
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
  });
});

describe('the pause handler', () => {
  const key = '0x' + '22'.repeat(32);
  const setupPause = () => {
    const s = { state: { ready: true, enabled: true, reason: null }, now: 0 };
    const handler = createPauseHandler({ readiness: { status: () => s.state }, now: () => s.now });
    const ask = (paused, byNode) => handler({ id: 'job', data: { pauseKey: key, paused, byNode } }).then((r) => r.data);
    return { s, ask, handler };
  };

  it('pauses when not ready and lifts only a node\'s pause when ready', async () => {
    const { s, ask } = setupPause();
    expect(await ask(false, false)).toEqual({ act: false, reason: 'ready' });
    expect(await ask(true, false)).toEqual({ act: false, reason: 'paused by the owner' });   // never the owner's
    expect(await ask(true, true)).toEqual({ act: true, paused: false });
    s.now += 60_000;
    s.state = { ready: false, enabled: true, reason: 'class 128: no model answers' };
    expect(await ask(false, false)).toEqual({ act: true, paused: true });
    expect(await ask(true, true)).toEqual({ act: false, reason: 'already paused' });
    expect(await ask(true, false)).toEqual({ act: false, reason: 'already paused' });
  });

  it('does not ask twice for a change that is still on its way, and asks again after that', async () => {
    const { s, ask } = setupPause();
    s.state = { ready: false, enabled: true, reason: 'x' };
    expect((await ask(false, false)).act).toBe(true);
    s.now += 10_000;
    expect(await ask(false, false)).toEqual({ act: false, reason: 'in flight' });
    s.now += 15_000;
    expect((await ask(false, false)).act).toBe(true);
    // the other direction is not held back by it
    s.state = { ready: true, enabled: true, reason: null };
    expect(await ask(true, true)).toEqual({ act: true, paused: false });
  });

  it('does nothing with the readiness check off or absent, and refuses a malformed question', async () => {
    const off = createPauseHandler({ readiness: { status: () => ({ ready: true, enabled: false, reason: null }) } });
    expect((await off({ id: 'j', data: { pauseKey: key, paused: true, byNode: true } })).data).toEqual({ act: false, reason: 'the readiness check is off' });
    const none = createPauseHandler({});
    expect((await none({ id: 'j', data: { pauseKey: key, paused: true, byNode: true } })).data.act).toBe(false);
    const { handler } = setupPause();
    for (const data of [{ pauseKey: 'x', paused: true, byNode: true }, { pauseKey: key, paused: 'true', byNode: true }, { pauseKey: key, paused: true }]) {
      expect(await handler({ id: 'j', data })).toMatchObject({ status: 'errored', statusCode: 400 });
    }
    expect(isPauseRequest({ data: { pauseKey: key } })).toBe(true);
    expect(isPauseRequest({ data: { healthKey: key } })).toBe(false);
    expect(isHealthRequest({ data: { pauseKey: key } })).toBe(false);
  });
});
