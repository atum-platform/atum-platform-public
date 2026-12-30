import assert from 'node:assert/strict';
import { test } from 'node:test';
import { hashSkillBundleFiles, MAX_SKILL_BUNDLE_REQUEST_BYTES } from './assistant-content.ts';
import { matrixAgentDefinitions } from './matrix-agent-definitions.ts';
import { matrixDomainHandler, MatrixAuthorityError, matrixRpcError, type MatrixAgentResource } from './matrix-authority.ts';
import { domainRpcError, type RpcErrorShape } from './domain-rpc-error.ts';

const owner = { issuer: 'https://mas.example/', subject: 'owner', principal: '14100000-0000-4000-8000-000000000001' };
const assistant = '14100000-0000-4000-8000-000000000002';
const originAgent = '14100000-0000-4000-8000-000000000003';
const targetAgent = '14100000-0000-4000-8000-000000000004';
const avatarUpload = '14100000-0000-4000-8000-000000000005';
const definition = { schema_version: 1, soul: '# Helpful', model_alias: 'binh-minh', reasoning: null, skills: [] };
const write = { expected_definition_revision: 0, expected_identity_revision: 1, display_name: 'Helper', avatar: '', definition };
const raw = Buffer.from('---\nname: custom\ndescription: My custom instructions\n---\nHelp me.');
const sha256 = hashSkillBundleFiles([{ path: 'SKILL.md',raw }]);
const bundle = { schema_version: 1,sha256,files: [{ path: 'SKILL.md',content_base64: raw.toString('base64') }] };
const defResource: MatrixAgentResource = { kind: 'agent', id: assistant, action: 'definition' };
const presentationResource: MatrixAgentResource = { kind: 'agent', id: assistant, action: 'presentation' };
const routinesResource: MatrixAgentResource = { kind: 'agent', id: assistant, action: 'routines' };
const memoryResource: MatrixAgentResource = { kind: 'agent', id: assistant, action: 'memory' };
const routineId='14100000-0000-4000-8000-000000000006';
const routineRequest='14100000-0000-4000-8000-000000000007';
const routineRunsResource: MatrixAgentResource={kind:'agent',id:assistant,action:'routine-runs',routineId};
const skillResource: MatrixAgentResource = { kind: 'agent', id: assistant, action: 'skill', sha256 };
function request(method = 'GET',body?: unknown,headers?: Record<string,string>) {
  return new Request('https://domain.example/api/matrix/v1/agents', { method,
    headers: { authorization: 'Bearer domain-token', ...(body===undefined ? {} : { 'content-type': 'application/json' }), ...headers },
    ...(body===undefined ? {} : { body: JSON.stringify(body) }) });
}
function fixture(options: { deny?: number; uploadFails?: boolean; download?: unknown; expired?: boolean;
  writeError?: Parameters<typeof matrixRpcError>[0]; avatar?: boolean; memoryResponse?: unknown;
  memoryError?: RpcErrorShape } = {}) {
  const calls: Array<{name:string;args:any}> = [];
  const storage = { storage: { from(bucket: string) {
    if (bucket === 'atum-avatars-v1') return {
      async upload(path:string,bytes:Buffer,config:unknown) {
        calls.push({name:'avatar-upload',args:{path,bytes:Buffer.from(bytes),config}});
        return {error:options.uploadFails ? new Error('private upstream detail') : null};
      },
      getPublicUrl(path:string) { return {data:{publicUrl:`https://cdn.atum.test/${path}`}}; },
    };
    assert.equal(bucket,'assistant-skills');
    return {
      async upload(path: string, bytes: Buffer, config: unknown) {
        calls.push({ name:'upload',args:{path,body:JSON.parse(bytes.toString()),config} });
        return {error: options.uploadFails ? new Error('private upstream detail') : null};
      },
      async download(path: string) {
        calls.push({ name:'download',args:path });
        return {data: options.download===undefined ? null : new Blob([JSON.stringify(options.download)]),error:null};
      }
    };
  } } };
  const rpc = async (name: string,args: Record<string,unknown>) => {
    calls.push({name,args});
    if (name==='matrix_resolve_principal') return owner;
    if (options.deny) throw new MatrixAuthorityError(options.deny as 403);
    if (name==='matrix_write_agent_definition' && options.writeError) throw matrixRpcError(options.writeError);
    if (name==='matrix_agents_projection') return [{id:assistant,roomId:null}];
    if (name==='matrix_read_agent_definition') return options.avatar
      ? {assistant:{principal:targetAgent},definition:null,definition_revision:0,identity_revision:1}
      : { definition: null,definition_revision:0,identity_revision:1 };
    if (name==='matrix_read_agent_presentation') return {profile:'atum.agent-presentation/1',assistant_id:assistant,
      assistant_principal:targetAgent,title:null,mark:{shape:'circle',color:'blue'},
      default_mark:{shape:'circle',color:'blue'},avatar_url:null,identity_revision:1};
    if (name==='matrix_agent_routines') return {profile:'atum.agent-routines/1',assistantId:assistant,legacyState:'clear',routines:[]};
    if (name==='matrix_agent_routine_mutate') return {profile:'atum.agent-routines/1',routine:{id:routineId}};
    if (name==='matrix_agent_routine_runs') return {profile:'atum.agent-routine-runs/1',routineId,runs:[]};
    if ((name==='matrix_read_agent_memory' || name==='matrix_write_agent_memory') && options.memoryError) {
      throw domainRpcError(name,options.memoryError);
    }
    if (name==='matrix_read_agent_memory') return options.memoryResponse ?? {
      assistant_id:assistant,revision:0,enabled:false,snapshot:{memory:[],user:[]},
    };
    if (name==='matrix_write_agent_memory') return options.memoryResponse ?? {
      assistant_id:assistant,revision:Number(args.p_expected_revision)+1,enabled:args.p_sync_enabled,snapshot:args.p_snapshot,
    };
    if (name==='matrix_reserve_agent_avatar_upload') return {uploadId:avatarUpload,storageBucket:'atum-avatars-v1',
      storagePath:`assistants/principals/${owner.principal}/${assistant}/${avatarUpload}.png`,contentType:'image/png',
      expiresAt:new Date(Date.now()+60_000).toISOString()};
    if (name==='matrix_complete_agent_avatar_upload') return {avatarUrl:`https://cdn.atum.test/assistants/principals/${owner.principal}/${assistant}/${avatarUpload}.png`};
    if (name==='matrix_read_agent_pet') return { owner:owner.principal,agent:assistant,revision:0,pet:null,provenance:null };
    return { storage_path:'attacker/chosen.json' };
  };
  const handle = matrixDomainHandler({issuer:owner.issuer,nativeClientId:'native'}, {
    async introspect() { return { active: !options.expired,sub:owner.subject,client_id:'native',token_type:'access_token',scope:'openid',
      nbf: Date.now()/1000-5,exp:Date.now()/1000+60 }; },
    async session() { throw new Error('unexpected enrollment'); },
    async agentUser() { throw new Error('unexpected provisioning'); },
    async userStatus() { throw new Error('definition reads never check agent status'); }
  },rpc,undefined,undefined,undefined,matrixAgentDefinitions(rpc,()=> storage as any));
  return {handle,calls};
}

