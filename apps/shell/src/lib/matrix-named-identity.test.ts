import assert from 'node:assert/strict';
import {test} from 'node:test';
import {matrixDomainHandler,MatrixAuthorityError,invalidateMatrixDomainNamedIdentity,clearMatrixDomainNamedIdentityCache,type NamedIdentityCacheOptions} from './matrix-authority.ts';
import {matrixAliasDirectory} from './matrix-alias-directory.ts';
const issuer='https://mas.test/';
function fixture(ready:boolean,cacheOptions?:NamedIdentityCacheOptions){
 const calls:Array<{name:string;args:Record<string,unknown>}>=[];let profiles=0;let active=true;let profileFails=false;let profileHangs=false;
 let introspectCalls=0;let tokenActive=true;let clock=1_000;
 let identityResponseOverride:((subject:string)=>unknown)|undefined;
 let identityDelay:Promise<void>|undefined;
 const principals=new Map<string,string>([['PERSON','42400000-0000-4000-8000-000000000001']]);
 const principalFor=(subject:string)=>{
  let id=principals.get(subject);
  if(!id){
   const n=String(principals.size+1).padStart(12,'0');
   id=`42400000-0000-4000-8000-${n}`;
   principals.set(subject,id);
  }
  return id;
 };
 const ownerFor=(subject:string)=>({issuer,subject,principal:principalFor(subject)});
 const rpc=async(name:string,args:Record<string,unknown>)=>{
  calls.push({name,args});
  if(name==='matrix_me_read'){
   const wasActive=active;
   if(identityDelay)await identityDelay;
   const subject=String(args.p_subject);
   if(identityResponseOverride)return identityResponseOverride(subject);
   if(!wasActive)throw new MatrixAuthorityError(403);
   return ready?{...ownerFor(subject),handle:{handle:'existing',generation:1},audience:'public'}:null;
  }
  if(name==='matrix_identity_handle'){
   const wasActive=active;
   if(identityDelay)await identityDelay;
   const subject=String(args.p_subject);
   if(identityResponseOverride)return identityResponseOverride(subject);
   return ready&&wasActive?{...ownerFor(subject),handle:{handle:'existing',generation:1}}:null;
  }
  if(name==='matrix_resolve_principal_named'&&!active)throw new MatrixAuthorityError(403);
  if(name==='matrix_resolve_principal_named')return {...ownerFor(String(args.p_subject)),handle:{handle:'poon_nguyen',generation:1}};
  if(name==='matrix_resolve_principal'){
   if(!active)throw new MatrixAuthorityError(403);
   return ownerFor(String(args.p_subject));
  }
  if(name==='alias_of')return {handle:ready?'existing':'poon_nguyen',generation:1};
  if(name==='alias_rename')return {handle:String(args.p_handle),state:'assigned',principal:String(args.p_target),generation:2,previous:String(args.p_from)};
  if(name==='alias_claim')return {handle:String(args.p_handle),state:'assigned',principal:String(args.p_target),generation:1};
  if(name==='roster_policy_effective')return {audience:'public',entries:[]};
  if(name==='matrix_human_user_recorded')return true;
  throw Error('unexpected '+name);
 };
 const mas={introspect:async(token:string)=>{
  introspectCalls++;
  if(!tokenActive)return {active:false};
  const sub=token.startsWith('sub:')?token.slice(4):'PERSON';
  return {active:true,sub,client_id:'native',token_type:'access_token',scope:'openid',
   nbf:Date.now()/1000-10,exp:Date.now()/1000+3600};
 },
  userMatrixId:async()=> '@user-abc:matrix.test',
  userProfile:async()=>{profiles++;if(profileHangs)return await new Promise<{displayName:string|null}>(()=>{});if(profileFails)throw Error('profile unavailable');return {displayName:'Poon Nguyen'}}};
 const handle=matrixDomainHandler({
  issuer,nativeClientId:'native',
  namedIdentityCache:{now:()=>clock,...cacheOptions},
 },mas as never,rpc,
  undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,
  matrixAliasDirectory(rpc));
 return {
  handle,calls,profiles:()=>profiles,introspectCalls:()=>introspectCalls,
  suspend:()=>active=false,
  revokeToken:()=>tokenActive=false,
  advance:(ms:number)=>{clock+=ms;},
  setIdentityResponse:(fn?:(subject:string)=>unknown)=>{identityResponseOverride=fn;},
  setIdentityDelay:(p?:Promise<void>)=>{identityDelay=p;},
  failProfile:()=>profileFails=true,hangProfile:()=>profileHangs=true,
 };
}
const request=(token='token')=>new Request('https://api.test/api/matrix/v1/aliases/current',{headers:{authorization:`Bearer ${token}`}});
const postRequest=(path:string,body:unknown,token='token')=>new Request(`https://api.test/api/matrix/v1/${path}`,{
 method:'POST',headers:{authorization:`Bearer ${token}`,'content-type':'application/json'},body:JSON.stringify(body),
});
test('first sign-in carries authenticated Matrix profile name into atomic allocator',async()=>{
 const f=fixture(false);const response=await f.handle(request(),{kind:'alias',action:'current'});
 assert.equal(response.status,200);assert.deepEqual(await response.json(),{handle:'poon_nguyen',generation:1});
 assert.equal(f.profiles(),1);
 assert.deepEqual(f.calls.find(c=>c.name==='matrix_resolve_principal_named')?.args,{p_issuer:issuer,p_subject:'PERSON',p_display_name:'Poon Nguyen'});
});
test('existing usable identity does not depend on profile service availability',async()=>{
 const f=fixture(true);assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal(f.profiles(),0);assert.equal(f.calls.some(c=>c.name==='matrix_resolve_principal_named'),false);
});

