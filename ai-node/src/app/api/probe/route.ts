import { NextResponse } from 'next/server';
import { requireServiceAuth } from '../../../lib/service-auth';
import { DEFAULT_TIMEOUT_MS, MAX_MODELS, MAX_TIMEOUT_MS, NAME, probeOne, type Named } from '../../../lib/model-probe';

/**
 * POST /api/probe: does each named model answer right now?
 *
 * The external adapter's readiness check (external-adapter/src/health/readiness.js) asks this for
 * the models of the classes the arbiter is registered in. An arbiter whose provider is gone cannot
 * evaluate, and should stop answering its health calls until it can (verdikta-dispatcher TODO, next
 * iteration, item 6). A missing or retired model shows only on a call to that model, so each probe
 * is one real request: a prompt of a few words and whatever short answer comes back.
 *
 *   { "models": [{ "provider": "openai", "model": "gpt-5.6-terra" }, ...], "timeoutMs": 20000 }
 *   -> { "results": [{ "provider", "model", "ok": true|false, "ms", "error"? }] }
 *
 * `ok` means the provider returned text for that model. Anything else is `ok: false` with a short
 * reason: no key, an unknown model, a refused or timed-out request. A probe that times out is not
 * cancelled (the providers take no signal on this path); it is only no longer waited for.
 */
export const dynamic = 'force-dynamic';

export async function POST(request: Request) {
  const denied = requireServiceAuth(request);
  if (denied) return denied;
  const noStore = { headers: { 'Cache-Control': 'no-store' } };
  let body: any;
  try { body = await request.json(); } catch { return NextResponse.json({ error: 'The body must be JSON' }, { status: 400, ...noStore }); }
  const models = body?.models;
  if (!Array.isArray(models) || models.length === 0 || models.length > MAX_MODELS
    || !models.every((m) => m && typeof m.provider === 'string' && typeof m.model === 'string' && NAME.test(m.provider) && NAME.test(m.model))) {
    return NextResponse.json({ error: `models must be 1 to ${MAX_MODELS} entries of { provider, model }` }, { status: 400, ...noStore });
  }
  const asked = Number(body?.timeoutMs);
  const timeoutMs = Number.isFinite(asked) && asked >= 1000 ? Math.min(asked, MAX_TIMEOUT_MS) : DEFAULT_TIMEOUT_MS;
  const results = await Promise.all(models.map((m: Named) => probeOne({ provider: m.provider, model: m.model }, timeoutMs)));
  return NextResponse.json({ results }, noStore);
}
