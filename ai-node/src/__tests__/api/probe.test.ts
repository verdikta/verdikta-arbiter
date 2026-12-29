// POST /api/probe: one small real request per named model, reported model by model.
jest.mock('../../lib/llm/llm-factory');
jest.mock('../../lib/service-auth', () => ({ requireServiceAuth: jest.fn(() => null) }));
jest.mock('next/server', () => ({
  NextResponse: {
    json: jest.fn((data: any, init?: any) => ({ status: init?.status ?? 200, json: jest.fn().mockResolvedValue(data) })),
  },
}));

import { POST } from '../../app/api/probe/route';
import { PROBE_PROMPT, MAX_MODELS } from '../../lib/model-probe';
import { LLMFactory } from '../../lib/llm/llm-factory';
import { requireServiceAuth } from '../../lib/service-auth';

const ask = (body: unknown) => POST({ json: async () => body } as unknown as Request);
const provider = (generateResponse: jest.Mock) => ({ generateResponse });

describe('POST /api/probe', () => {
  beforeEach(() => { jest.clearAllMocks(); (requireServiceAuth as jest.Mock).mockReturnValue(null); });

  test('asks each model once and reports which answered', async () => {
    const good = jest.fn().mockResolvedValue('ok');
    const gone = jest.fn().mockRejectedValue(new Error('model not found:\n  no such model "x"'));
    const empty = jest.fn().mockResolvedValue('   ');
    (LLMFactory.getProvider as jest.Mock).mockImplementation(async (name: string) => {
      if (name === 'openai') return provider(good);
      if (name === 'anthropic') return provider(gone);
      if (name === 'xai') return provider(empty);
      throw new Error('ANTHROPIC_API_KEY is not set');
    });
    const response = await ask({ models: [
      { provider: 'openai', model: 'gpt-a' }, { provider: 'anthropic', model: 'x' },
      { provider: 'xai', model: 'grok' }, { provider: 'nobody', model: 'm' },
    ] });
    const { results } = await response.json();
    expect(results.map((r: any) => [r.provider, r.model, r.ok])).toEqual([
      ['openai', 'gpt-a', true], ['anthropic', 'x', false], ['xai', 'grok', false], ['nobody', 'm', false],
    ]);
    expect(good).toHaveBeenCalledWith(PROBE_PROMPT, 'gpt-a');
    expect(results[1].error).toBe('model not found: no such model "x"');   // one line
    expect(results[2].error).toBe('an empty answer');
    expect(results[3].error).toBe('ANTHROPIC_API_KEY is not set');
    expect(results[0].error).toBeUndefined();
  });

  test('a model that does not answer in time is reported, and the others are not held up', async () => {
    jest.useFakeTimers();
    try {
      (LLMFactory.getProvider as jest.Mock).mockImplementation(async (name: string) =>
        provider(name === 'slow' ? jest.fn(() => new Promise(() => {})) : jest.fn().mockResolvedValue('ok')));
      const pending = ask({ models: [{ provider: 'slow', model: 'm' }, { provider: 'fast', model: 'm' }], timeoutMs: 1500 });
      await jest.advanceTimersByTimeAsync(1500);
      const { results } = await (await pending).json();
      expect(results.map((r: any) => r.ok)).toEqual([false, true]);
      expect(results[0].error).toBe('no answer in 1500 ms');
    } finally { jest.useRealTimers(); }
  });

  test('refuses a caller without the service credential before reading the body', async () => {
    const denied = { status: 401 };
    (requireServiceAuth as jest.Mock).mockReturnValue(denied);
    const json = jest.fn();
    expect(await POST({ json } as unknown as Request)).toBe(denied);
    expect(json).not.toHaveBeenCalled();
    expect(LLMFactory.getProvider).not.toHaveBeenCalled();
  });

  test('refuses a body that is not a short list of provider and model names', async () => {
    const many = Array.from({ length: MAX_MODELS + 1 }, (_, i) => ({ provider: 'openai', model: `m${i}` }));
    for (const body of [{}, { models: [] }, { models: many }, { models: [{ provider: 'openai' }] },
      { models: [{ provider: 'openai', model: 'a\nb' }] }, { models: 'openai:gpt' }]) {
      expect((await ask(body)).status).toBe(400);
    }
    expect((await POST({ json: async () => { throw new Error('bad'); } } as unknown as Request)).status).toBe(400);
    expect(LLMFactory.getProvider).not.toHaveBeenCalled();
  });
});