test('agent reads use only the MAS principal, preserve empty definition and private response headers', async () => {
  const f=fixture();
  const list=await f.handle(request(),'agents');
  assert.equal(list.status,200);
  assert.deepEqual(await list.json(),[{id:assistant,roomId:null}]);
  const response=await f.handle(request(),defResource);
  assert.equal(response.headers.get('cache-control'),'no-store');
  assert.deepEqual(await response.json(),{definition:null,definition_revision:0,identity_revision:1});
  assert.deepEqual(f.calls.at(-1),{name:'matrix_read_agent_definition',args:{p_owner:owner.principal,p_assistant:assistant}});
  assert.equal((await f.handle(request('PUT',write),'agents')).status,400);
  assert.equal((await f.handle(request('POST',write),defResource)).status,400);
});

test('profile management forwards only the authenticated owner, explicit origin, and closed request', async () => {
  const f=fixture();
  const profileRequest={operation:'update',target:targetAgent,expectedDefinitionRevision:3,
    expectedIdentityRevision:2,displayName:'Researcher',soul:'# Researcher'};
  const response=await f.handle(request('POST',{originPrincipal:originAgent,request:profileRequest}),'agent-profiles');
  assert.equal(response.status,200);
  assert.deepEqual(f.calls.at(-1),{name:'matrix_agent_profiles',args:{
    p_owner:owner.principal,p_origin:originAgent,p_input:profileRequest,
  }});
  for(const body of [null,{}, {originPrincipal:originAgent}, {originPrincipal:'not-a-principal',request:{}},
    {originPrincipal:originAgent,request:[],owner:owner.principal}]) {
    const bad=fixture();
    assert.equal((await bad.handle(request('POST',body),'agent-profiles')).status,400);
    assert.deepEqual(bad.calls.map(call=>call.name),['matrix_resolve_principal']);
  }
  assert.equal((await fixture().handle(request('GET'),'agent-profiles')).status,400);
});

