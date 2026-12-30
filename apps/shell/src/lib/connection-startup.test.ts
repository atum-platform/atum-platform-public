import test from 'node:test';
import assert from 'node:assert/strict';
import {startConnectionServices} from './connection-startup.ts';
import {connectionServices} from './connection-device-flow.ts';
import {agentControlBucket} from './host-agent-control.ts';
test('startup with missing full configuration never registers or touches DB',()=>{
 let calls=0;
 assert.equal(startConnectionServices(async()=>{calls++;}, {runtime:async()=>null,identities:async()=>null,roomEvent:async()=>null,roomState:async()=>null},{}),false);
 assert.throws(()=>connectionServices()); assert.equal(calls,0);
});

test('startup threads optional bearer verifier through configured assembly',async()=>{
 const {mkdtempSync,writeFileSync,rmSync}=await import('node:fs');
 const {tmpdir}=await import('node:os');
 const {join}=await import('node:path');
 const {execFileSync}=await import('node:child_process');
 const dir=mkdtempSync(join(tmpdir(),'stop-owner-startup-'));
 try {
  const cert=join(dir,'cert.pem'),key=join(dir,'key.pem'),credential=join(dir,'credential');
  execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-keyout',key,'-out',cert,'-days','1','-subj','/CN=localhost'],{stdio:'ignore'});
  writeFileSync(credential,'synthetic_shell_credential_1234567890',{mode:0o600});
  const env={ATUM_HOST_BRIDGE_URL:'https://localhost',ATUM_G14_URL:'https://localhost',
   ATUM_SHELL_MTLS_CERT_FILE:cert,ATUM_SHELL_MTLS_KEY_FILE:key,ATUM_HOST_BRIDGE_CA_FILE:cert,
   ATUM_SHELL_BRIDGE_CREDENTIAL_FILE:credential,ATUM_PROVIDER_CONNECTION_SEALING_KEY:Buffer.alloc(32,7).toString('base64url')};
  const readers={runtime:async()=>null,identities:async()=>null,roomEvent:async()=>null,roomState:async()=>null};
  const verifier=async()=> '46400000-0000-4000-8000-000000000001';
  const calls:{name:string;input:Record<string,unknown>}[]=[];
  assert.equal(startConnectionServices(async(name,input)=>{calls.push({name,input});return name==='check_rate_limit'?[{allowed:true}]:true;},readers,env,verifier),true);
  assert.equal(calls.length,0);
  assert.equal(connectionServices().authenticateOwnerBearer,verifier);
  const agent='22222222-2222-4222-8222-222222222222';
  assert.equal(await connectionServices().admitDesk!(await verifier(),{agent,read:'memory'}),true);
  assert.equal(calls.length,1);
  assert.equal(calls[0]?.name,'host_desk_read_admit');
  const deskInput=calls[0]?.input??{};
  assert.deepEqual(deskInput,{p_owner:await verifier(),p_agent:agent,p_read:'memory'});
  // Controls admit through their own bucket, never the desk read cooldown key.
  const pauseKey=agentControlBucket(await verifier(),{agent,action:'pause'});
  assert.equal(await connectionServices().admitAgentControl!(await verifier(),{agent,action:'pause'}),true);
  assert.equal(calls[1]?.name,'check_rate_limit');
  const pauseInput=calls[1]?.input??{};
  assert.deepEqual(pauseInput,{bucket_key:pauseKey,limit_count:4,window_seconds:10});
  const routineKey=agentControlBucket(await verifier(),{agent,action:'routine_off',job:'j'});
  assert.equal(await connectionServices().admitAgentControl!(await verifier(),{agent,action:'routine_off',job:'j'}),true);
  assert.equal(calls[2]?.input.bucket_key,routineKey);
  assert.notEqual(pauseKey,routineKey);
  const refused=async(name:string)=>name==='check_rate_limit'?[{allowed:false,remaining:0,retry_after_seconds:7}]:true;
  assert.equal(startConnectionServices(refused,readers,env,verifier),true);
  assert.equal(await connectionServices().admitAgentControl!(await verifier(),{agent,action:'pause'}),false);
  const shapeless=async(name:string)=>name==='check_rate_limit'?[{remaining:1}]:true;
  assert.equal(startConnectionServices(shapeless,readers,env,verifier),true);
  await assert.rejects(connectionServices().admitAgentControl!(await verifier(),{agent,action:'pause'}),{status:503});
  assert.equal(startConnectionServices(async()=>null,readers,env),true);
  assert.equal(connectionServices().authenticateOwnerBearer,undefined);
  assert.equal(typeof connectionServices().agentLearning,'function');
  assert.equal(typeof connectionServices().resolvePrimaryAgentLearning,'function');

  // Primary agent-learning resolution validates owner_mcp_primary_assistant + G12 enrollments.
  const owner='46400000-0000-4000-8000-000000000001';
  const computer='33333333-3333-4333-8333-333333333333';
  const incarnation='44444444-4444-4444-8444-444444444444';
  const digest='a'.repeat(64);
  const requestId='55555555-5555-4555-8555-555555555555';
  let primaryRow:unknown={owner,agent,runtime:'hermes',audience:'owner',state:'active',desired:'running',computer,incarnation,generation:2};
  let enrolledRows:unknown=[{computer,incarnation,digest,owners:[owner]}];
  const learningRpcCalls:{name:string;input:Record<string,unknown>}[]=[];
  const learningRpc=async(name:string,input:Record<string,unknown>)=>{
   learningRpcCalls.push({name,input});
   if(name==='owner_mcp_primary_assistant') return primaryRow;
   if(name==='agent_runtime_host_enrollments') return enrolledRows;
   return null;
  };
  assert.equal(startConnectionServices(learningRpc,readers,env,verifier),true);
  const resolved=await connectionServices().resolvePrimaryAgentLearning!(owner,{tool:'memory',arguments:{action:'recall',target:'memory'}},requestId);
  assert.deepEqual(resolved,{owner,agent,tool:'memory',arguments:{action:'recall',target:'memory'},requestId,computer,incarnation,generation:2});
  assert.deepEqual(learningRpcCalls,[
   {name:'owner_mcp_primary_assistant',input:{p_owner:owner}},
   {name:'agent_runtime_host_enrollments',input:{}},
  ]);
  for(const badRow of [
   null,
   {...(primaryRow as object),owner:'46400000-0000-4000-8000-000000000099'},
   {...(primaryRow as object),agent:'not-a-uuid'},
   {...(primaryRow as object),runtime:'controller'},
   {...(primaryRow as object),audience:'guest'},
   {...(primaryRow as object),generation:-1},
   {...(primaryRow as object),generation:1.5},
   {...(primaryRow as object),state:'moving'},
   {...(primaryRow as object),desired:'sleeping'},
   {...(primaryRow as object),desired:'draining'},
   {...(primaryRow as object),computer:'66666666-6666-4666-8666-666666666666'},
   {...(primaryRow as object),incarnation:'77777777-7777-4777-8777-777777777777'},
  ]){
   primaryRow=badRow;
   assert.equal(await connectionServices().resolvePrimaryAgentLearning!(owner,{tool:'skills_list',arguments:{}},requestId),null);
  }
  primaryRow={owner,agent,runtime:'hermes',audience:'owner',state:'active',desired:'running',computer,incarnation,generation:0};
  enrolledRows=[{computer,incarnation,digest,owners:['46400000-0000-4000-8000-000000000099']}];
  assert.equal(await connectionServices().resolvePrimaryAgentLearning!(owner,{tool:'skills_list',arguments:{}},requestId),null);

  // Explicit primaryRuntime reader on PlatformStopReaders is honored.
  let readerCalls=0;
  enrolledRows=[{computer,incarnation,digest,owners:[owner]}];
  assert.equal(startConnectionServices(learningRpc,{...readers,primaryRuntime:async(id)=>{readerCalls++;assert.equal(id,owner);return primaryRow;}},env,verifier),true);
  const fromReader=await connectionServices().resolvePrimaryAgentLearning!(owner,{tool:'skill_view',arguments:{name:'foo'}},requestId);
  assert.equal(readerCalls,1);
  assert.equal(fromReader?.generation,0);
 } finally {rmSync(dir,{recursive:true,force:true});}
});
