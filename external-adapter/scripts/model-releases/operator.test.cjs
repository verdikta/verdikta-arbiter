'use strict';

const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const crypto = require('node:crypto');
const {ethers} = require('ethers');
const {parse} = require('dotenv');
const {operator,registeredJobs,schedule,micros} = require('./operator');
const {sign} = require('./index');
const {verify,digest} = require('../../../ai-node/src/lib/model-updates/catalog');
const {read,write,policyHealth} = require('../../../ai-node/src/lib/model-updates/policy');

const address = '0x'+'a'.repeat(40);
const id = 'abc1'.repeat(8);
const job = ethers.utils.hexlify(ethers.utils.toUtf8Bytes(id));
const keys = crypto.generateKeyPairSync('ed25519');
const serviceKey = 'test-provider-key';
const publisher = keys.publicKey.export({type:'spki',format:'pem'});
const p = {chainId:84532,classId:128,publisher,aggregator:'0x'+'b'.repeat(40),
  currentUrl:'https://example.org/current',reportUrl:'https://example.org/report',candidateUrl:'https://example.org/next'};
const m = {model:'fixed',provider:'openai',inputTokens:3000,outputTokens:1000,inputRate:1000000,outputRate:2000000,
  routes:[{backend:'native',id:'fixed',returns:'fixed'}]};
const now = Date.now();
const release = {chainId:p.chainId,classId:p.classId,revision:1,schema:1,announcedAt:now-16*86400000,
  activateAt:now-10000,expiresAt:now+86400000,capMicros:500000,maxJurors:3,maxIterations:3,maxRuns:2,models:[m],justifier:m};
const envelope = sign('verdikta-candidate-v1',release,keys.privateKey);

function fixture(t) {
  const before = {...process.env};
  process.env.OPENAI_API_KEY=serviceKey;
  process.env.OPENAI_CLASS_PROVIDER='native';
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'model install '));
  t.after(()=>{process.env=before;fs.rmSync(root,{recursive:true,force:true});});
  const dir=path.join(root,'model-policy');
  const file=path.join(dir,'policy.json');
  const config=path.join(root,'profile.json');
  const ai=path.join(root,'ai-node/.env.local');
  const ea=path.join(root,'external-adapter/.env');
  for(const d of ['installer','external-adapter','ai-node']) fs.mkdirSync(path.join(root,d));
  fs.writeFileSync(ai,'OPENAI_API_KEY='+serviceKey);
  fs.writeFileSync(ea,'OPERATOR_ADDR='+address+'\n');
  fs.writeFileSync(path.join(root,'installer/.env'),'DEPLOYMENT_NETWORK=base_sepolia\nBASE_SEPOLIA_RPC_URL=https://rpc.example.org\n');
  fs.writeFileSync(path.join(root,'installer/.contracts'),'OPERATOR_ADDR='+address+'\nAGGREGATOR_ADDRESS='+p.aggregator+'\nJOB_ID_1_NO_HYPHENS="'+id+'"\n');
  write(config,p);
  const state={calls:0,reports:[],cron:0,next:envelope,current:envelope};
  const lookup=async()=>({jobs:[job],operator:address});
  const get=async(url,opts)=>{
    assert.equal(opts.redirect,'error');
    if(url===p.currentUrl) return Response.json(state.current);
    if(url===p.candidateUrl) return Response.json(state.next);
    if(url.startsWith('http://127.0.0.1:')){
      process.env.VERDIKTA_MODEL_POLICY=parse(fs.readFileSync(url.includes('3000')?ai:ea)).VERDIKTA_MODEL_POLICY;
      return Response.json({status:'ok',...policyHealth()});
    }
    if(url===p.reportUrl){
      assert.equal(opts.method,'POST');
      assert(!opts.body.includes(serviceKey));
      assert(!opts.body.includes('PRIVATE KEY'));
      const report=JSON.parse(opts.body);
      state.reports.push(verify(report,report.publicKey,'verdikta-ready-v1'));
      return new Response('',{status:state.offline?503:state.pending?202:200});
    }
    assert.equal(url,'https://api.openai.com/v1/chat/completions');
    state.calls++;
    return Response.json({model:state.refuse?'wrong':'fixed',usage:{prompt_tokens:10,completion_tokens:2},
      choices:[{message:{content:'42'}}]});
  };
  const args=[config,'0.50','10','0.10'];
  const run=(command,overrides={})=>operator(root,command,args,{get,lookup,cron:()=>state.cron++,...overrides});
  return {root,dir,file,config,ai,ea,state,run,args};
}

