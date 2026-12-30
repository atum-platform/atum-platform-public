import test from 'node:test';
import assert from 'node:assert/strict';
import {hostOwnerBearer} from './host-owner-bearer.ts';
import {BoundaryError} from './connection-device-flow.ts';
import type {MatrixAuthorityConfig} from './matrix-authority.ts';
const config = {issuer:'https://mas.test',nativeClientId:'desktop',iosDomainClientId:'phone'} as MatrixAuthorityConfig;
const principal='46400000-0000-4000-8000-000000000001';
const valid={active:true,client_id:'desktop',token_type:'access_token',sub:'owner',scope:'openid',exp:Date.now()/1000+3600,nbf:0,iss:config.issuer};
const request=(header='Bearer synthetic')=>new Request('https://shell.test/api/host/stop',{headers:{authorization:header}});
for(const client of ['desktop','phone']){
 test(`native ${client} bearer resolves verified principal`,async()=>{
  const verify=hostOwnerBearer(config,{introspect:async()=>({...valid,client_id:client})},async(name,input)=>{
   assert.equal(name,'matrix_identity_handle');assert.deepEqual(input,{p_issuer:config.issuer,p_subject:'owner'});return {principal};
  });
  assert.equal(await verify(request()),principal);
 });
}
for(const patch of [{active:false},{client_id:'process'},{token_type:'refresh_token'},{scope:'other'},{exp:0},{nbf:Date.now()/1000+600},{iss:'https://foreign.test'}]){
 test(`refuses inadmissible introspection ${JSON.stringify(patch)}`,async()=>{
  const verify=hostOwnerBearer(config,{introspect:async()=>({...valid,...patch})},async()=>{throw Error('RPC accessed');});
  await assert.rejects(verify(request()),error=>error instanceof BoundaryError && error.status===401);
 });
}
for(const header of ['','Basic synthetic','Bearer two tokens',`Bearer ${'x'.repeat(16385)}`]){
 test(`refuses malformed bearer length ${header.length}`,async()=>{
  const verify=hostOwnerBearer(config,{introspect:async()=>{throw Error('introspection accessed');}},async()=>null);
  await assert.rejects(verify(request(header)),error=>error instanceof BoundaryError && error.status===401);
 });
}
test('legacy and absent handles use the native principal resolver',async()=>{
 for(const ready of [null,{legacy:true}]){
  const names:string[]=[];
  const verify=hostOwnerBearer(config,{introspect:async()=>valid},async name=>{names.push(name);return name==='matrix_identity_handle'?ready:{principal};});
  assert.equal(await verify(request()),principal);assert.deepEqual(names,['matrix_identity_handle','matrix_resolve_principal']);
 }
});
for(const value of [null,{}, {principal:'bad'}]){
 test(`refuses malformed principal ${JSON.stringify(value)}`,async()=>{
  const verify=hostOwnerBearer(config,{introspect:async()=>valid},async()=>value);
  await assert.rejects(verify(request()),error=>error instanceof BoundaryError && error.status===401);
 });
}
for(const stage of ['mas','matrix_identity_handle','matrix_resolve_principal']) {
 test(`returns 503 for ${stage} outage without leaking details`,async()=>{
  const verify=hostOwnerBearer(config,{introspect:async()=>{if(stage==='mas') throw Error('private outage');return valid;}},async name=>{
   if(name===stage) throw Error('private outage'); return null;
  });
  await assert.rejects(verify(request()),error=>error instanceof BoundaryError && error.status===503 && error.message==='connection_boundary');
 });
}
test('denied principal is 401, including the composition RPC error cause',async()=>{
 for(const error of [{message:'matrix_denied',code:'P0001'},new Error('connection_authority_unavailable',{cause:{message:'matrix_denied',code:'P0001'}})]) {
  const verify=hostOwnerBearer(config,{introspect:async()=>valid},async()=>{throw error;});
  await assert.rejects(verify(request()),error=>error instanceof BoundaryError && error.status===401);
 }
});
