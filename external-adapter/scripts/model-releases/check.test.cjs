'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { generateKeyPairSync } = require('node:crypto');
const { sign, stage, source } = require('./index');
const { gate, DAY, ownerAt } = require('./rollout');
const { inventory } = require('./inventory');
const lib = '../../../ai-node/src/lib/model-updates/';
const { admit, write } = require(lib + 'policy');
const { openRelease, digest, quote, callCost, validate } = require(lib + 'catalog');
const { providerFor } = require(lib + 'transport');
const pair = generateKeyPairSync('ed25519');
const pem = pair.publicKey.export({type:'spki',format:'pem'});
const now = Date.now();
const model = {
  provider: 'openai', model: 'test-2026-12-01', inputTokens: 4096, outputTokens: 1024,
  inputRate: 2000000, outputRate: 10000000,
  routes: [{ backend: 'native', id: 'test-2026-12-01', returns: 'test-2026-12-01' }]
};
const release = {
  schema: 1, chainId: 84532, classId: 128, revision: 1,
  announcedAt: now - 15 * DAY, activateAt: now - DAY, expiresAt: now + DAY,
  capMicros: 500000, maxJurors: 5, maxRuns: 2, maxIterations: 3, models: [model], justifier: model
};
const jury = { AI_NODES: [{ AI_PROVIDER: 'OpenAI', AI_MODEL: model.model, WEIGHT: 1, NO_COUNTS: 2 }], ITERATIONS: 2 };
const operator = '0x' + 'a'.repeat(40);
const job = '0x' + 'f'.repeat(64);
const good = (data = {}) => ({ ok: true, json: async () => ({
  model: model.model, choices: [{message:{content:'42'}}], usage:{prompt_tokens:4,completion_tokens:1}, ...data
}) });
function pool(count, ready) {
  const jobs = Array.from({length:count}, (_, i) => ({
    job: String(i), operator: 'op' + i % 4, owner: 'owner' + i % 4, fee: String(i + 1)
  }));
  const delegates = Object.fromEntries(jobs.map(j => [j.operator, {owner:j.owner,publicKey:pem}]));
  const reports = jobs.slice(0, ready).map(j => sign('verdikta-ready-v1',
    {hash:digest(release),at:now,pass:true,operator:j.operator,jobs:[j.job]}, pair.privateKey));
  return [release, {time:now,k:6,m:4,n:3,shortlist:20,jobs}, reports, delegates, now];
}

test('one silent job cannot veto ten, two leave no margin, thin pool repeats', () => {
  const yes = gate(...pool(10,9));
  assert.equal(yes.publish, true);
  assert.equal(yes.minFeeCeilingWei, '6');
  assert.equal(gate(...pool(10,8)).publish, false);
  assert.ok(gate(...pool(5,5)).reasons.includes('thin pool'));
  assert.ok(gate(...pool(100,95)).reasons.includes('commit margin'));
});

test('an unreadable operator owner costs one job even with a signed report', async () => {
  const args = pool(10,10);
  const j = args[1].jobs[0];
  const at = { blockTag: 500 };
  assert.equal(await ownerAt({ owner: async opts => {
    assert.deepEqual(opts, { ...at, gasLimit: 100000 });
    return operator;
  } }, at), operator);
  j.owner = await ownerAt({ owner: async () => { throw new Error('missing owner'); } }, at);
  assert.equal(j.owner, null);
  const result = gate(...args);
  assert.equal(result.ready, 9);
  assert.equal(result.publish, true);
});

test('stop reading an oversized operator report before it finishes', async () => {
  const url = 'https://example.org/report';
  assert.deepEqual(await source(url, async () => new Response('{"ok":true}')), {ok:true});
  let closed = false;
  async function* chunks() {
    try {
      yield Buffer.alloc(1024 * 1024);
      yield Buffer.alloc(1);
      assert.fail('download continued');
    } finally {
      closed = true;
    }
  }
  await assert.rejects(source(url, async () => ({ok:true,body:chunks()})), /Oversize/);
  assert.ok(closed);
});

test('reports are bound to the registered owner, operator, proposal, jobs and freshness', () => {
  const args = pool(10,10);
  const reports = args[2];
  reports[0].data.jobs.push('8');
  reports[1].signature = 'invalid';
  args[3].op2.owner = 'former';
  reports.push(reports[3],null,sign('verdikta-ready-v1',{...reports[0].data,at:now-DAY},pair.privateKey));
  assert.equal(gate(...args).ready,6);
  args[1].time = now - DAY;
  assert.ok(gate(...args).reasons.includes('stale'));
  args[0] = {...release,activateAt:now+1};
  assert.ok(gate(...args).reasons.includes('notice'));
  assert.equal(gate(...args).ready,0);
});

test('one operator cannot supply all ready jobs on a public class', () => {
  const args = pool(10,10);
  args[1].jobs.forEach(j => { j.owner = 'single'; });
  Object.values(args[3]).forEach(x => { x.owner = 'single'; });
  assert.ok(gate(...args).reasons.includes('owner concentration'));
});