test('pet reads preserve absent state and pet edits pass only authenticated ownership and typed preferences',async () => {
  const resource: MatrixAgentResource={kind:'agent',id:assistant,action:'pet'};
  const f=fixture();
  const response=await f.handle(request(),resource);
  assert.equal(response.status,200);
  assert.equal(response.headers.get('cache-control'),'no-store');
  assert.deepEqual(await response.json(),{owner:owner.principal,agent:assistant,revision:0,pet:null,provenance:null});
  assert.deepEqual(f.calls.at(-1),{name:'matrix_read_agent_pet',args:{p_owner:owner.principal,p_assistant:assistant}});
  for(const pet of [{ref:{kind:'bundled',slug:'gigi'},enabled:true,scale:1},{ref:null,enabled:false,scale:0.5}]) {
    assert.equal((await f.handle(request('PUT',{expected_revision:0,pet}),resource)).status,200);
    assert.deepEqual(f.calls.at(-1),{name:'matrix_write_agent_pet',args:{p_owner:owner.principal,p_assistant:assistant,expected_revision:0,new_pet:pet}});
  }
  assert.ok(f.calls.every(c=>['matrix_resolve_principal','matrix_read_agent_pet','matrix_write_agent_pet'].includes(c.name)));
});

test('agent presentation reads and fenced writes accept only title and the closed mark vocabulary',async()=>{
  const f=fixture();
  const read=await f.handle(request(),presentationResource);
  assert.equal(read.status,200);
  assert.equal((await read.json()).profile,'atum.agent-presentation/1');
  assert.deepEqual(f.calls.at(-1),{name:'matrix_read_agent_presentation',args:{p_owner:owner.principal,p_assistant:assistant}});
  const body={expected_identity_revision:7,title:'Research partner',mark:{shape:'spark',color:'violet'}};
  assert.equal((await f.handle(request('PUT',body),presentationResource)).status,200);
  assert.deepEqual(f.calls.at(-1),{name:'matrix_write_agent_presentation',args:{p_owner:owner.principal,
    p_assistant:assistant,p_expected_identity_revision:7,p_title:'Research partner',p_mark_shape:'spark',p_mark_color:'violet'}});
  for(const invalid of [null,{}, {...body,owner:owner.principal},{...body,expected_identity_revision:0},
    {...body,title:7},{...body,mark:{...body.mark,shape:'blob'}},{...body,mark:{...body.mark,color:'#fff'}},
    {...body,mark:{...body.mark,secret:'x'}},'x'.repeat(4097)]) {
    const bad=fixture();
    assert.equal((await bad.handle(request('PUT',invalid),presentationResource)).status,400);
    assert.deepEqual(bad.calls.map(call=>call.name),['matrix_resolve_principal']);
  }
  assert.equal((await fixture().handle(request('POST',body),presentationResource)).status,400);
});

