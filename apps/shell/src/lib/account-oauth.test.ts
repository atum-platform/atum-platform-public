import { test } from 'node:test';
import assert from 'node:assert/strict';
import { accountOAuth, oauthTokens } from './account-oauth.ts';
import { sealProviderKey } from './provider-connection-custody.ts';

const now = 2_000_000_000_000;
const owner = '00000000-0000-4000-8000-000000000001';
const custody = {sealingKey: Buffer.alloc(32, 7), keyVersion: 1};
const jwt = (iat: number, exp: number) => `header.${Buffer.from(JSON.stringify({iat, exp})).toString('base64url')}.signature`;
const access = jwt(now/1000-3000, now/1000+600);
const tokens = {access_token: access, refresh_token: 'synthetic-refresh', expires_at_ms: now+600000, lifetime_seconds:3600};
const prepared = {state:'refresh',leaseUntil:new Date(now+300000).toISOString(),sealed:sealProviderKey(JSON.stringify(tokens),custody,'openai_codex',owner),
  connectionId:'00000000-0000-4000-8000-000000000002',revision:1,attempt:'00000000-0000-4000-8000-000000000003'};
const authority = {owner,audience:'owner',generation:1};

test('expiry is bounded by both JWT and expires_in, lifetime is measured', () => {
  assert.equal(oauthTokens({access_token:access,refresh_token:'refresh',expires_in:60},now).expires_at_ms,now+60000);
  assert.equal(oauthTokens({access_token:access,refresh_token:'refresh',expires_in:7200},now).expires_at_ms,now+600000);
  assert.throws(()=>oauthTokens({access_token:'opaque',refresh_token:'refresh'},now));
});

test('mint commits successor and returns access only; rejects non-owner before SQL',async()=>{
  const calls: Array<[string,Record<string,unknown>]> = [];
  const api = accountOAuth({custody,now:()=>now,authorizeComputer:async()=>true,
    rpc:async(name,input)=>{calls.push([name,input]);return name==='provider_oauth_prepare'?prepared:true;},
    tokenEndpoint:async(input,signal)=>{
      assert.equal(calls[0]![0],'provider_oauth_prepare');
      assert.equal(input.get('refresh_token'),tokens.refresh_token);
      assert.ok(signal instanceof AbortSignal);
      return Response.json({access_token:jwt(now/1000,now/1000+3600),refresh_token:'rotated',expires_in:3500});
    }});
  await assert.rejects(api.mint({...authority,audience:'stranger'}),/denied/);
  assert.equal(calls.length,0);
  const result = await api.mint(authority);
  assert.equal('revision' in result && result.revision,2);
  assert.ok(!('refresh_token' in result));
  assert.equal(calls[1]![1].p_outcome,'success');
  assert.ok(!JSON.stringify(calls).includes('synthetic-refresh'));
});

for (const status of [429,400,503,0]) test(`refresh failure ${status} is classified without leaking body`,async()=>{
  const outcomes: unknown[] = [];
  const api = accountOAuth({custody,now:()=>now,authorizeComputer:async()=>true,
    rpc:async(name,input)=>{if(name==='provider_oauth_finish')outcomes.push(input.p_outcome);return name==='provider_oauth_prepare'?prepared:true;},
    tokenEndpoint:async()=>{if(!status)throw new Error('secret upstream exception');return new Response('secret upstream body',{status});}});
  const result = await api.mint(authority);
  assert.deepEqual(outcomes,[status===429?'retry':status===400?'reconnect':'ambiguous']);
  assert.ok(!JSON.stringify(result).includes('secret'));
});

test('generation fenced again after refresh; stale completion cannot issue token',async()=>{
  let allowed = true;
  const api = accountOAuth({custody,now:()=>now,authorizeComputer:async()=>allowed,
    rpc:async(name)=> name==='provider_oauth_prepare'?prepared:true,
    tokenEndpoint:async()=>{allowed=false;return Response.json({access_token:jwt(now/1000,now/1000+3600),refresh_token:'rotated'});}});
  await assert.rejects(api.mint(authority),/denied/);
});

 test('short lease refuses upstream refresh before sending',async()=>{
  let sent=false;
  const api=accountOAuth({custody,now:()=>now,authorizeComputer:async()=>true,
    rpc:async(name)=>name==='provider_oauth_prepare'?{...prepared,leaseUntil:new Date(now+59000).toISOString()}:true,
    tokenEndpoint:async()=>{sent=true;throw new Error('must not send');}});
  assert.deepEqual(await api.mint(authority),{state:'degraded'});
  assert.equal(sent,false);
 });

test('HTTP mint and disconnect accept real empty POST streams, reject nonempty',async()=>{
 const {accountOAuthHttp}=await import('./account-oauth-http.ts');
 const handler=accountOAuthHttp({custody,now:()=>now,authorizeComputer:async()=>true,
   authenticateOwner:async()=>owner,authenticateComputer:async()=>authority,
   rpc:async(name)=>name==='provider_oauth_prepare'?{...prepared,state:'cached'}:true,
   tokenEndpoint:async()=>{throw new Error('must not send');}});
 for(const operation of ['mint','disconnect'] as const){
   assert.equal((await handler(new Request('https://local.test/',{method:'POST',body:''}),operation)).status,200);
   assert.equal((await handler(new Request('https://local.test/',{method:'POST',body:'x'}),operation)).status,400);
 }
});
