import assert from 'node:assert/strict';
import {test} from 'node:test';

import {credentialDigest} from './cloud-execution-authority.ts';
import {matrixCompanyProjectReaderController} from './matrix-company-project-reader-controller.ts';
import {MatrixAuthorityError,type MasAuthority} from './matrix-authority.ts';

const issuer='https://project-reader.test/';
const controller='75000000-0000-4000-8000-000000000001';
const executor='75000000-0000-4000-8000-000000000002';
const readerPrincipal='75000000-0000-4000-8000-000000000003';
const company='75000000-0000-4000-8000-000000000004';
const project='75000000-0000-4000-8000-000000000005';
const channel='75000000-0000-4000-8000-000000000006';
const source='75000000-0000-4000-8000-000000000007';
const holder='75000000-0000-4000-8000-000000000008';
const operationId='75000000-0000-4000-8000-000000000009';
const readerUserId='@project-reader:project-reader.test';
const roomId='!project:project-reader.test';
const leaseToken='l'.repeat(64);
const bearer='c'.repeat(43);
const sessionId='PROJECTREADERSESSION';
const file={v:1,company_id:company,channel_id:channel,file_id:'75000000-0000-4000-8000-000000000010',
  revision:1,name:'plan.pdf',content_type:'application/pdf',size:12,sha256:'a'.repeat(64)};