test('native profile reads keep transport errors distinct from an absent name and protect CF credentials',async()=>{
 const {masAuthority}=await import('./matrix-authority.ts');
 let body:unknown={displayname:'Poon Nguyen'};let status=200;
 const profile=masAuthority({issuer,nativeClientId:'native',introspectionClientId:'read',introspectionClientSecret:'test',
  operatorClientId:'op',operatorClientSecret:'test',adminBaseUrl:'https://admin.test',profileBaseUrl:'https://matrix.test',
  adminAccess:{clientId:'cf-id',clientSecret:'cf-secret'},roomVerifierAccessToken:'profile-test-token'},{
   synapseFetch:async(input,init)=>{
    assert.equal(new URL(String(input)).pathname,'/_matrix/client/v3/profile/%40person%3Amatrix.test');
    const headers=new Headers(init?.headers);
    assert.equal(headers.get('authorization'),'Bearer profile-test-token');
    assert.equal(headers.has('CF-Access-Client-Secret'),false);
    return Response.json(body,{status});
   },
  });
 assert.deepEqual(await profile.userProfile!('@person:matrix.test'),{displayName:'Poon Nguyen'});
 body={};assert.deepEqual(await profile.userProfile!('@person:matrix.test'),{displayName:null});
 body={error:'offline'};status=503;await assert.rejects(()=>profile.userProfile!('@person:matrix.test'),{status:503});
});

test('warm handler checks suspension again once the bounded identity TTL expires',async()=>{
 const f=fixture(true);
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
 f.suspend();
 f.advance(15_000);
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,403);
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,2);
});
test('profile outage cannot block first sign-in and passes an explicit nameless fallback',async()=>{
 const f=fixture(false);f.failProfile();
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal(f.calls.find(c=>c.name==='matrix_resolve_principal_named')?.args.p_display_name,null);
});

test('slow profile enrichment is bounded and cannot hold first sign-in open',async()=>{
 const f=fixture(false);f.hangProfile();const start=Date.now();
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.ok(Date.now()-start<2000);
 assert.equal(f.calls.find(c=>c.name==='matrix_resolve_principal_named')?.args.p_display_name,null);
});

test('caches active named identity within TTL while always running MAS introspection first',async()=>{
 const f=fixture(true);
 for(let i=0;i<5;i++){
  assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
  f.advance(2_000);
 }
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,1);
 assert.equal(f.introspectCalls(),5);

 // Revoked MAS token is rejected with 401 before touching the warm identity cache.
 f.revokeToken();
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,401);
 assert.equal(f.introspectCalls(),6);
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,1);
});

test('deduplicates concurrent in-flight named identity lookups and populates cache once',async()=>{
 const f=fixture(true);
 let release!:()=>void;
 f.setIdentityDelay(new Promise<void>(resolve=>{release=resolve;}));
 const pending=[0,1,2,3].map(()=>f.handle(request(),{kind:'alias',action:'current'}));
 release();
 const responses=await Promise.all(pending);
 assert.deepEqual(responses.map(r=>r.status),[200,200,200,200]);
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,1);
 // Subsequent request within TTL hits the cached entry.
 f.setIdentityDelay(undefined);
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,1);
});

