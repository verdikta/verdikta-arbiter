'use strict';

const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {generateKeyPairSync} = require('node:crypto');
const {ethers} = require('ethers');
const {sign} = require('./index');
const {admit,write} = require('../../../ai-node/src/lib/model-updates/policy');
const {directClass,modelAssignment} = require('../../src/services/modelAssignment');

const keys=generateKeyPairSync('ed25519');
const jobId='1234'.repeat(8);
const job=ethers.utils.hexlify(ethers.utils.toUtf8Bytes(jobId));
const other='0x'+'f'.repeat(64);
const operator='0x'+'a'.repeat(40);
const aggregator='0x'+'b'.repeat(40);
const aggId='0x'+'c'.repeat(64);
const now=Date.now();
const policy={operator,classId:128,chainId:8453,aggregator,jobs:[job,other],classIds:[128,131],
  registrations:{[job]:[128,131,717],[other]:[128]},capMicros:500000,dailyMicros:500000,probeDailyMicros:100000,
  publisher:keys.publicKey.export({format:'pem',type:'spki'})};
function model(id,rate=1000000) {
  return {model:id,provider:'openai',inputTokens:10000,outputTokens:1000,inputRate:rate,outputRate:rate,
    routes:[{backend:'native',id,returns:id}]};
}
const core=model('core'),shared=model('shared'),premium=model('premium',10000000);
function fixture(t) {
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'shared-job-'));
  const env={...process.env};
  process.env.OPENAI_API_KEY='test';
  process.env.OPENAI_CLASS_PROVIDER='native';
  t.after(()=>{process.env=env;fs.rmSync(dir,{recursive:true,force:true});});
  const file=path.join(dir,'policy.json');
  write(file,policy);
  function stage(classId,models,changes={}) {
    const r={schema:1,chainId:8453,classId,models,revision:1,announcedAt:now-1500000000,activateAt:now-10,
      expiresAt:now+86400000,capMicros:classId===128?100000:500000,maxJurors:3,maxIterations:3,maxRuns:2,
      justifier:core,...changes};
    write(path.join(dir,'ready-'+classId+'.json'),{releases:[sign('verdikta-candidate-v1',r,keys.privateKey)]});
  }
  stage(128,[core,shared]);
  stage(131,[premium,shared]);
  let seq=0;
  const run=(names,ctx={})=>admit({arbiterAssignment:{operator,job,aggregation:String(++seq),...ctx},
    models:names.map(model=>({model,provider:'OpenAI',weight:1/names.length})),classId:131},file,now);
  return {run,stage,file,dir};
}

test('verified class is job-specific and shared requests reserve exactly once across classes',t=>{
  const {run}=fixture(t);
  assert.throws(()=>run(['core'],{managed:false}),/disagree/);
  assert.throws(()=>run(['core'],{managed:true,verifiedClass:717}),/disagree/);
  assert.throws(()=>admit({arbiterAssignment:{managed:true}},null),/Missing model policy/);
  assert.throws(()=>run(['premium'],{verifiedClass:128}),/No supported/);
  assert.throws(()=>run(['premium'],{verifiedClass:131,job:other}),/outside job/);
  assert.equal(run(['premium'],{verifiedClass:717}),null);
  const high=run(['premium'],{verifiedClass:131,aggregation:aggId});
  assert.equal(high.metadata.reservedMicros,231000);
  assert.equal(high.metadata.verifiedClass,131);
  assert.throws(()=>run(['core'],{verifiedClass:128,aggregation:aggId}),/already reserved/);
  run(['premium'],{verifiedClass:131});
  run(['core'],{verifiedClass:128});
  assert.throws(()=>run(['shared'],{verifiedClass:131}),/exhausted/);
});

test('wrapped requests require one complete signed jury and cannot use the higher cap',t=>{
  const {run,dir,stage}=fixture(t);
  assert.throws(()=>run(['core','premium']),/No supported/);
  assert.throws(()=>run(['premium']),/shared job limit/);
  assert.equal(run(['core']).metadata.verifiedClass,null);
  const result=run(['shared']);
  assert.equal(result.metadata.reservedMicros,33000);
  assert.deepEqual(result.metadata.matchingReleases.map(r=>r.classId),[128,131]);
  stage(131,[premium,shared],{justifier:shared});
  assert.throws(()=>run(['shared']),/Ambiguous/);
  stage(131,[premium,shared],{expiresAt:now-1});
  assert.throws(()=>run(['shared']),/No supported/);
  assert.equal(run(['shared'],{verifiedClass:128}).metadata.reservedMicros,33000);
  assert.equal(fs.readdirSync(dir).filter(x=>x.startsWith('usage-')).length,1);
});

test('only a direct matching aggregator transaction and exact payload select a class',async()=>{
  const abi=new ethers.utils.Interface([
    'function requestAIEvaluationWithApproval(string[],string,uint256,uint256,uint256,uint256,uint64)',
    'event RequestAIEvaluation(bytes32 indexed aggRequestId,string[] cids)'
  ]);
  const tx={to:aggregator,blockHash:'block',hash:'tx',input:abi.encodeFunctionData('requestAIEvaluationWithApproval',
    [['one','two'],'note',0,1,2,3,131])};
  const log={address:aggregator,topics:[abi.getEventTopic('RequestAIEvaluation'),aggId],transactionHash:tx.hash,blockHash:tx.blockHash};
  const responses={eth_chainId:'0x2105',eth_blockNumber:'0x1000',eth_getLogs:[log],eth_getTransactionByHash:tx};
  const check=(cid='1:one,two:note')=>directClass(async method=>responses[method],policy,aggId,cid);
  assert.equal(await check(),131);
  const pages=[];
  assert.equal(await directClass(async (method,args)=>{
    if(method==='eth_getLogs'){
      pages.push([Number(args[0].fromBlock),Number(args[0].toBlock)]);
      if(pages.length===1) return [];
    }
    return responses[method];
  },policy,aggId,'1:one,two:note'),131);
  assert.deepEqual(pages,[[3897,4096],[3697,3896]]);
  assert.equal(await check('1:one,two:other'),null);
  tx.to=operator;
  assert.equal(await check(),null);
  tx.to=aggregator;
  log.removed=true;
  assert.equal(await check(),null);
  log.removed=false;
  responses.eth_chainId='0x14a34';
  assert.equal(await check(),null);
});

test('unmanaged jobs retain retries and a missing RPC never unlocks a higher budget',async t=>{
  const {file}=fixture(t);
  const env={VERDIKTA_MODEL_POLICY:file};
  const scope={operator,jobId,aggId};
  const {arbiterAssignment:ctx}=await modelAssignment(scope,'1','1:one',env);
  assert.equal(ctx.verifiedClass,null);
  assert.equal(ctx.managed,true);
  assert.equal((await modelAssignment({...scope,jobId:'e'.repeat(32)},'1','1:one',env)).arbiterAssignment.managed,false);
});