function assignment(overrides:Record<string,unknown>={}) {
  return {schemaVersion:2,executorId:executor,readerPrincipal,readerUserId,deviceId:'ATUM_PROJECT_READER_DEVICE',
    assignmentEpoch:1,storeGeneration:1,custodyGeneration:1,sessionState:'active',trustState:'active',
    role:'shared_project_source_reader',capabilityProfile:'team_space_project_sources_only',...overrides};
}
function binding(overrides:Record<string,unknown>={}) {
  return {schemaVersion:2,reader:assignment(),companyId:company,projectId:project,
    _issuer:issuer,_masUser:'PROJECTREADER',_sessionId:sessionId,...overrides};
}
function privateWork() {
  return {companyId:company,projectId:project,authorityGeneration:4,sourceGeneration:2,
    assignment:assignment(),sources:[{sourceId:source,kind:'channel',channelId:channel,roomState:'ready',
      membershipState:'ready',roomId}],_issuer:issuer,_masUser:'PROJECTREADER',_sessionId:sessionId};
}
function plan(needsReconcile=true) {
  return {companyId:company,channelId:channel,roomId,companyGeneration:4,channelGeneration:2,
    desiredReaders:[{executorId:executor,readerPrincipal,readerUserId,assignmentEpoch:1}],
    excludedReaders:[],needsReconcile};
}
function request(path:string,body?:Record<string,unknown>,query='',headers:Record<string,string>={}) {
  return new Request(`https://api.test/company-project-readers/${path}${query}`,{method:body?'POST':'GET',headers:{
    authorization:`Bearer ${bearer}`,'x-atum-controller':controller,...body?{'content-type':'application/json'}:{},...headers,
  },...body?{body:JSON.stringify(body)}:{}});
}
function fixture(options:{enabled?:boolean;work?:unknown;provider?:'ok'|'throw'|'503'|'malformed'|'bad-token'|'short-token';
  status?:'active'|'locked';custodyConflict?:boolean;receiptConflict?:boolean;briefEnabled?:boolean;
  commitThrows?:boolean;staleBegin?:boolean;retain?:'throw'|'fresh';createState?:boolean;
  afterRotate?:'locked'|'epoch_moved'}={}) {
  const calls:Array<{name:string;args:Record<string,unknown>}>=[];const sessions:string[]=[];let begins=0;
  const current=()=>options.createState?binding({reader:assignment({sessionState:'absent',trustState:'pending',
    custodyGeneration:0}),_sessionId:null}):binding();
  const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:'',matrixUser:''}),
    userStatus:async()=>options.afterRotate==='locked'&&sessions.includes('rotate')?'locked':options.status??'active',userMatrixId:async()=>readerUserId,
    session:async action=>{sessions.push(action);if(action==='revoke')return null;if(options.provider==='throw')throw Error('down');
      if(options.provider==='503')throw new MatrixAuthorityError(503,undefined,undefined,undefined,'mas_unavailable');
      if(options.provider==='malformed')return {errors:[{title:'down'}]};
      return {data:{id:sessionId,attributes:{access_token:options.provider==='bad-token'?'':options.provider==='short-token'?'short-but-not-empty':'reader-access-token-0123456789abcdef',
        expires_at:new Date(Date.now()+60_000).toISOString()}}};}};
  const rpc=async(name:string,args:Record<string,unknown>)=>{
    calls.push({name,args});assert.equal(args.p_controller,controller);assert.equal(args.p_credential_digest,credentialDigest(bearer));
    if(name==='company_project_reader_session_retain'){assert.equal(args.p_executor,executor);
      if(options.retain==='throw')throw new MatrixAuthorityError(503);
      return {schemaVersion:2,retained:options.retain!=='fresh'};}
    if(name==='company_project_reader_work')return options.work??{schemaVersion:2,readers:[privateWork()],nextCursor:null};
    if(name==='company_project_reader_membership_work')return {schemaVersion:2,memberships:[plan()],nextCursor:null};
    if(name==='company_project_reader_channel_members')return plan(false);
    if(name==='company_project_reader_membership_reconciled')return {schemaVersion:2,reconciled:true,companyId:company,channelId:channel,roomId};
    if(name==='company_project_reader_receipt_commit'){
      if(options.receiptConflict)throw new MatrixAuthorityError(409);
      return {schemaVersion:2,recorded:true,sourceId:source,lastIngestedAt:'2026-10-15T10:00:00+00:00'};
    }
    if(name==='company_project_brief_commit')return {schemaVersion:3,accepted:true,briefVersion:1,baseVersion:1,
      sourceGeneration:2,asOf:'2026-10-15T10:00:00+00:00'};
    if(name==='company_project_reader_file_grant')return {schemaVersion:2,state:'ready',sourceId:source,file,
      downloadGrant:{expiresAtMs:Date.now()+60_000}};
    assert.equal(name,'company_project_reader_controller');assert.equal(args.p_executor,executor);
    const input=args.p_input as {operation:string;action?:string};
    if(input.operation==='plan')return options.afterRotate==='epoch_moved'&&sessions.includes('rotate')
      ?binding({reader:assignment({assignmentEpoch:2})}):current();
    if(input.operation==='lease-acquire')return {schemaVersion:2,held:true,executorId:executor,holderId:holder,
      leaseToken,leaseGeneration:1,assignmentEpoch:1,acquiredAt:Date.now()-100,expiresAt:Date.now()+90_000};
    if(input.operation==='custody-get')return {schemaVersion:2,executorId:executor,assignmentEpoch:1,
      storeGeneration:1,generation:1,sealed:'s'.repeat(64)};
    if(input.operation==='custody-put'){
      if(options.custodyConflict)throw new MatrixAuthorityError(409);
      return {schemaVersion:2,executorId:executor,assignmentEpoch:1,storeGeneration:1,generation:1,
        sealed:(input as unknown as {sealed:string}).sealed};
    }
    if(input.operation==='session-begin'){begins++;return {...current(),sessionOperationId:operationId,action:input.action,
      providerAllowed:!(options.staleBegin&&begins===1)};}
    if(input.operation==='session-commit'){
      if(options.commitThrows)throw new MatrixAuthorityError(503,undefined,undefined,undefined,'store_unavailable');
      return {schemaVersion:2,committed:true,sessionState:'active'};}
    if(input.operation==='session-abandon')return {schemaVersion:2,abandoned:true,sessionState:'revoking'};
    if(input.operation==='session-revoked')return {schemaVersion:2,revoked:true,sessionState:'revoked'};
    throw Error(`unexpected ${input.operation}`);
  };
  return {calls,sessions,handle:matrixCompanyProjectReaderController({issuer},mas,rpc,{
    enabled:()=>options.enabled!==false,briefEnabled:()=>options.briefEnabled!==false,
    driveServerUrl:()=> 'https://drive.project-reader.test/',
  })};
}