test('routine list, full replacement mutations and run history use only typed owner routes',async()=>{
  const f=fixture();
  assert.equal((await f.handle(request(),routinesResource)).status,200);
  assert.deepEqual(f.calls.at(-1),{name:'matrix_agent_routines',args:{p_owner:owner.principal,p_assistant:assistant}});
  const create={operation:'create',requestId:routineRequest,title:'Morning brief',instruction:'Summarize my priorities.',
    schedule:{kind:'weekly',hour:8,minute:30,weekdays:[1,2,3,4,5]},timezone:'Asia/Ho_Chi_Minh',enabled:true,notifications:true};
  assert.equal((await f.handle(request('POST',create),routinesResource)).status,200);
  assert.deepEqual(f.calls.at(-1),{name:'matrix_agent_routine_mutate',args:{p_owner:owner.principal,p_assistant:assistant,p_input:create}});
  const update={...create,operation:'update',routineId,expectedRevision:1,requestId:'14100000-0000-4000-8000-000000000008'};
  assert.equal((await f.handle(request('POST',update),routinesResource)).status,200);
  for(const operation of ['run','delete']) {
    const body={operation,requestId:operation==='run'?'14100000-0000-4000-8000-000000000009':'14100000-0000-4000-8000-00000000000a',
      routineId,expectedRevision:2};
    assert.equal((await f.handle(request('POST',body),routinesResource)).status,200);
  }
  assert.equal((await f.handle(request(),routineRunsResource)).status,200);
  assert.deepEqual(f.calls.at(-1),{name:'matrix_agent_routine_runs',args:{p_owner:owner.principal,p_assistant:assistant,p_routine:routineId}});
});

test('routine transport rejects raw cron, unsafe fields, malformed timezones and invalid schedule bounds',async()=>{
  const base={operation:'create',requestId:routineRequest,title:'Brief',instruction:'Summarize.',
    schedule:{kind:'daily',hour:8,minute:0},timezone:'Asia/Ho_Chi_Minh',enabled:true,notifications:true};
  for(const body of [null,{}, {...base,owner:owner.principal},{...base,cron:'0 8 * * *'},
    {...base,schedule:'0 8 * * *'},{...base,schedule:{kind:'daily',hour:24,minute:0}},
    {...base,schedule:{kind:'once',runAt:'tomorrow at eight'}},
    {...base,schedule:{kind:'weekly',hour:8,minute:0,weekdays:[1,1]}},
    {...base,schedule:{kind:'monthly',day:29,hour:8,minute:0}},
    {...base,instruction:'x'.repeat(20_001)},{...base,timezone:'x'.repeat(65)}]) {
    const f=fixture();
    assert.equal((await f.handle(request('POST',body),routinesResource)).status,400);
    assert.deepEqual(f.calls.map(call=>call.name),['matrix_resolve_principal']);
  }
  assert.equal((await fixture().handle(request('PUT',base),routinesResource)).status,400);
  const badRuns=fixture();
  assert.equal((await badRuns.handle(request(),{...routineRunsResource,routineId:'not-a-uuid'})).status,400);
  assert.deepEqual(badRuns.calls.map(call=>call.name),['matrix_resolve_principal']);
});

