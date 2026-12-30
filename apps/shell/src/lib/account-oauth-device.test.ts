import {test} from 'node:test';
import assert from 'node:assert/strict';
import {openProviderKey} from './provider-connection-custody.ts';
import {accountOAuthDevice} from './account-oauth-device.ts';

test('device challenge sealed for owner; pending, exchange, expiry; no token in client result',async()=>{
  let time=1000; let pending=true; const calls:string[]=[];
  const api=accountOAuthDevice({custody:{sealingKey:Buffer.alloc(32,3),keyVersion:1},now:()=>time,
    post:async(step)=>{calls.push(step);return step==='usercode'?Response.json({user_code:'CODE',device_auth_id:'secret-challenge',interval:'5'}):
      step==='poll'?(pending?new Response('',{status:403}):Response.json({authorization_code:'auth-code',code_verifier:'verifier'})):
      Response.json({access_token:'synthetic-access',refresh_token:'synthetic-refresh'});},
    connect:async(owner,tokens)=>{assert.equal(owner,'owner');assert.equal((tokens as {refresh_token:string}).refresh_token,'synthetic-refresh');return 'connection';}});
  const started=await api.start('owner');
  assert.ok(!JSON.stringify(started).includes('secret-challenge'));
  assert.throws(()=>openProviderKey(started.ticket,{sealingKey:Buffer.alloc(32,3),keyVersion:1},'openai_codex','owner'));
  await assert.rejects(api.poll('other',started.ticket));
  assert.deepEqual(await api.poll('owner',started.ticket),{state:'pending'});
  pending=false;
  assert.deepEqual(await api.poll('owner',started.ticket),{state:'connected',connection_id:'connection'});
  assert.deepEqual(calls,['usercode','poll','poll','exchange']);
  time+=900001;
  await assert.rejects(api.poll('owner',started.ticket),/expired/);
});