test('reader work strips MAS/session fields and exposes only the per-project assignment and selected sources',async()=>{
  const f=fixture();const response=await f.handle(request('work'),['work']);
  assert.equal(response.status,200);const text=await response.text();const body=JSON.parse(text);
  assert.deepEqual(body,{schemaVersion:2,items:[{companyId:company,projectId:project,authorityGeneration:4,
    sourceGeneration:2,assignment:assignment(),sources:[{sourceId:source,kind:'channel',channelId:channel,
      roomState:'ready',membershipState:'ready',roomId}]}],nextCursor:null});
  assert.doesNotMatch(text,/PROJECTREADERSESSION|_issuer|_masUser/);
});

test('membership work, current channel members and exact manager acknowledgement stay on the service boundary',async()=>{
  const f=fixture();
  const work=await f.handle(request('membership-work'),['membership-work']);
  assert.deepEqual(await work.json(),{schemaVersion:2,items:[plan()],nextCursor:null});
  const members=await f.handle(request('channel-members',undefined,`?companyId=${company}&channelId=${channel}`),['channel-members']);
  assert.deepEqual(await members.json(),plan(false));
  const input={schemaVersion:2,operation:'reconciled',companyId:company,channelId:channel,roomId,
    companyGeneration:4,channelGeneration:2,managerAssignmentEpoch:1,holderId:holder,leaseToken,
    desiredReaderPrincipals:[readerPrincipal],excludedReaderPrincipals:[],policyWitness:'b'.repeat(64)};
  const acknowledged=await f.handle(request('membership',input),['membership']);
  assert.deepEqual(await acknowledged.json(),{schemaVersion:2,reconciled:true,companyId:company,channelId:channel,roomId});
  assert.deepEqual(f.calls.at(-1)?.args.p_input,input);
});

test('lease, custody and current receipt map to closed v2 SQL shapes',async()=>{
  const f=fixture();
  const lease=await f.handle(request(`${executor}/lease`,{schemaVersion:2,operation:'acquire',assignmentEpoch:1,holderId:holder}),
    [executor,'lease']);
  assert.equal((await lease.json() as {state:string}).state,'held');
  const custody=await f.handle(request(`${executor}/custody`,{schemaVersion:2,operation:'get',assignmentEpoch:1,
    holderId:holder,leaseToken,storeGeneration:1}),[executor,'custody']);
  assert.equal((await custody.json() as {sealedCiphertext:string}).sealedCiphertext,'s'.repeat(64));
  const receipt={schemaVersion:2,operation:'commit',companyId:company,projectId:project,sourceId:source,kind:'channel',
    authorityGeneration:4,sourceGeneration:2,assignmentEpoch:1,holderId:holder,leaseToken,state:'live',
    observedAt:'2026-10-15T10:00:00+00:00',roomId,throughEventId:'$event:project-reader.test',policyWitness:'b'.repeat(64)};
  const recorded=await f.handle(request(`${executor}/receipt`,receipt),[executor,'receipt']);
  assert.equal((await recorded.json() as {recorded:boolean}).recorded,true);
  assert.deepEqual(f.calls.at(-1)?.args.p_input,receipt);
});

