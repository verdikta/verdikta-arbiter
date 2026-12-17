'use strict';

// Discovery records observations only. A missing page, transient 403 or
// provider alias must never authorize a new route or delete a working one.
const fs = require('node:fs');
const { read, write } = require('../../../ai-node/src/lib/model-updates/policy');
const { digest } = require('../../../ai-node/src/lib/model-updates/catalog');
const endpoints = {
  openrouter: 'https://openrouter.ai/api/v1/models',
  openai: 'https://api.openai.com/v1/models',
  xai: 'https://api.x.ai/v1/models',
  anthropic: 'https://api.anthropic.com/v1/models?limit=1000'
};

async function inventory(name, key, get) {
  const headers = {};
  if (name === 'anthropic') Object.assign(headers, { 'x-api-key': key, 'anthropic-version': '2023-06-01' });
  else if (key) headers.Authorization = 'Bearer ' + key;
  const models = {};
  let next = endpoints[name];
  for (let page = 0; next && page < 20; page++) {
    const res = await get(next, { redirect: 'error', signal: AbortSignal.timeout(20000), headers });
    if (!res.ok) throw new Error('Catalog unavailable');
    const body = await res.json();
    if (!Array.isArray(body.data) || !body.data.length) throw new Error('Empty catalog');
    for (const m of body.data) {
      if (typeof m.id !== 'string' || !m.id || Object.hasOwn(models, m.id)) throw new Error('Invalid catalog');
      models[m.id] = {
        created: m.created ?? m.created_at ?? null,
        context: m.context_length ?? null, pricing: m.pricing ?? null,
        sunset: m.expiration_date ?? m.deprecated_at ?? null
      };
    }
    next = null;
    if (body.has_more) {
      if (!body.last_id || name !== 'anthropic') throw new Error('Incomplete catalog');
      next = endpoints[name] + '&after_id=' + encodeURIComponent(body.last_id);
    }
  }
  if (next) throw new Error('Incomplete catalog');
  return models;
}

async function discover(file, env = process.env, get = fetch) {
  const state = fs.existsSync(file) ? read(file) : {};
  const summary = {};
  for (const name of Object.keys(endpoints)) {
    const key = env[name.toUpperCase() + '_API_KEY'] || (name === 'xai' && env.GROK_API_KEY);
    if (!key && name !== 'openrouter') continue;
    try {
      const models = await inventory(name, key, get);
      const old = state[name]?.models || {};
      const ids = Object.keys(models);
      summary[name] = {
        added: ids.filter(k => !Object.hasOwn(old, k)),
        changed: ids.filter(k => Object.hasOwn(old, k) && digest(models[k]) !== digest(old[k])),
        missing: Object.keys(old).filter(k => !Object.hasOwn(models, k)),
        retirement: ids.filter(k => models[k].sunset)
      };
      state[name] = { models, at: Date.now() };
    } catch {
      summary[name] = { unavailable: true };
    }
  }
  write(file, state);
  console.log(JSON.stringify(summary));
  if (Object.values(summary).some(s => s.unavailable)) process.exitCode = 2;
  return summary;
}
module.exports = { discover, inventory };