test('first install, service verification, repeat upgrade, overlapping releases and negative report',async t=>{
  const {run,dir,file,state,ai,ea,args}=fixture(t);
  await run('preview');
  assert.equal(state.calls,0);
  assert(!fs.existsSync(dir));
  await run('setup');
  assert.equal(state.calls,2);
  assert.equal(state.reports.length,0);
  assert.equal(read(file).dailyMicros,10000000);
  for (const f of [ai,ea]) assert.equal(parse(fs.readFileSync(f)).VERDIKTA_MODEL_POLICY,file);
  assert.equal(parse(fs.readFileSync(ai)).OPENAI_API_KEY,serviceKey);
  const key=path.join(dir,'probe.pem');
  assert.equal(fs.statSync(key).mode&0o777,0o600);
  const privateKey=fs.readFileSync(key,'utf8');
  await run('finish');
  assert.equal(state.calls,2);
  assert.equal(state.reports[0].hash,digest(release));
  assert.deepEqual(state.reports[0].jobs,[job]);
  assert(!fs.existsSync(path.join(dir,'verify-pending')));
  args[2]='1000';
  await run('setup');
  assert.equal(read(file).dailyMicros,10000000);
  assert.equal(fs.readFileSync(key,'utf8'),privateKey);
  assert.equal(fs.readFileSync(ai,'utf8').match(/VERDIKTA_MODEL_POLICY/g).length,1);
  state.next=sign('verdikta-candidate-v1',{...release,revision:2},keys.privateKey);
  await run('refresh');
  await run('refresh');
  assert.deepEqual(read(path.join(dir,'ready.json')).releases.map(e=>e.data.revision),[2,1]);
  assert.deepEqual(state.reports.slice(-2).map(d=>d.hash),[digest(release),digest(state.next.data)]);
  state.refuse=true;
  await assert.rejects(run('refresh'),/negative/);
  assert.equal(state.reports.at(-1).pass,false);
});

test('missing policy, reporting outage and stale registration never claim readiness',async t=>{
  const {run,state,dir,ea}=fixture(t);
  await run('setup');
  const env=fs.readFileSync(ea);
  fs.writeFileSync(ea,'');
  await assert.rejects(run('finish'),/both services/i);
  assert.equal(state.reports.length,0);
  fs.writeFileSync(ea,env);
  state.offline=true;
  await assert.rejects(run('finish'),/delivery/);
  assert(fs.existsSync(path.join(dir,'verify-pending')));
  await assert.rejects(run('refresh',{lookup:async()=>({operator:address,jobs:['other']})}),/changed/);
  assert.equal(state.calls,2);
  state.offline=false;
  await run('finish');
  assert.equal(state.calls,2);
});

test('failed first attempt keeps spending history and key without changing services, retry works',async t=>{
  const {run,ai,state,dir}=fixture(t);
  state.refuse=true;
  await assert.rejects(run('setup'),/access check/);
  assert.equal(state.cron,0);
  assert(!parse(fs.readFileSync(ai)).VERDIKTA_MODEL_POLICY);
  const first=fs.readFileSync(path.join(dir,'probe.pub'),'utf8');
  state.refuse=false;
  await run('setup');
  assert.equal(fs.readFileSync(path.join(dir,'probe.pub'),'utf8'),first);
  assert.equal(read(path.join(dir,fs.readdirSync(dir).find(f=>f.startsWith('probe-')))).spent,20000);
});