test('file receipt is exact and renderer authority or unexpected fields are rejected before SQL',async()=>{
  const f=fixture();const receipt={schemaVersion:2,operation:'commit',companyId:company,projectId:project,
    sourceId:source,kind:'company_file',authorityGeneration:4,sourceGeneration:2,assignmentEpoch:1,
    holderId:holder,leaseToken,state:'live',observedAt:'2026-10-15T10:00:00+00:00',file};
  assert.equal((await f.handle(request(`${executor}/receipt`,receipt),[executor,'receipt'])).status,200);
  const before=f.calls.length;
  assert.equal((await f.handle(request(`${executor}/receipt`,{...receipt,actor:readerPrincipal}),[executor,'receipt'])).status,400);
  assert.equal(f.calls.length,before+1); // current binding is re-proven; malformed receipt never reaches receipt SQL.
  assert.equal(f.calls.at(-1)?.name,'company_project_reader_controller');
});

test('file observation exposes one raw grant only after SQL receives its digest and exact source fences',async()=>{
  const f=fixture();const input={schemaVersion:2,operation:'observe_file',companyId:company,projectId:project,
    sourceId:source,authorityGeneration:4,sourceGeneration:2,assignmentEpoch:1,holderId:holder,leaseToken};
  const response=await f.handle(request(`${executor}/file-grant`,input),[executor,'file-grant']);
  assert.equal(response.status,200);const body=await response.json() as any;
  assert.equal(body.serverUrl,'https://drive.project-reader.test');
  assert.match(body.downloadGrant.token,/^[A-Za-z0-9_-]{43}$/);
  const call=f.calls.at(-1)!;assert.equal(call.name,'company_project_reader_file_grant');
  assert.deepEqual(call.args.p_input,input);assert.match(String(call.args.p_token_digest),/^[a-f0-9]{64}$/);
  assert.equal(JSON.stringify(call.args).includes(body.downloadGrant.token),false);
});

test('brief commit carries only bounded cited items through the held reader boundary',async()=>{
  const f=fixture();const input={schemaVersion:3,operation:'commit_brief',companyId:company,projectId:project,
    authorityGeneration:4,sourceGeneration:2,assignmentEpoch:1,holderId:holder,leaseToken,
    observations:[{kind:'channel',sourceId:source,roomId,throughEventId:'$event:project-reader.test',
      policyWitness:'b'.repeat(64),observedAt:'2026-10-15T10:00:00+00:00'}],
    items:[{itemId:'d'.repeat(64),section:'decision',excerpt:'Ship Friday.',citation:{kind:'channel',
      sourceId:source,channelId:channel,eventId:'$decision:project-reader.test',at:'2026-10-15T09:59:00+00:00'}}],
    gaps:[],observedAt:'2026-10-15T10:00:00+00:00'};
  const response=await f.handle(request(`${executor}/brief`,input),[executor,'brief']);
  assert.equal(response.status,200);assert.deepEqual(await response.json(),{schemaVersion:3,accepted:true,
    briefVersion:1,baseVersion:1,sourceGeneration:2,asOf:'2026-10-15T10:00:00+00:00'});
  assert.equal(f.calls.at(-1)?.name,'company_project_brief_commit');
  assert.deepEqual(f.calls.at(-1)?.args.p_input,input);
  const malformed=await f.handle(request(`${executor}/brief`,{...input,
    items:[{...input.items[0],citation:{...input.items[0]!.citation,roomId}}]}),[executor,'brief']);
  assert.equal(malformed.status,400);
  assert.equal(f.calls.at(-1)?.name,'company_project_reader_controller');
  const malformedFile=await f.handle(request(`${executor}/brief`,{...input,observations:[{kind:'company_file',
    sourceId:source,file:{...file,sha256:'bad'},observedAt:'2026-10-15T10:00:00+00:00'}],items:[]}),[executor,'brief']);
  assert.equal(malformedFile.status,400);
  assert.equal(f.calls.at(-1)?.name,'company_project_reader_controller');
});