test('Matrix-native memory reads enable an absent home and writes preserve owner-bound CAS truth',async()=>{
  const f=fixture();
  const read=await f.handle(request(),memoryResource);
  assert.equal(read.status,200);
  assert.deepEqual(await read.json(),{assistant_id:assistant,revision:0,enabled:true,snapshot:{memory:[],user:[]}});
  assert.deepEqual(f.calls.at(-1),{name:'matrix_read_agent_memory',args:{
    p_owner:owner.principal,p_assistant:assistant,
  }});

  const snapshot={memory:['Prefers concise updates'],user:['Name is Raymond']};
  const writeResponse=await f.handle(request('PUT',{expected_revision:0,enabled:false,snapshot}),memoryResource);
  assert.equal(writeResponse.status,200);
  assert.deepEqual(await writeResponse.json(),{assistant_id:assistant,revision:1,enabled:false,snapshot});
  assert.deepEqual(f.calls.at(-1),{name:'matrix_write_agent_memory',args:{
    p_owner:owner.principal,p_assistant:assistant,p_expected_revision:0,
    p_sync_enabled:false,p_snapshot:snapshot,
  }});
  const enabled=await f.handle(request('PUT',{expected_revision:1,enabled:true,
    snapshot:{memory:['shared'],user:['shared']}}),memoryResource);
  assert.equal(enabled.status,200);
  assert.deepEqual(await enabled.json(),{assistant_id:assistant,revision:2,enabled:true,
    snapshot:{memory:['shared'],user:['shared']}});
});

test('Matrix-native memory rejects identity injection, invalid snapshots, stale writes and malformed provider truth',async()=>{
  const valid={expected_revision:0,enabled:true,snapshot:{memory:[],user:[]}};
  for(const body of [null,{}, {...valid,owner:owner.principal},{...valid,target_user_id:owner.principal},
    {...valid,assistant_id:assistant},{...valid,sync_enabled:true},{...valid,expected_revision:-1},
    {...valid,expected_revision:0.5},{...valid,expected_revision:Number.MAX_SAFE_INTEGER+1},{...valid,enabled:'yes'},
    {...valid,snapshot:{memory:[],user:[],secret:'no'}},
    {...valid,snapshot:{memory:['same','same'],user:[]}},
    {...valid,snapshot:{memory:[],user:['same','same']}},
    {...valid,snapshot:{memory:[' padded '],user:[]}},
    {...valid,snapshot:{memory:[],user:[' padded ']}},
    {...valid,snapshot:{memory:['x'.repeat(65_537)],user:[]}},
    {...valid,snapshot:{memory:[],user:['x'.repeat(65_537)]}},
    {...valid,snapshot:{memory:Array.from({length:513},(_,index)=>String(index)),user:[]}},
    {...valid,snapshot:{memory:[],user:Array.from({length:513},(_,index)=>String(index))}}]) {
    const f=fixture();
    assert.equal((await f.handle(request('PUT',body),memoryResource)).status,400);
    assert.deepEqual(f.calls.map(call=>call.name),['matrix_resolve_principal']);
  }
  assert.equal((await fixture().handle(request('POST',valid),memoryResource)).status,400);
  assert.equal((await fixture({deny:409}).handle(request('PUT',valid),memoryResource)).status,409);

  for(const [memoryError,status] of [
    [{code:'P0002',message:'assistant_not_found'},404],
    [{code:'P0001',message:'matrix_not_found'},404],
    [{code:'P0001',message:'matrix_denied'},403],
    [{code:'22023',message:'invalid_memory'},400],
    [{code:'PT409',message:'revision_conflict'},409],
    [{code:'XX000',message:'private database detail'},503],
  ] as const) {
    const response=await fixture({memoryError}).handle(request('PUT',valid),memoryResource);
    assert.equal(response.status,status);
    assert.deepEqual(await response.json(),{error:`matrix_${status}`});
  }

  for(const memoryResponse of [
    {assistant_id:originAgent,revision:0,enabled:false,snapshot:{memory:[],user:[]}},
    {assistant_id:assistant,revision:0,enabled:false,snapshot:{memory:[],user:[]},secret:'no'},
    {assistant_id:assistant,revision:0,enabled:false,snapshot:{memory:['unexpected'],user:[]}},
    {assistant_id:assistant,revision:1,enabled:false,snapshot:{memory:[' duplicated ',' duplicated '],user:[]}},
  ]) {
    const f=fixture({memoryResponse});
    const response=await f.handle(request(),memoryResource);
    assert.equal(response.status,503);
    assert.deepEqual(await response.json(),{error:'matrix_503'});
  }
  for(const memoryResponse of [
    {assistant_id:originAgent,revision:1,enabled:true,snapshot:{memory:[],user:[]}},
    {assistant_id:assistant,revision:2,enabled:true,snapshot:{memory:[],user:[]}},
    {assistant_id:assistant,revision:1,enabled:true,snapshot:{memory:[],user:[]},secret:'no'},
    {assistant_id:assistant,revision:1,enabled:true,snapshot:{memory:[' duplicated ',' duplicated '],user:[]}},
  ]) {
    const f=fixture({memoryResponse});
    const response=await f.handle(request('PUT',valid),memoryResource);
    assert.equal(response.status,503);
    assert.deepEqual(await response.json(),{error:'matrix_503'});
  }
});