test('untrusted releases, low budgets and unsafe configuration cause no paid calls',async t=>{
  const {state,run,args,config}=fixture(t);
  state.current={...envelope,signature:'tampered'};
  await assert.rejects(run('setup'),/signature/);
  state.current=envelope;
  args[1]='0.01';
  await assert.rejects(run('setup'),/exceeds/);
  args[1]='0.5';
  args[3]='0.001';
  await assert.rejects(run('setup'),/budget/);
  write(config,{...p,reportUrl:'http://example.org/report'});
  await assert.rejects(run('setup'),/HTTPS/);
  assert.equal(state.calls,0);
  assert.equal(state.cron,0);
  for(const input of ['-1','0','1.0000001','0.0','1e3']) assert.throws(()=>micros(input));
  assert.equal(micros('0.000001'),1);
});

test('registration is read at one block, shared classes are retained and the wrong network is refused',async t=>{
  const {root}=fixture(t);
  const encode=(types,values)=>ethers.utils.defaultAbiCoder.encode(types,values);
  let classes=[128];
  let lagging=true;
  const provider={_isProvider:true,send:async()=>'0x14a34',getBlockNumber:async()=>42,
    resolveName:async name=>name,call:async(tx,block)=>{
      assert.equal(block,42);
      if(lagging) {
        lagging=false;
        throw new Error('block not found: 0x2a');
      }
      if(tx.to.toLowerCase()===p.aggregator) return encode(['address'],[address]);
      assert(tx.data.endsWith(job.slice(2)));
      return encode(['uint64[]'],[classes]);
    }};
  const lookup=()=>registeredJobs(root,p,()=>provider);
  assert.deepEqual((await lookup()).jobs,[job]);
  classes=[128,131];
  assert.deepEqual((await lookup()).registrations[job],[128,131]);
  classes=[131,717];
  await assert.rejects(lookup(),/No registered/);
  provider.send=async()=>'0x1';
  await assert.rejects(lookup(),/Wrong RPC/);
});