test('never caches errors, non-active states, legacy fallbacks, or missing-handle identities',async()=>{
 // 1. 403 / 503 errors are never cached.
 const fErr=fixture(false);
 fErr.suspend();
 assert.equal((await fErr.handle(request(),{kind:'alias',action:'current'})).status,403);
 assert.equal((await fErr.handle(request(),{kind:'alias',action:'current'})).status,403);
 assert.equal(fErr.calls.filter(c=>c.name==='matrix_identity_handle').length,2);

 // 2. Missing handle is never cached.
 const fMissing=fixture(true);
 fMissing.setIdentityResponse(sub=>({issuer,subject:sub,principal:'42400000-0000-4000-8000-000000000001'}));
 assert.equal((await fMissing.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal((await fMissing.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal(fMissing.calls.filter(c=>c.name==='matrix_identity_handle').length,2);

 // 3. Non-active state is never cached.
 const fSuspended=fixture(true);
 fSuspended.setIdentityResponse(sub=>({issuer,subject:sub,principal:'42400000-0000-4000-8000-000000000001',
  handle:{handle:'existing',generation:1},state:'suspended'}));
 assert.equal((await fSuspended.handle(request(),{kind:'alias',action:'current'})).status,403);
 assert.equal((await fSuspended.handle(request(),{kind:'alias',action:'current'})).status,403);
 assert.equal(fSuspended.calls.filter(c=>c.name==='matrix_identity_handle').length,2);

 // 4. Legacy fallback is never cached.
 const fLegacy=fixture(true);
 fLegacy.setIdentityResponse(()=>({legacy:true}));
 assert.equal((await fLegacy.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal((await fLegacy.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal(fLegacy.calls.filter(c=>c.name==='matrix_identity_handle').length,2);
 assert.equal(fLegacy.calls.filter(c=>c.name==='matrix_resolve_principal').length,2);
});

test('evicts least-recently-used entries when maxEntries is reached',async()=>{
 const f=fixture(true,{maxEntries:2,ttlMs:15_000});
 const idCount=()=>f.calls.filter(c=>c.name==='matrix_identity_handle').length;
 // Load A and B (order: A, B).
 assert.equal((await f.handle(request('sub:A'),{kind:'alias',action:'current'})).status,200);
 assert.equal((await f.handle(request('sub:B'),{kind:'alias',action:'current'})).status,200);
 assert.equal(idCount(),2);
 // Touch A to promote it to MRU (order: B, A).
 assert.equal((await f.handle(request('sub:A'),{kind:'alias',action:'current'})).status,200);
 assert.equal(idCount(),2);
 // Insert C -> evicts LRU B (order: A, C).
 assert.equal((await f.handle(request('sub:C'),{kind:'alias',action:'current'})).status,200);
 assert.equal(idCount(),3);
 // A is still cached; B must re-query.
 assert.equal((await f.handle(request('sub:A'),{kind:'alias',action:'current'})).status,200);
 assert.equal(idCount(),3);
 assert.equal((await f.handle(request('sub:B'),{kind:'alias',action:'current'})).status,200);
 assert.equal(idCount(),4);
});

test('handle rename, fresh routes, and explicit invalidation evict cached identity immediately',async()=>{
 // 1. Alias rename bypasses and invalidates cache immediately.
 const f=fixture(true);
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,1);
 const rename=await f.handle(postRequest('aliases/rename',{
  handle:'renamed_user',from:'existing',requestId:'42400000-0000-4000-8000-000000000099',
 }),{kind:'alias',action:'rename'});
 assert.equal(rename.status,200);
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,2);
 // Next read after rename must re-query because rename evicted the entry.
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,3);

 // 2. Explicit invalidation (e.g. account deletion fence) evicts immediately and sees suspension at t+0.
 f.suspend();
 invalidateMatrixDomainNamedIdentity(f.handle,issuer,'PERSON');
 assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,403);
 assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,4);

 // 2b. Full cache clear evicts all cached entries immediately.
 const fClear=fixture(true);
 assert.equal((await fClear.handle(request('sub:A'),{kind:'alias',action:'current'})).status,200);
 assert.equal((await fClear.handle(request('sub:B'),{kind:'alias',action:'current'})).status,200);
 clearMatrixDomainNamedIdentityCache(fClear.handle);
 assert.equal((await fClear.handle(request('sub:A'),{kind:'alias',action:'current'})).status,200);
 assert.equal(fClear.calls.filter(c=>c.name==='matrix_identity_handle').length,3);

 // 3. Fresh route (/me) bypasses warm cache immediately on suspension via single-RPC matrix_me_read.
 const fMe=fixture(true);
 assert.equal((await fMe.handle(request(),{kind:'alias',action:'current'})).status,200);
 fMe.suspend();
 const meRes=await fMe.handle(new Request('https://api.test/api/matrix/v1/me',{headers:{authorization:'Bearer token'}}),'me');
 assert.equal(meRes.status,403);
 assert.equal(fMe.calls.filter(c=>c.name==='matrix_me_read').length,1);
 assert.equal(fMe.calls.filter(c=>c.name==='roster_policy_effective').length,0);
 assert.equal(fMe.profiles(),0);

 // 4. Invalidation during an in-flight read prevents stale resolution from populating cache.
 const fRace=fixture(true);
 let release!:()=>void;
 fRace.setIdentityDelay(new Promise<void>(resolve=>{release=resolve;}));
 const inFlight=fRace.handle(request(),{kind:'alias',action:'current'});
 // Allow introspect microtask to run and enter resolveNamedIdentity.
 await new Promise(resolve=>setTimeout(resolve,10));
 invalidateMatrixDomainNamedIdentity(fRace.handle,issuer,'PERSON');
 fRace.suspend();
 release();
 assert.equal((await inFlight).status,200);
 fRace.setIdentityDelay(undefined);
 assert.equal((await fRace.handle(request(),{kind:'alias',action:'current'})).status,403);
 assert.equal(fRace.calls.filter(c=>c.name==='matrix_identity_handle').length,2);
});

test('suspension immediately fences private reads, assistant selection and writes despite a warm cache',async()=>{
 for (const [req, resource] of [
  [request(), 'agents'],
  [request(), 'agent-model-bootstrap'],
  [request(), 'provider-connections'],
  [request(), 'wallet'],
  [request(), 'wallet-history'],
  [request(), 'cloud-status'],
  [request(), 'cloud-file-status'],
  [request(), 'official-accounts'],
  [request(), 'pet-roaming'],
  [request(), 'owner-location'],
  [request(), 'device-services'],
  [new Request(request().url+'?assistantId=42400000-0000-4000-8000-000000000001',{headers:request().headers}), {kind:'alias',action:'current'}],
  [postRequest('agents',{}),'agents'],
  [postRequest('aliases/invite',{}),{kind:'alias',action:'invite'}],
 ] as const) {
  const f=fixture(true);
  assert.equal((await f.handle(request(),{kind:'alias',action:'current'})).status,200);
  f.suspend();
  assert.equal((await f.handle(req,resource)).status,403);
  assert.equal(f.calls.filter(c=>c.name==='matrix_identity_handle').length,2);
 }
});

test('/me uses single-RPC matrix_me_read for steady-state accounts and falls back on first sign-in',async()=>{
 const f=fixture(true);
 f.setIdentityResponse(sub=>({issuer,subject:sub,principal:'42400000-0000-4000-8000-000000000001',
  handle:{handle:'existing',generation:1},audience:'internal'}));
 const res=await f.handle(new Request('https://api.test/api/matrix/v1/me',{headers:{authorization:'Bearer token'}}),'me');
 assert.equal(res.status,200);
 assert.deepEqual(await res.json(),{issuer,subject:'PERSON',principal:'42400000-0000-4000-8000-000000000001',betaFeatures:true});
 assert.deepEqual(f.calls.map(c=>c.name),['matrix_me_read']);

 // Invalid audience in matrix_me_read fails closed to betaFeatures: false without extra DB RPCs.
 const fBadAud=fixture(true);
 fBadAud.setIdentityResponse(sub=>({issuer,subject:sub,principal:'42400000-0000-4000-8000-000000000001',
  handle:{handle:'existing',generation:1},audience:'unexpected'}));
 const badAudRes=await fBadAud.handle(new Request('https://api.test/api/matrix/v1/me',{headers:{authorization:'Bearer token'}}),'me');
 assert.equal(badAudRes.status,200);
 assert.deepEqual(await badAudRes.json(),{issuer,subject:'PERSON',principal:'42400000-0000-4000-8000-000000000001',betaFeatures:false});
 assert.deepEqual(fBadAud.calls.map(c=>c.name),['matrix_me_read']);

 // First sign-in (matrix_me_read returns null) runs profile enrichment + matrix_resolve_principal_named + roster_policy_effective.
 const fFirst=fixture(false);
 const firstRes=await fFirst.handle(new Request('https://api.test/api/matrix/v1/me',{headers:{authorization:'Bearer token'}}),'me');
 assert.equal(firstRes.status,200);
 assert.deepEqual(await firstRes.json(),{issuer,subject:'PERSON',principal:'42400000-0000-4000-8000-000000000001',betaFeatures:false});
 assert.deepEqual(fFirst.calls.map(c=>c.name),['matrix_me_read','matrix_resolve_principal_named','roster_policy_effective']);
});