test('pet edits reject client provenance, foreign owners, malformed preferences and oversized bodies',async () => {
  const resource: MatrixAgentResource={kind:'agent',id:assistant,action:'pet'};
  const pet={ref:{kind:'bundled',slug:'gigi'},enabled:true,scale:1};
  const body={expected_revision:0,pet};
  for(const input of [null,{}, {...body,owner:owner.principal},{...body,provenance:'default'},
    {...body,expected_revision:-1},{...body,expected_revision:0.5},{...body,expected_revision:Number.MAX_SAFE_INTEGER+1},
    {...body,pet:null},{...body,pet:{...pet,enabled:'yes'}},{...body,pet:{...pet,scale:0}},
    {...body,pet:{...pet,path:'/private'}},{...body,pet:{...pet,ref:{kind:'bundled',slug:'../gigi'}}},'x'.repeat(4097)]) {
    const f=fixture();
    assert.equal((await f.handle(request('PUT',input),resource)).status,400);
    assert.deepEqual(f.calls.map(c=>c.name),['matrix_resolve_principal']);
  }
  const f=fixture();
  assert.equal((await f.handle(request('POST',body),resource)).status,400);
  assert.equal((await f.handle(request('GET',undefined,{authorization:''}),resource)).status,401);
  assert.equal((await f.handle(request('GET',undefined,{origin:'https://domain.example'}),resource)).status,403);
  assert.equal((await fixture({expired:true}).handle(request(),resource)).status,401);
  for(const deny of [403,404,409,503]) {
    const blocked=fixture({deny});
    const response=await blocked.handle(request('PUT',body),resource);
    assert.equal(response.status,deny);
    assert.equal(response.headers.get('cache-control'),'no-store');
    assert.deepEqual(await response.json(),{error:`matrix_${deny}`});
  }
});

test('definition writes reuse portable allowlist, reject actor/config/memory and preserve revision conflict', async () => {
  const f=fixture();
  assert.equal((await f.handle(request('PUT',write),defResource)).status,200);
  assert.deepEqual(f.calls.at(-1),{name:'matrix_write_agent_definition',args:{p_owner:owner.principal,p_assistant:assistant,
    expected_definition_revision:0,expected_identity_revision:1,new_display_name:'Helper',new_avatar:'',new_definition:definition}});
  for(const body of [null,{...write,p_owner:owner.principal},{...write,expected_definition_revision:-1},
    {...write,definition:{...definition,memory:['secret']}},{...write,definition:{...definition,model_alias:'https://attacker'}},
    {...write,definition:{...definition,skills:[{name:'../escape',sha256}]}}]) {
    const bad=fixture();
    assert.equal((await bad.handle(request('PUT',body),defResource)).status,400);
    assert.equal(bad.calls.length,1);
  }
  const stale=fixture({deny:409});
  const response=await stale.handle(request('PUT',write),defResource);
  assert.equal(response.status,409);
  assert.deepEqual(await response.json(),{error:'matrix_409'});
});

