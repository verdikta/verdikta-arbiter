'use strict';

// A managed call has one fixed destination, one output limit and no client
// retries, tools, model name rewriting, credential redirects or PDF fallback.
const endpoints = {
  anthropic: 'https://api.anthropic.com/v1/messages',
  openai: 'https://api.openai.com/v1/chat/completions',
  xai: 'https://api.x.ai/v1/chat/completions',
  openrouter: 'https://openrouter.ai/api/v1/chat/completions'
};

function select(m, env = process.env) {
  const prefix = m.provider.toUpperCase();
  const direct = env[prefix + '_API_KEY'] || (m.provider === 'xai' && env.GROK_API_KEY);
  const backend = m.provider === 'openrouter' ? 'openrouter' :
    (env[prefix + '_CLASS_PROVIDER'] || env.AI_GATEWAY || (direct ? 'native' : 'openrouter')).toLowerCase();
  const route = m.routes.find(r => r.backend === backend);
  const key = backend === 'native' ? direct : env.OPENROUTER_API_KEY;
  if (!route || !key) throw new Error('No approved route for ' + m.model);
  return { route, key, service: backend === 'native' ? m.provider : 'openrouter' };
}

function contentFor(prompt, attachments, claude, model) {
  const content = [{ type: 'text', text: prompt }];
  for (const a of attachments) {
    const pdf = a.mediaType === 'application/pdf';
    if (a.type !== 'image' && !pdf) {
      content.push({ type: 'text', text: a.content });
      continue;
    }
    // For media the signed input ceiling must cover the provider's full
    // context. Never estimate image or PDF tokens from compressed file size.
    if (model.fullContext !== true) throw new Error('Unpriced media');
    const source = { type: 'base64', media_type: a.mediaType, data: a.content };
    const url = 'data:' + a.mediaType + ';base64,' + a.content;
    if (claude) content.push({ type: pdf ? 'document' : 'image', source });
    else if (pdf) content.push({ type: 'file', file: { filename: 'evidence.pdf', file_data: url } });
    else content.push({ type: 'image_url', image_url: { url } });
  }
  return content;
}

function providerFor(model, receipt, env = process.env, post = fetch) {
  const { route, service, key } = select(model, env);
  const claude = service === 'anthropic';
  async function send(prompt, name, attachments = [], opts = {}) {
    if (name !== model.model) throw new Error('Wrong managed model');
    const headers = { 'Content-Type': 'application/json' };
    if (claude) Object.assign(headers, { 'x-api-key': key, 'anthropic-version': '2023-06-01' });
    else headers.Authorization = 'Bearer ' + key;
    const content = contentFor(prompt, attachments, claude, model);
    const request = {
      model: route.id, messages: [{ role: 'user', content }],
      [service === 'openai' ? 'max_completion_tokens' : 'max_tokens']: model.outputTokens
    };
    if (service === 'openrouter') {
      request.provider = {
        only: [route.upstream], allow_fallbacks: false, require_parameters: true,
        max_price: { prompt: model.inputRate / 1e6, completion: model.outputRate / 1e6 }
      };
    }
    const body = JSON.stringify(request);
    if (model.fullContext !== true && Buffer.byteLength(body) + 512 > model.inputTokens) {
      throw new Error('Prompt exceeds priced input');
    }
    const res = await post(endpoints[service], {
      method: 'POST', redirect: 'error', headers, body, signal: opts.signal || AbortSignal.timeout(120000)
    });
    if (!res.ok) throw Object.assign(new Error('Managed provider HTTP ' + res.status), { status: res.status });
    const data = await res.json();
    if (data.model !== route.returns) throw new Error('Provider returned another model');
    const text = claude ? data.content.filter(b => b.type === 'text').map(b => b.text).join('\n') :
      data.choices?.[0]?.message?.content;
    if (typeof text !== 'string' || !text.trim()) throw new Error('Empty provider result');
    const input = data.usage?.[claude ? 'input_tokens' : 'prompt_tokens'];
    const output = data.usage?.[claude ? 'output_tokens' : 'completion_tokens'];
    if (!Number.isSafeInteger(input) || !Number.isSafeInteger(output) ||
        input < 0 || output < 0 || input > model.inputTokens || output > model.outputTokens) {
      throw new Error('Unexpected provider usage');
    }
    receipt.push({ provider: service, requested: route.id, returned: data.model, input, output });
    return text;
  }
  return {
    supportsAttachments: () => true,
    generateResponse: (prompt, name, opts) => send(prompt, name, [], opts),
    generateResponseWithAttachments: send
  };
}
module.exports = { providerFor, select };