test('quote counts all runs, iterations, repairs, one final explanation and fixed fees', () => {
  assert.equal(quote(release,jury),9 * callCost(model));
  assert.equal(callCost({...model,fixedMicros:100}),18532);
  assert.throws(()=>quote({...release,capMicros:100000},jury),/budget/);
  assert.throws(()=>quote(release,{...jury,ITERATIONS:3.5}));
  assert.throws(()=>quote(release,{AI_NODES:[{...jury.AI_NODES[0],AI_MODEL:'unknown'}]}));
  assert.throws(()=>validate({...release,models:[model,model]}));
  assert.throws(()=>validate({...release,models:[{...model,routes:[{backend:'openrouter',id:'openai/test',returns:'test',upstream:'openai'}]}]}),/date/);
});

test('a signed release can build an exact jury only within its scope', () => {
  const envelope = sign('verdikta-active-v1',{release,minFeeCeilingWei:'20',publishedAt:now},pair.privateKey);
  const options = {classId:128,chainId:84532,publicKey:pem};
  const client = openRelease(envelope,options);
  assert.equal(client.prepare(jury,'20').juryParameters,jury);
  assert.throws(()=>client.prepare(jury,'19'));
  assert.throws(()=>openRelease(envelope,{...options,classId:131}));
  assert.throws(()=>openRelease(envelope,{...options,previous:{revision:2}}));
  assert.throws(()=>openRelease(envelope,{...options,now:now+DAY}));
  assert.throws(()=>openRelease({...envelope,kind:'verdikta-candidate-v1'},options));
});

test('candidate stages before positive report, is enforced per job, preserves cache on failure',async t=>{
  const dir = fs.mkdtempSync(path.join(os.tmpdir(),'model-policy-'));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  const policy = {dir,operator,jobs:[job],publisher:pem,chainId:84532,classId:128,
    capMicros:500000,dailyMicros:100000,probeDailyMicros:100000};
  const file = path.join(dir,'policy.json');
  write(file,policy);
  process.env.OPENAI_API_KEY='test';
  const envelope=sign('verdikta-candidate-v1',release,pair.privateKey);
  assert.ok((await stage(policy,envelope,async()=>good())).data.pass);
  const next = sign('verdikta-candidate-v1',{...release,revision:2},pair.privateKey);
  assert.equal((await stage(policy,next,async()=>good({model:'wrong'}))).data.pass,false);
  const ctx={job,operator,aggregation:'one'};
  const body={arbiterAssignment:ctx,models:[{provider:'OpenAI',model:model.model,weight:1}]};
  assert.throws(()=>admit({...body,models:[{provider:'OpenAI',model:'wrong',weight:1}]},file));
  assert.equal(admit(body,file).metadata.revision,1);
  assert.throws(()=>admit(body,file),/already reserved/);
  ctx.aggregation='two';
  assert.throws(()=>admit(body,file),/exhausted/);
  policy.probeDailyMicros = 300000;
  await assert.rejects(stage(policy,next,async()=>good(),true),/Renewal/);
  assert.ok((await stage(policy,next,async()=>good())).data.pass);
  await assert.rejects(stage(policy,envelope,async()=>good()),/Stale/);
  assert.ok((await stage(policy,envelope,async()=>good(),true)).data.pass);
  assert.equal(JSON.parse(fs.readFileSync(path.join(dir,'ready.json'))).releases[0].data.revision,2);
  ctx.job='other';
  assert.equal(admit(body,file),null);
});

test('strict gateway enforces route, prices, returned identity and no retries',async()=>{
  const m={...model,model:'org/test',provider:'openrouter',routes:[
    {backend:'openrouter',id:'org/test',returns:'org/test',upstream:'host'}
  ]};
  const calls=[];
  const route=providerFor(m,[],{OPENROUTER_API_KEY:'test'},async(url,req)=>{
    calls.push(JSON.parse(req.body));
    return good({model:'other'});
  });
  await assert.rejects(route.generateResponse('test',m.model),/another model/);
  assert.equal(calls.length,1);
  assert.deepEqual(calls[0].provider,{only:['host'],allow_fallbacks:false,require_parameters:true,
    max_price:{prompt:2,completion:10}});
  await assert.rejects(route.generateResponse('x'.repeat(4096),m.model),/priced input/);
  assert.equal(calls.length,1);
});

test('discovery refuses empty and incomplete catalogs',async()=>{
  await assert.rejects(inventory('openrouter','',async()=>good({data:[]})));
  await assert.rejects(inventory('openai','key',async()=>good({data:[{id:'a'}],has_more:true})));
  const data=await inventory('openrouter','',async()=>good({data:[{id:'a',pricing:{prompt:'0.01'}}]}));
  assert.equal(data.a.pricing.prompt,'0.01');
});