test('agent avatar writes bind the route assistant to the canonical target principal',async () => {
  const f=fixture({avatar:true});
  const resource:MatrixAgentResource={kind:'agent',id:assistant,action:'avatar'};
  const photo=Buffer.from([137,80,78,71,13,10,26,10]);
  const body={originPrincipal:originAgent,targetPrincipal:targetAgent,
    avatar:{type:'image/png',base64:photo.toString('base64')}};
  const response=await f.handle(request('PUT',body),resource);
  assert.equal(response.status,200);
  assert.deepEqual(f.calls.map(call=>call.name),['matrix_resolve_principal','matrix_read_agent_definition',
    'matrix_reserve_agent_avatar_upload','avatar-upload','matrix_complete_agent_avatar_upload','matrix_read_agent_definition']);
  assert.deepEqual(f.calls[2]!.args,{p_owner:owner.principal,p_origin:originAgent,p_target:targetAgent,p_content_type:'image/png'});

  const wrong=fixture({avatar:true});
  assert.equal((await wrong.handle(request('PUT',{...body,targetPrincipal:originAgent}),resource)).status,400);
  assert.deepEqual(wrong.calls.map(call=>call.name),['matrix_resolve_principal','matrix_read_agent_definition']);

  const owned=fixture({avatar:true});
  const ownerResponse=await owned.handle(request('PUT',{...body,originPrincipal:null}),resource);
  assert.equal(ownerResponse.status,200);
  assert.deepEqual(owned.calls[2]!.args,{p_owner:owner.principal,p_origin:null,p_target:targetAgent,p_content_type:'image/png'});
});

test('auth failure and denied/missing/catalog resources never access Storage or disclose details',async () => {
  for(const status of [403,404,409,503]) {
    const f=fixture({deny:status});
    const response=await f.handle(request(),skillResource);
    assert.equal(response.status,status);
    assert.deepEqual(f.calls.map(c=>c.name),['matrix_resolve_principal','matrix_agent_skill']);
  }
  for(const headers of [{authorization:''},{origin:'https://domain.example'}]) {
    const f=fixture();
    assert.ok([401,403].includes((await f.handle(request('GET',undefined,headers),'agents')).status));
    assert.deepEqual(f.calls,[]);
  }
  const expired=fixture({expired:true});
  assert.equal((await expired.handle(request(),'agents')).status,401);
  assert.deepEqual(expired.calls,[]);
});

test('skill upload reserves, derives its own owner path, uploads immutable bytes, then confirms',async () => {
  const f=fixture();
  const response=await f.handle(request('PUT',bundle),skillResource);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{sha256,status:'available'});
  assert.deepEqual(f.calls.map(c=>c.name),['matrix_resolve_principal','matrix_agent_skill','upload','matrix_agent_skill']);
  assert.equal(f.calls[1]!.args.p_operation,'reserve');
  assert.deepEqual(f.calls[2]!.args,{path:`p/${owner.principal}/${sha256}.json`,body:bundle,
    config:{contentType:'application/json',upsert:false}});
  assert.equal(f.calls[3]!.args.p_operation,'confirm');
  assert.equal(f.calls[3]!.args.p_bytes,Buffer.byteLength(JSON.stringify(bundle)));
});

test('ambiguous uploads confirm only an existing verified bundle; missing/corrupt bytes stay unavailable',async () => {
  for(const download of [undefined,{...bundle,sha256:'b'.repeat(64)},bundle]) {
    const f=fixture({uploadFails:true,download});
    const response=await f.handle(request('PUT',bundle),skillResource);
    assert.equal(response.status,download===bundle ? 200 : 503);
    assert.equal(f.calls.filter(c=>c.args?.p_operation==='confirm').length,download===bundle ? 1 : 0);
  }
});