test('brief commit remains independently default-off before reader or MAS authority work',async()=>{
  const f=fixture({briefEnabled:false});const response=await f.handle(request(`${executor}/brief`,{
    schemaVersion:3,operation:'commit_brief'}),[executor,'brief']);
  assert.equal(response.status,503);assert.deepEqual(f.calls,[]);assert.deepEqual(f.sessions,[]);
});

test('session returns a token only after MAS, fresh assignment and SQL commit all agree',async()=>{
  const f=fixture();const response=await f.handle(request(`${executor}/session`,{schemaVersion:2,operation:'rotate',
    assignmentEpoch:1,holderId:holder,leaseToken,storeGeneration:1}),[executor,'session']);
  assert.equal(response.status,200);assert.match(await response.text(),/reader-access-token/);
  assert.deepEqual(f.sessions,['rotate']);
  assert.deepEqual(f.calls.filter(call=>call.name==='company_project_reader_controller')
    .map(call=>(call.args.p_input as {operation:string}).operation),['plan','session-begin','plan','session-commit']);
});

const readerOperations=(f:ReturnType<typeof fixture>)=>f.calls.map(call=>call.name==='company_project_reader_controller'?
  (call.args.p_input as {operation:string}).operation:call.name);
const rotateBody={schemaVersion:2,operation:'rotate',assignmentEpoch:1,holderId:holder,leaseToken,storeGeneration:1};

test('an unknown-outcome rotation keeps the live reader session: no revoke, retried next cycle',async()=>{
  const warn=console.warn;const lines:string[]=[];console.warn=(line:string)=>void lines.push(line);
  try{
    for(const [options,code] of [
      [{provider:'throw'},'provider_internal'],[{provider:'503'},'provider_mas_unavailable'],
      [{provider:'malformed'},'provider_response_invalid'],[{provider:'bad-token'},'provider_response_invalid'],
      [{provider:'short-token'},'provider_response_invalid'],
      [{commitThrows:true},'commit_refused'],
    ] as const){
      lines.length=0;const f=fixture(options);
      const response=await f.handle(request(`${executor}/session`,rotateBody),[executor,'session']);
      assert.equal(response.status,503,code);
      assert.doesNotMatch(await response.text(),/PROJECTREADERSESSION|reader-access-token/);
      assert.deepEqual(f.sessions,['rotate'],`${code}: the live reader session is never revoked`);
      const operations=readerOperations(f);
      assert.ok(!operations.includes('session-abandon')&&!operations.includes('session-revoked'),code);
      assert.deepEqual(f.calls.find(call=>call.name==='company_project_reader_session_retain')?.args.p_input,
        {schemaVersion:1,operationId,sessionId,stale:false},code);
      assert.deepEqual(lines,[`[company-project-reader] session_rotation_kept code=${code} retain=retained operation=${operationId}`]);
    }
  }finally{console.warn=warn;}
});

test('a known post-issuance withdrawal of the reader revokes the exact session; a moved fence keeps it',async()=>{
  const f=fixture({afterRotate:'locked'});
  const response=await f.handle(request(`${executor}/session`,rotateBody),[executor,'session']);
  assert.equal(response.status,403);assert.doesNotMatch(await response.text(),/PROJECTREADERSESSION|reader-access-token/);
  assert.deepEqual(f.sessions,['rotate','revoke']);
  assert.ok(readerOperations(f).includes('session-abandon')&&readerOperations(f).includes('session-revoked'));
  const moved=fixture({afterRotate:'epoch_moved'});
  assert.equal((await moved.handle(request(`${executor}/session`,rotateBody),[executor,'session'])).status,403);
  assert.deepEqual(moved.sessions,['rotate']);
  assert.ok(readerOperations(moved).includes('company_project_reader_session_retain'));
  assert.ok(!readerOperations(moved).includes('session-abandon'));
});

