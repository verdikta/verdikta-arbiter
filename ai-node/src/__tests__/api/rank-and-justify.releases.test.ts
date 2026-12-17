/** @jest-environment node */
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { POST } from '../../app/api/rank-and-justify/route';
import { digest } from '../../lib/model-updates/catalog';

jest.mock('../../lib/service-auth', () => ({ requireServiceAuth: () => null }));
jest.mock('next/server', () => ({
  NextResponse: { json: (data: unknown, options?: ResponseInit) => Response.json(data, options) }
}));

const keys = crypto.generateKeyPairSync('ed25519');
const now = Date.now();
const job = '0x' + 'a'.repeat(64);
const operator = '0x' + 'b'.repeat(40);
const models = ['a', 'b'].map(model => ({
  model, provider: 'openai', inputRate: 1000000, outputRate: 1000000,
  inputTokens: 20000, outputTokens: 1000, routes: [{ id: model, returns: model, backend: 'native' }]
}));
const release = {
  schema: 1, classId: 128, chainId: 84532, revision: 1, announcedAt: now - 1000,
  activateAt: now - 100, expiresAt: now + 600000, capMicros: 500000, maxRuns: 2,
  maxIterations: 2, maxJurors: 2, models, justifier: models[0]
};
const kind = 'verdikta-candidate-v1';
const signature = crypto.sign(null, Buffer.from(kind + ':' + digest(release)), keys.privateKey).toString('base64');
const env = process.env;
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'release-route-'));

beforeAll(() => {
  const policy = path.join(dir, 'policy.json');
  fs.writeFileSync(policy, JSON.stringify({
    classId: 128, chainId: 84532, operator, jobs: [job], capMicros: 500000,
    dailyMicros: 2000000, publisher: keys.publicKey.export({ type: 'spki', format: 'pem' })
  }));
  fs.writeFileSync(path.join(dir, 'ready.json'), JSON.stringify({ releases: [{ kind, data: release, signature }] }));
  process.env = { ...env, VERDIKTA_MODEL_POLICY: policy, OPENAI_API_KEY: 'test',
    OPENAI_CLASS_PROVIDER: 'native', MIN_SUCCESSFUL_MODELS_PERCENT: '0.5', AI_WEB_ACCESS: 'auto' };
});
afterAll(() => {
  process.env = env;
  fs.rmSync(dir, { recursive: true, force: true });
});
afterEach(() => { jest.restoreAllMocks(); });

function request(aggregation: string, iterations = 1) {
  const body = {
    models: models.map(m => ({ provider: 'OpenAI', model: m.model, count: 2, weight: 0.5 })),
    arbiterAssignment: { job, operator, aggregation }, iterations,
    prompt: 'Was the work completed?', outcomes: ['Yes', 'No']
  };
  return POST({ headers: new Headers(), json: async () => body } as unknown as Request);
}

function gateway(fail = false) {
  return jest.spyOn(global, 'fetch').mockImplementation(async (_, init) => {
    const { model } = JSON.parse(String(init?.body));
    return Response.json({
      model: fail && model === 'b' ? 'unexpected' : model,
      usage: { prompt_tokens: 400, completion_tokens: 40 },
      choices: [{ message: { content: JSON.stringify({ score: [700000, 300000], justification: 'Yes.' }) } }]
    });
  });
}

test('exact repeated jury, one justification and no spend on duplicate dispatch', async () => {
  const calls = gateway();
  const response = await request('first', 2);
  expect(response.status).toBe(200);
  const json = await response.json();
  expect(json.justification).toContain('RESULT (computed by the arbiter');
  expect(json.metadata.model_release.hash).toBe(digest(release));
  expect(json.metadata.model_release.calls).toHaveLength(9);
  expect(json.metadata.model_release.reservedMicros).toBe(17 * 21000);
  expect((await request('first', 2)).status).toBe(400);
  expect(calls).toHaveBeenCalledTimes(9);
});

test('managed jury refuses substitution even with the partial-jury override', async () => {
  const calls = gateway(true);
  expect((await request('second')).status).toBe(400);
  expect(calls).toHaveBeenCalledTimes(3);
});
