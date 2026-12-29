import { LLMFactory } from './llm/llm-factory';

/** One small real request per model, for POST /api/probe (app/api/probe/route.ts). */
export const MAX_MODELS = 40;
export const DEFAULT_TIMEOUT_MS = 20_000;
export const MAX_TIMEOUT_MS = 60_000;
export const PROBE_PROMPT = 'Reply with the single word: ok';

export type Named = { provider: string; model: string };
export type Result = Named & { ok: boolean; ms: number; error?: string };

export const NAME = /^[\w .:/@+-]{1,120}$/;

/** A provider's error, cut to one short line. Keys never appear in these messages, but long bodies do. */
function shortError(error: unknown): string {
  const text = error instanceof Error ? error.message : String(error);
  return text.replace(/\s+/g, ' ').slice(0, 200);
}

export async function probeOne(named: Named, timeoutMs: number): Promise<Result> {
  const started = Date.now();
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const answer = await Promise.race([
      (async () => {
        const provider = await LLMFactory.getProvider(named.provider);
        return provider.generateResponse(PROBE_PROMPT, named.model);
      })(),
      new Promise<never>((_, reject) => { timer = setTimeout(() => reject(new Error(`no answer in ${timeoutMs} ms`)), timeoutMs); }),
    ]);
    if (typeof answer !== 'string' || !answer.trim()) throw new Error('an empty answer');
    return { ...named, ok: true, ms: Date.now() - started };
  } catch (error) {
    return { ...named, ok: false, ms: Date.now() - started, error: shortError(error) };
  } finally {
    if (timer) clearTimeout(timer);
  }
}