test('skill read validates immutable bytes and no empty success is returned on storage outage',async () => {
  for(const download of [undefined,{...bundle,files:[]},bundle]) {
    const f=fixture({download});
    const response=await f.handle(request(),skillResource);
    assert.equal(response.status,download===bundle ? 200 : 503);
    assert.equal(f.calls.at(-1)?.args,`p/${owner.principal}/${sha256}.json`);
  }
});

test('bounded bodies and untrusted IDs/digests fail before a content RPC or storage access',async () => {
  const invalidResources: MatrixAgentResource[]=[{...defResource,id:'../x'}, {...skillResource,sha256:'bad'} as MatrixAgentResource];
  for(const resource of invalidResources) {
    const f=fixture();assert.equal((await f.handle(request(),resource)).status,400);
    assert.equal(f.calls.length,1);
  }
  for(const [resource,size] of [[defResource,262145],[skillResource,MAX_SKILL_BUNDLE_REQUEST_BYTES+1]] as const) {
    const f=fixture();
    const response=await f.handle(request('PUT','x'.repeat(size)),resource);
    assert.equal(response.status,400);assert.equal(f.calls.length,1);
  }
  const f=fixture();assert.equal((await f.handle(request('PUT',{...bundle,sha256:'b'.repeat(64)}),skillResource)).status,400);
  assert.equal(f.calls.length,1);
});

test('a refused name answers 422 with the rule\'s code; conflicts and other SQL errors keep their statuses', async () => {
  for (const [writeError,status,body] of [
    [{code:'22023',message:'assistant_name_invalid'},422,{error:'assistant_name_invalid'}],
    [{code:'22023',message:'assistant_name_reserved'},422,{error:'assistant_name_reserved'}],
    [{code:'23505',message:'assistant_name_taken'},422,{error:'assistant_name_taken'}],
    [{code:'23514',message:'new row for relation "assistants" violates check constraint "assistants_display_name_valid"'},422,
      {error:'assistant_name_invalid'}],
    [{code:'23514',message:'new row for relation "handles" violates check constraint "handles_assistant_name_valid"'},422,
      {error:'assistant_name_invalid'}],
    [{code:'PT409',message:'revision_conflict'},409,{error:'matrix_409'}],
    [{code:'PT409',message:'catalog_owned'},409,{error:'matrix_409'}],
    [{code:'22023',message:'some other private detail'},503,{error:'matrix_503'}],
  ] as const) {
    const f=fixture({writeError});
    const response=await f.handle(request('PUT',{...write,display_name:'Moon'}),defResource);
    assert.equal(response.status,status,JSON.stringify(writeError));
    assert.equal(response.headers.get('cache-control'),'no-store');
    assert.deepEqual(await response.json(),body);
  }
});

test('first Google admission uses the authenticated owner and server prompt, never client execution fields',async()=>{
  const base={operation:'first_learning',action:'admit',locale:'en'};
  const f=fixture();
  assert.equal((await f.handle(request('POST',base),routinesResource)).status,200);
  const call=f.calls.at(-1)!;
  assert.equal(call.name,'matrix_first_learning');
  const legacy=fixture();
  assert.equal((await legacy.handle(request('POST',{...base,operation:'first_run_google'}),routinesResource)).status,200);
  assert.equal(legacy.calls.at(-1)!.name,'matrix_first_learning');
  assert.equal(call.args.p_owner,owner.principal);
  assert.equal(call.args.p_assistant,assistant);
  assert.match(call.args.p_instruction,/atum_google_readonly/);
  assert.match(call.args.p_instruction,/Never invent/);
  for(const extra of [{owner:'someone-else'},{prompt:'send mail'},{model:'free'},{executionProfile:'other'},
    {requestId:routineRequest},{action:'run'},{locale:'xx'}]) {
    const bad=fixture();
    assert.equal((await bad.handle(request('POST',{...base,...extra}),routinesResource)).status,400);
    assert.ok(!bad.calls.some(c=>c.name==='matrix_first_learning'));
  }
  assert.equal((await fixture({deny:403}).handle(request('POST',base),routinesResource)).status,403);
});