test('a reader rotate left pending by a dead request is taken over only once SQL proves it stale',async()=>{
  const f=fixture({staleBegin:true});
  assert.equal((await f.handle(request(`${executor}/session`,rotateBody),[executor,'session'])).status,200);
  assert.deepEqual(readerOperations(f),['plan','session-begin','company_project_reader_session_retain','session-begin',
    'plan','session-commit']);
  const fresh=fixture({staleBegin:true,retain:'fresh'});
  assert.equal((await fresh.handle(request(`${executor}/session`,rotateBody),[executor,'session'])).status,503);
  assert.deepEqual(fresh.sessions,[]);
});

test('a malformed provider create is abandoned and revoked without leaking provider material',async()=>{
  const f=fixture({provider:'bad-token',createState:true});const response=await f.handle(request(`${executor}/session`,{
    ...rotateBody,operation:'create'}),[executor,'session']);
  assert.equal(response.status,503);assert.doesNotMatch(await response.text(),/PROJECTREADERSESSION|reader-access-token/);
  assert.deepEqual(f.sessions,['create','revoke']);
  const operations=f.calls.filter(call=>call.name==='company_project_reader_controller')
    .map(call=>(call.args.p_input as {operation:string}).operation);
  assert.ok(operations.includes('session-abandon'));assert.ok(operations.includes('session-revoked'));
});

test('locked identity, disabled gate, mixed browser headers, bad cursors and overfull work fail closed',async()=>{
  const locked=fixture({status:'locked'});
  assert.equal((await locked.handle(request(`${executor}/lease`,{schemaVersion:2,operation:'acquire',assignmentEpoch:1,
    holderId:holder}),[executor,'lease'])).status,403);
  const disabled=fixture({enabled:false});assert.equal((await disabled.handle(request('work'),['work'])).status,503);
  const mixed=fixture();assert.equal((await mixed.handle(request('work',undefined,'',{'x-atum-company':company}),['work'])).status,400);
  assert.equal((await mixed.handle(request('work',undefined,'?cursor=not+opaque'),['work'])).status,400);
  const overflow=fixture({work:{schemaVersion:2,readers:Array.from({length:101},()=>privateWork()),nextCursor:null}});
  assert.equal((await overflow.handle(request('work'),['work'])).status,503);
});

test('stale epochs, changed custody and older receipts retain distinct closed failures',async()=>{
  const stale=fixture();
  const staleLease=await stale.handle(request(`${executor}/lease`,{schemaVersion:2,operation:'acquire',
    assignmentEpoch:2,holderId:holder}),[executor,'lease']);
  assert.equal(staleLease.status,403);assert.deepEqual(await staleLease.json(),{errcode:'matrix_denied',reason:'denied'});
  assert.deepEqual(stale.calls.map(call=>call.name),['company_project_reader_controller']);

  const custody=fixture({custodyConflict:true});
  const custodyResponse=await custody.handle(request(`${executor}/custody`,{schemaVersion:2,operation:'put',
    assignmentEpoch:1,holderId:holder,leaseToken,storeGeneration:1,sealedCiphertext:'z'.repeat(64)}),
    [executor,'custody']);
  assert.equal(custodyResponse.status,409);assert.deepEqual(await custodyResponse.json(),{errcode:'matrix_conflict',reason:'conflict'});

  const receipt=fixture({receiptConflict:true});
  const receiptResponse=await receipt.handle(request(`${executor}/receipt`,{schemaVersion:2,operation:'commit',
    companyId:company,projectId:project,sourceId:source,kind:'channel',authorityGeneration:4,
    sourceGeneration:2,assignmentEpoch:1,holderId:holder,leaseToken,state:'live',
    observedAt:'2026-10-15T09:59:59+00:00',roomId,throughEventId:'$event:project-reader.test',
    policyWitness:'b'.repeat(64)}),[executor,'receipt']);
  assert.equal(receiptResponse.status,409);assert.deepEqual(await receiptResponse.json(),{errcode:'matrix_conflict',reason:'conflict'});
});