test('one cron entry per installation, preserves other tasks and refuses unreadable crontabs',()=>{
  let lines='17 0 * * * /other\n';
  let writes=0;
  const run=(_,args,options)=>{
    if(args[0]==='-l') return {status:0,stdout:lines};
    lines=options.input;
    writes++;
    return {status:0};
  };
  schedule('/root/space here',run);
  schedule('/root/space here',run);
  assert.equal(writes,1);
  assert(lines.startsWith('17 0 * * * /other\n'));
  assert.match(lines,/\*\/6 .*operator.js' refresh # verdikta-models-/);
  assert.throws(()=>schedule('/root/a',()=>({status:1,stderr:'permission denied'})),/read crontab/);
});

test('publisher inbox keeps enrollment separate and holds only authenticated, fresh reports',t=>{
  const {accept}=require('./inbox');
  const {root}=fixture(t);
  const hash=digest(release);
  const conf={reportDirectory:root,delegates:{[address]:{}},hashes:[hash]};
  const data={operator:address,jobs:[job],hash,at:now,pass:true};
  const report={...sign('verdikta-ready-v1',data,keys.privateKey),publicKey:publisher};
  const location=path.join(root,address+'-'+hash+'.json');
  assert.equal(accept(conf,report),202);
  assert(!fs.existsSync(location));
  assert.equal(read(path.join(root,address+'.pending.json')).publicKey,publisher);
  conf.delegates[address].publicKey=publisher;
  assert.equal(accept(conf,report),204);
  assert.equal(accept(conf,report),204);
  assert.deepEqual(verify(read(location),publisher,'verdikta-ready-v1'),data);
  assert.throws(()=>accept(conf,{...report,data:{...data,pass:false}}),/signature/);
  assert.equal(accept(conf,sign('verdikta-ready-v1',{...data,at:now-1},keys.privateKey)),409);
  assert.equal(accept(conf,{...report,data:{...data,hash:'../bad'}}),400);
  assert.equal(accept({...conf,hashes:[]},report),403);
  assert.equal(accept({...conf,delegates:{}},report),403);
});

test('pending enrollment is visible and clears on the next accepted report',async t=>{
  const {run,dir,state}=fixture(t);
  await run('setup');
  state.pending=true;
  await run('finish');
  assert(!fs.existsSync(path.join(dir,'verify-pending')));
  assert(fs.existsSync(path.join(dir,'awaiting-approval')));
  state.pending=false;
  await run('refresh');
  assert(!fs.existsSync(path.join(dir,'awaiting-approval')));
});

test('shared job feeds keep revisions and signed readiness separate with one key and budget',async t=>{
  const {root,dir,file,config,ea,args}=fixture(t);
  const second = '0x'+'b'.repeat(64);
  const third = '0x'+'c'.repeat(64);
  const feeds=[128,131,132].map(classId=>({classId,currentUrl:'https://example.org/'+classId}));
  write(config,{chainId:p.chainId,aggregator:p.aggregator,publisher,reportUrl:p.reportUrl,classes:feeds});
  const registrations={[job]:[128,131,717],[second]:[128],[third]:[9191]};
  const lookup=async()=>({operator:address,jobs:[job,second],registrations,rpc:'https://rpc.invalid'});
  const signed=new Map([128,131].map(classId=>[classId,sign('verdikta-candidate-v1',{...release,classId},keys.privateKey)]));
  let blocked=false, calls=0;
  const results=[];
  const get=async(url,opts)=>{
    if(url===p.reportUrl){
      const body=JSON.parse(opts.body);
      const key=fs.readFileSync(path.join(dir,'probe.pub'),'utf8');
      results.push(verify(body,key,'verdikta-ready-v1'));
      return new Response(null,{status:204});
    }
    if(url.startsWith('http://127.0.0.1:')){
      process.env.VERDIKTA_MODEL_POLICY=file;
      return Response.json({status:'ok',...policyHealth()});
    }
    if(url.startsWith('https://api.openai.com/')){
      calls++;
      return Response.json({model:'fixed',usage:{prompt_tokens:2,completion_tokens:2},choices:[{message:{content:'42'}}]});
    }
    const id=Number(new URL(url).pathname.slice(1));
    assert.notEqual(id,132);
    if (blocked && id===128) return new Response(null,{status:503});
    return Response.json(signed.get(id));
  };
  const run=command=>operator(root,command,args,{lookup,get,cron:()=>{}});
  await run('preview');
  args[3]='0.015';
  await assert.rejects(run('setup'),/budget/);
  assert.equal(calls,0);
  args[3]='0.1';
  await run('setup');
  assert.deepEqual(read(file).classIds,[128,131]);
  assert.equal(parse(fs.readFileSync(ea)).VERDIKTA_MODEL_RPC,'https://rpc.invalid');
  assert.equal(calls,4);
  await run('finish');
  assert.equal(calls,4);
  assert.deepEqual(results.map(r=>r.jobs),[[job,second],[job]]);
  assert.deepEqual(results.map(r=>r.hash),[128,131].map(id=>digest(signed.get(id).data)));
  assert.equal(fs.readdirSync(dir).filter(n=>n.startsWith('probe-')).length,1);
  const ledger=path.join(dir,fs.readdirSync(dir).find(n=>n.startsWith('probe-')));
  assert.equal(read(ledger).spent,20000);
  await run('setup');
  blocked=true;
  signed.set(131,sign('verdikta-candidate-v1',{...release,classId:131,revision:2},keys.privateKey));
  await assert.rejects(run('refresh'),/Class 128/);
  assert.equal(results.length,3);
  assert.equal(results[2].hash,digest(signed.get(131).data));
  assert.equal(read(path.join(dir,'ready-128.json')).releases[0].data.revision,1);
  assert.equal(read(path.join(dir,'ready-131.json')).releases[0].data.revision,2);
  assert.equal(read(ledger).spent,30000);
  registrations[job]=[128,131];
  await assert.rejects(run('refresh'),/changed/);
});
