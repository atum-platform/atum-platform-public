import assert from 'node:assert/strict';
import test from 'node:test';
import { companyHostRoute } from './company-host.ts';
import {createHash} from 'node:crypto';
import {MatrixAuthorityError} from './matrix-authority.ts';
import {hostCalls,hostRequest,hostBinding,otherId} from '../../../../spec/company-host/fixtures.ts';

function boundary() {
  let current=structuredClone(hostBinding),denied=false,calls=0;
  let after:()=>void=()=>{};
  const route=companyHostRoute({enrollments:async()=>[{computer:hostBinding.computer,incarnation:hostBinding.incarnation,
    digest:createHash('sha256').update('host-secret').digest('hex'),owners:[hostBinding.owner]}],
    rpc:async(name)=>{
      if(name==='company_host_binding') {if(denied) throw new MatrixAuthorityError(403);return current;}
      assert.equal(name,'company_host_execute');calls++;after();return {native:true};
    },verifyEvidence:async()=>({serverVerified:true})});
  return {route,calls:()=>calls,deny:()=>{denied=true;},change:(key:string,value:unknown)=>{current={...current,[key]:value};},
    after:(work:()=>void)=>{after=work;}};
}
function request(value:unknown,headers:Record<string,string>={}) {
  return new Request('https://shell.invalid/api/matrix/v1/cloud/host/company',{method:'POST',headers:{
    'X-Atum-Host-Bridge-Contract':'atum.s2.host-bridge/1.0.0','X-Atum-Company-Host':'1',
    'content-type':'application/json',authorization:'Bearer host-secret','X-Atum-Runtime-Credential':'runtime-secret',
    ...((value as any)?.source?.room === taskRoom ? { 'x-atum-company-task-source': JSON.stringify({ channelId: cardId, memberPrincipal: cardId, admissionGeneration: 42, channelGeneration: 1, threadRootEventId: '$original-thread:test' }) } : {}),
    'X-Atum-Computer':hostBinding.computer,'X-Atum-Incarnation':hostBinding.incarnation,...headers},body:JSON.stringify(value)});
}

test('interrupted host body is unavailable, malformed JSON is refused', async () => {
  const { route } = boundary();
  const base = request({});
  const interrupted = new ReadableStream<Uint8Array>({
    start(controller) { controller.error(new Error('transport interrupted')); },
  });
  for (const [body, status, state] of [[interrupted, 503, 'unavailable'], ['{', 400, 'refused']] as const) {
    const init = { method: 'POST', headers: base.headers, body, duplex: 'half' };
    const result = await route(new Request(base.url, init));
    assert.equal(result.status, status);
    assert.deepEqual(await result.json(), { state });
  }
  assert.equal(interrupted.locked, false);
});

const enrolledHost = {
  computer: hostBinding.computer, incarnation: hostBinding.incarnation,
  digest: createHash('sha256').update('host-secret').digest('hex'), owners: [hostBinding.owner],
};
const dynamicOnly = {
  companyS2RuntimeEnabled: () => true,
  enrollments: async (runtime?: boolean) => runtime ? [enrolledHost] : [],
};

test('flag off keeps ordinary company routes static-only and blocks S2 before enrollment', async () => {
  const lookups: Array<boolean | undefined> = [];
  const deps = {
    companyS2RuntimeEnabled: () => false,
    enrollments: async (runtime?: boolean) => { lookups.push(runtime); return runtime ? [enrolledHost] : []; },
    rpc: async () => assert.fail('unexpected SQL'),
    verifyEvidence: async () => assert.fail('unexpected evidence'),
  };
  for (const mode of ['binding', 'execute', 'source', 'people', 'board-execution'] as const) {
    assert.equal((await companyHostRoute(deps, mode)(request({}))).status, 403, mode);
    assert.deepEqual(lookups.splice(0), [false]);
  }
  for (const mode of ['turn', 'source', 'health'] as const) {
    assert.equal((await companyHostRoute(deps, mode)(request({ request: {} }))).status, 503, mode);
  }
  assert.deepEqual(lookups, []);
});

test('turn, v2 source and health never admit a static-only host', async () => {
  for (const mode of ['turn', 'source', 'health'] as const) {
    const lookups: Array<boolean | undefined> = [];
    const route = companyHostRoute({
      companyS2RuntimeEnabled: () => true,
      enrollments: async runtime => { lookups.push(runtime); return runtime ? [] : [enrolledHost]; },
      rpc: async () => assert.fail('unexpected SQL'),
      verifyEvidence: async () => assert.fail('unexpected evidence'),
    }, mode);
    assert.equal((await route(request({ request: {} }))).status, 403, mode);
    assert.deepEqual(lookups, [true]);
  }
});

test('mixed host admits both owners only for the exact attested computer, incarnation and digest', async () => {
  const pilot = '77000000-0000-4000-8000-000000000099';
  let owner = pilot;
  let runtimeHost = enrolledHost;
  const route = companyHostRoute({
    companyS2RuntimeEnabled: () => true,
    enrollments: async runtime => runtime ? [runtimeHost] : [{ ...enrolledHost, owners: [pilot] }],
    rpc: async () => ({ ...hostBinding, owner, companyId: owner, payer: owner, budgetScope: owner,
      audience: { kind: 'company', id: owner } }),
    verifyEvidence: async () => ({}),
  }, 'binding');
  assert.equal((await route(request({}))).status, 200);
  owner = otherId;
  assert.equal((await route(request({}))).status, 403);
  owner = hostBinding.owner;
  assert.equal((await route(request({}))).status, 200);
  for (const headers of [{ authorization: 'Bearer wrong' }, { 'X-Atum-Computer': otherId },
    { 'X-Atum-Incarnation': otherId }]) {
    assert.equal((await route(request({}, headers))).status, 403);
  }
  for (const mismatch of [{ computer: otherId }, { incarnation: otherId }, { digest: '0'.repeat(64) },
    { digest: enrolledHost.digest.toUpperCase() }]) {
    runtimeHost = { ...enrolledHost, ...mismatch };
    assert.equal((await route(request({}))).status, 403);
  }
});

test('an empty runtime registry preserves pilots but a failed lookup is unavailable', async () => {
  let unavailable = false;
  const route = companyHostRoute({
    companyS2RuntimeEnabled: () => true,
    enrollments: async runtime => {
      if (!runtime) return [enrolledHost];
      if (unavailable) throw new MatrixAuthorityError(403);
      return [];
    },
    rpc: async () => hostBinding, verifyEvidence: async () => ({}),
  }, 'binding');
  assert.equal((await route(request({}))).status, 200);
  unavailable = true;
  assert.equal((await route(request({}))).status, 503);
});

for(const call of hostCalls) {
  test(`${call.operation}: allow current exact company binding`,async()=>{
    const b=boundary();const result=await b.route(request(hostRequest(call)));
    assert.equal(result.status,200);assert.equal(b.calls(),1);
    const answer=await result.json();assert.equal(answer.operation,call.operation);
    assert.deepEqual(answer.binding,hostBinding);
  });
  for(const kind of ['wrong company','removed member','private pair crossing','stale generation','revoked binding','payer mismatch'])
    test(`${call.operation}: deny ${kind}`,async()=>{
      const b=boundary();const value=hostRequest(call);
      if(kind==='wrong company') {value.binding={...value.binding,owner:otherId,companyId:otherId,payer:otherId,budgetScope:otherId,audience:{kind:'company',id:otherId}};}
      if(kind==='removed member' || kind==='revoked binding') b.deny();
      if(kind==='private pair crossing') {
        Object.assign(value.binding,{audience:{kind:'member',id:otherId},memberPrincipal:otherId,
          membershipIncarnation:otherId,budgetScope:otherId});
      }
      if(kind==='stale generation') b.change('generation',2);
      if(kind==='payer mismatch') value.binding={...value.binding,payer:otherId};
      const result=await b.route(request(value));
      assert.ok([400,403].includes(result.status),`${kind}: ${result.status}`);assert.equal(b.calls(),0);
    });
}
test('revocation during domain I/O discards result, not empty success',async()=>{
  const b=boundary();b.after(()=>b.deny());
  const response=await b.route(request(hostRequest(hostCalls[0])));
  assert.equal(response.status,403);assert.equal((await response.json()).effectOutcome,'completed');
  assert.equal(b.calls(),1);
});
test('a lost dispatch response is explicitly unknown, never proof of no effect',async()=>{
  const route=companyHostRoute({enrollments:async()=>[{computer:hostBinding.computer,incarnation:hostBinding.incarnation,
    digest:createHash('sha256').update('host-secret').digest('hex'),owners:[hostBinding.owner]}],
    rpc:async name=>{if(name==='company_host_binding') return hostBinding;throw Error('transport lost');},verifyEvidence:async()=>({})});
  const response=await route(request(hostRequest(hostCalls[0])));
  assert.equal(response.status,503);assert.equal((await response.json()).effectOutcome,'unknown');
});
test('host digest is not bearer and browser/controller authority is refused',async()=>{
  for(const headers of [{authorization:`Bearer ${createHash('sha256').update('host-secret').digest('hex')}`},
    {origin:'https://shell.invalid'},{cookie:'session=bad'},{'x-atum-controller':otherId},{'x-atum-principal':otherId},
    {'x-atum-computer':otherId},{'x-atum-incarnation':otherId}]) {
    const b=boundary();assert.equal((await b.route(request(hostRequest(hostCalls[0]),headers))).status,403);assert.equal(b.calls(),0);
  }
});
test('unavailable authority remains 503 and contract mismatch never calls SQL',async()=>{
  const route=companyHostRoute({enrollments:async()=>{throw Error('offline');},rpc:async()=>null,verifyEvidence:async()=>({})});
  assert.equal((await route(request(hostRequest(hostCalls[0])))).status,503);
  const b=boundary();assert.equal((await b.route(request(hostRequest(hostCalls[0]),{'x-atum-company-host':'0'}))).status,409);
  assert.equal(b.calls(),0);
});
test('company fence binding read needs no invented operation and cannot dispatch',async()=>{
  const rpc=async(name:string)=>{assert.equal(name,'company_host_binding');return hostBinding;};
  const route=companyHostRoute({enrollments:async()=>[{computer:hostBinding.computer,incarnation:hostBinding.incarnation,
    digest:createHash('sha256').update('host-secret').digest('hex'),owners:[hostBinding.owner]}],rpc,verifyEvidence:async()=>({})},'binding');
  const response=await route(request({}));
  assert.equal(response.status,200);assert.deepEqual((await response.json()).binding,hostBinding);
  assert.equal((await route(request({owner:otherId}))).status,400);
});

test('company authority seam exists and fails closed without enrollment', async () => {
  const route = companyHostRoute({ rpc: async () => { throw Error('must not call'); },
    enrollments: async () => [], verifyEvidence: async () => { throw Error('must not call'); } });
  const result = await route(new Request('https://shell.invalid/api/matrix/v1/cloud/host/company', {
    method: 'POST', headers: { 'X-Atum-Host-Bridge-Contract': 'atum.s2.host-bridge/1.0.0',
      'X-Atum-Company-Host': '1', 'Content-Type': 'application/json' }, body: '{}' }));
  assert.equal(result.status, 401);
});

test('conversational evidence must use the admitted Matrix event', async () => {
  const b = boundary();
  const call = hostCalls.find(call => call.operation === 'board.evidence');
  assert.ok(call);
  const input = { ...hostRequest(call),
    source: { kind: 'owner_turn', room: '!channel:test', event: '$another-message' } };
  const response = await b.route(request(input, {'x-atum-company-task-source':'{}'}));
  assert.equal(response.status, 403);
  assert.equal(b.calls(), 0);
});

const taskEvent = '$member-task:test';
const taskMember = 'A'.repeat(43);
const taskRoom = '!company:test';
const cardId = '77000000-0000-4000-8000-000000000013';
function taskRequest(proposal: Record<string, unknown> = { title: 'Send the launch notes' }) {
  const call = { operation: 'board.evidence', payload: {
    schemaVersion: 1, operation: 'propose', requestId: otherId, actionDigest: 'a'.repeat(64),
    companyId: hostBinding.companyId, channelId: cardId, eventId: taskEvent,
    cardId: null, expectedCardRevision: null, proposal,
  } };
  return { ...hostRequest(call), source: { kind: 'owner_turn', room: taskRoom, event: taskEvent } };
}

function taskBoundary() {
  let sourceCurrent = true;
  let lostAcknowledgement = false;
  let revokeOnCommit = false;
  let admittedInput: unknown;
  let writes = 0;
  const route = companyHostRoute({
    enrollments: async () => [{ computer: hostBinding.computer, incarnation: hostBinding.incarnation,
      digest: createHash('sha256').update('host-secret').digest('hex'), owners: [hostBinding.owner] }],
    async verifyEvidence() {
      if (!sourceCurrent) throw new MatrixAuthorityError(403);
      return { channelId: cardId, channelGeneration: 1, memberPrincipal: cardId, memberRef: taskMember, admissionGeneration: 42,
        acceptanceKind: 'explicit_self', threadRootEventId: '$original-thread:test' };
    },
    async rpc(name, args) {
      if (name === 'company_host_binding') return hostBinding;
      assert.equal(name, 'company_host_execute');
      const input = (args.p_request as { call: { payload: unknown } }).call.payload;
      const duplicate = admittedInput !== undefined;
      if (duplicate && JSON.stringify(admittedInput) !== JSON.stringify(input))
        throw new MatrixAuthorityError(409);
      if (!duplicate) {
        admittedInput = input;
        writes++;
      }
      if (revokeOnCommit) sourceCurrent = false;
      if (lostAcknowledgement) {
        lostAcknowledgement = false;
        throw new Error('post-commit response lost');
      }
      return { state: duplicate ? 'duplicate' : 'applied',
        card: { boardId: otherId, cardId, status: 'to_do', primaryOwner: taskMember, privateField: 'masked' } };
    },
  });
  return { route, input: () => admittedInput, writes: () => writes,
    revoke: () => { sourceCurrent = false; },
    loseAck: () => { lostAcknowledgement = true; },
    revokeDuringCommit: () => { revokeOnCommit = true; } };
}

test('conversational evidence derives a self-assigned To Do and masks the result', async () => {
  const b = taskBoundary();
  const first = await b.route(request(taskRequest()));
  assert.equal(first.status, 200);
  assert.deepEqual((await first.json()).result,
    { state: 'applied', cardId, cardUrl: `https://atumplatform.com/#atum-board/${hostBinding.companyId}/${otherId}/card/${cardId}`,
      threadRootEventId: '$original-thread:test' });
  assert.deepEqual((b.input() as { proposal: unknown }).proposal,
    { title: 'Send the launch notes', status: 'to_do', owners: [taskMember], primaryOwner: taskMember });
  assert.equal(b.writes(), 1);
});

test('conversational evidence reuses source identity after a lost acknowledgement', async () => {
  const b = taskBoundary();
  b.loseAck();
  const first = await b.route(request(taskRequest()));
  assert.equal((await first.json()).effectOutcome, 'unknown');
  const retry = taskRequest();
  const call = retry.call as { payload: Record<string, unknown> };
  call.payload.requestId = cardId;
  call.payload.actionDigest = 'f'.repeat(64);
  const recovered = await b.route(request(retry));
  assert.equal(recovered.status, 200);
  assert.equal((await recovered.json()).result.state, 'duplicate');
  assert.equal(b.writes(), 1);
  const changed = await b.route(request(taskRequest({ title: 'Send a different task' })));
  assert.equal(changed.status, 409);
});

test('conversational evidence refuses a third-party assignee or revoked member', async () => {
  const b = taskBoundary();
  const forged = await b.route(request(taskRequest({ title: 'Ship it', owners: ['B'.repeat(43)] })));
  assert.equal(forged.status, 403);
  b.revoke();
  assert.equal((await b.route(request(taskRequest()))).status, 403);
  assert.equal(b.writes(), 0);
});

test('revocation after commit preserves the card but masks its reply payload', async () => {
  const b = taskBoundary();
  b.revokeDuringCommit();
  const response = await b.route(request(taskRequest()));
  assert.equal(response.status, 403);
  const denied = await response.json();
  assert.equal(denied.effectOutcome, 'completed');
  assert.equal(denied.result, undefined);
  assert.equal(b.writes(), 1);
});

test('the admitted member epoch must still match when Shell verifies the effect', async () => {
  const b = taskBoundary();
  const response = await b.route(request(taskRequest(), { 'x-atum-company-task-source': JSON.stringify({
    channelId: cardId, memberPrincipal: cardId, admissionGeneration: 41, channelGeneration: 2,
    threadRootEventId: '$original-thread:test',
  }) }));
  assert.equal(response.status, 403);
  assert.equal(b.writes(), 0);
});

test('the source endpoint verifies exact input and never dispatches a write', async () => {
  const route = companyHostRoute({
    ...dynamicOnly,
    rpc: async name => { assert.equal(name, 'company_host_binding'); return hostBinding; },
    verifyEvidence: async () => { throw Error('unexpected board write'); },
    verifySource: async source => ({ ...source, memberPrincipal: cardId, admissionGeneration: 42 }),
  }, 'source');
  const source = { room: taskRoom, event: taskEvent };
  const admitted = await route(request(source));
  assert.equal(admitted.status, 200);
  assert.deepEqual((await admitted.json()).source, { ...source, memberPrincipal: cardId, admissionGeneration: 42 });
  assert.equal((await route(request({ ...source, memberPrincipal: otherId }))).status, 400);
});

test('native company billing uses fresh source facts and never accepts a payer or price', async () => {
  const source = { room: taskRoom, event: taskEvent };
  const proof = { channelId: otherId, memberPrincipal: taskMember, admissionGeneration: 42,
    channelGeneration: 2, threadRootEventId: '$original-thread:test' };
  const billing: unknown[] = [];
  let originServerTs = Date.now();
  const route = companyHostRoute({
    enrollments: async () => [{ computer: hostBinding.computer, incarnation: hostBinding.incarnation,
      digest: createHash('sha256').update('host-secret').digest('hex'), owners: [hostBinding.owner] }],
    rpc: async (name, input) => {
      if (name === 'company_host_binding') return hostBinding;
      assert.equal(name, 's2_company_turn');
      billing.push(input);
      return input.p_phase === 'reserve' ? { state: 'reserved' } : { state: 'settled', operation: cardId };
    },
    verifyEvidence: async () => { throw Error('unexpected board write'); },
    verifySource: async input => ({ ...input, ...proof, originServerTs }),
  }, 'source');
  assert.equal((await route(request({ ...source, phase: 'reserve', payer: otherId }))).status, 400);
  assert.equal((await route(request({ ...source, phase: 'reserve', price: 1 }))).status, 400);
  const admitted = await route(request({ ...source, phase: 'reserve' }));
  assert.equal(admitted.status, 200);
  assert.equal((await admitted.json()).receipt.state, 'reserved');
  originServerTs -= 180_001;
  assert.equal((await route(request({ ...source, phase: 'reserve' }))).status, 403);
  assert.equal((await route(request({ ...source, phase: 'settle' }))).status, 200);
  assert.deepEqual(billing, ['reserve', 'settle'].map(phase => ({
    p_credential: 'runtime-secret', p_room: taskRoom, p_event: taskEvent, p_phase: phase, p_source: proof,
  })));
});

for (const proposal of [{status:'done'}, {owners:[taskMember],primaryOwner:taskMember}, {due:null}, {title:'Updated card'}]) {
 test('legacy owner_turn evidence keeps its existing operation '+JSON.stringify(proposal), async()=>{
  const b=boundary(); const input=taskRequest(proposal);
  input.source.event='$legacy'; input.source.room='!legacy:test';
  const response=await b.route(request(input));
  assert.equal(response.status,200); assert.equal(b.calls(),1);
 });
}

test('specialist binding has no member identity and every governance call is denied before RPC', async()=>{
 const {memberPrincipal,membershipIncarnation,membershipEpoch,...base}=hostBinding;
 const specialist={...base,audience:{kind:'company_agent',id:base.agent},companyRole:'company-agent',
 hireId:otherId,offerId:'researcher',offerVersion:'1',definitionRevision:'pinned',channelId:otherId,admissionRevision:1};
 let dispatches=0;
 const route=companyHostRoute({enrollments:async()=>[{computer:base.computer,incarnation:base.incarnation,
 digest:createHash('sha256').update('host-secret').digest('hex'),owners:[base.owner]}],
 rpc:async(name)=>{if(name==='company_host_binding')return specialist;dispatches++;throw Error('must not dispatch');},
 verifyEvidence:async()=>{throw Error('must not read evidence');}});
 for(const call of hostCalls){
  const response=await route(request({...hostRequest(call),binding:specialist}));
  assert.equal(response.status,403);
 }
 assert.equal(dispatches,0);
});

for (const { name, enabled, body, status } of [
  { name: 'disabled flag', enabled: false, body: { operation: 'capability' }, status: 503 },
  { name: 'audience mismatch', enabled: true, body: { operation: 'poll' }, status: 403 },
  { name: 'invalid input', enabled: true, body: { operation: 'check', dispatchId: 'invalid' }, status: 400 },
]) {
  test(`board execution rejects ${name} before the execution RPC`, async () => {
    const route = companyHostRoute({
      enrollments: async () => [{
        computer: hostBinding.computer, incarnation: hostBinding.incarnation, owners: [hostBinding.owner],
        digest: createHash('sha256').update('host-secret').digest('hex'),
      }],
      boardExecutionEnabled: () => enabled,
      rpc: async name => {
        assert.equal(name, 'company_host_binding');
        return hostBinding;
      },
      verifyEvidence: async () => { throw Error('unexpected evidence request'); },
    }, 'board-execution');
    assert.equal((await route(request(body))).status, status);
  });
}

test('Wave A mount uses the attested fleet binding and forwards only the requested channel', async () => {
  const digest = createHash('sha256').update('host-secret').digest('hex');
  const rpcCalls: string[] = [];
  const binding = { ...hostBinding, audience: { kind: 'company_bot', id: otherId } };
  const mount = { token: 'atd2_fixture', path: '/dav/spaces/company/Shared/', readOnly: true };
  const route = companyHostRoute({
    ...dynamicOnly,
    boardExecutionEnabled: () => true,
    boardWaveAEnabled: () => true,
    rpc: async (name, args) => {
      rpcCalls.push(name);
      if (name === 'company_board_wave_a_host_binding') {
        assert.deepEqual(args, { p_credential: 'runtime-secret', p_host_digest: digest });
        return binding;
      }
      assert.equal(name, 'company_board_wave_a_mount');
      assert.deepEqual(args, { p_credential: 'runtime-secret', p_input: { hostDigest: digest, channelId: otherId } });
      return mount;
    },
    verifyEvidence: async () => { throw new Error('unexpected evidence request'); },
  }, 'board-execution');
  const response = await route(request({ operation: 'mount', channelId: otherId }));
  assert.equal(response.status, 200);
  assert.deepEqual((await response.json()).result, mount);
  assert.deepEqual(rpcCalls, ['company_board_wave_a_host_binding', 'company_board_wave_a_mount', 'company_board_wave_a_host_binding']);
});

test('Read D people mode verifies company audience, intersects joined Synapse members, and clears reportsTo for non-joined managers', async () => {
  const digest = createHash('sha256').update('host-secret').digest('hex');
  const channelId = '77000000-0000-4000-8000-000000000091';
  const memberId = '77000000-0000-4000-8000-000000000092';
  const room = '!red-channel:test';
  const event = '$red-event-1';
  const fullRoster = {
    schemaVersion: 2 as const,
    companyId: hostBinding.companyId,
    channelId,
    members: [
      {
        userId: '@alice:test',
        handle: 'alice',
        kind: 'human' as const,
        role: 'member' as const,
        channelLead: false,
        title: 'Engineer',
        reportsTo: '@bob:test',
      },
      {
        userId: '@bob:test',
        handle: 'bob',
        kind: 'human' as const,
        role: 'admin' as const,
        channelLead: true,
        title: 'SENTINEL-RED-MANAGER',
        reportsTo: null,
      },
      {
        userId: '@cos:test',
        handle: null,
        kind: 'assistant' as const,
        role: 'company_cos',
      },
    ],
  };

  let joinedSet = new Set(['@alice:test', '@bob:test', '@cos:test']);
  let currentBinding = structuredClone(hostBinding);
  let revokeDuringJoin = false;
  let senderUserId: unknown = '@alice:test';
  let rosterProvider: () => unknown = () => fullRoster;
  let peopleSqlCalls = 0;
  let callOrder: string[] = [];
  const route = companyHostRoute({
    ...dynamicOnly,
    rpc: async (name, args) => {
      if (name === 'company_host_binding') return currentBinding;
      assert.equal(name, 's2_company_channel_people');
      peopleSqlCalls += 1;
      callOrder.push('sql:s2_company_channel_people');
      assert.equal(args.p_room, room);
      assert.equal(args.p_event, event);
      return rosterProvider();
    },
    verifyEvidence: async () => { throw new Error('unexpected verifyEvidence'); },
    verifySource: async (src) => {
      callOrder.push('verifySource');
      assert.deepEqual(src, { room, event });
      return {
        room,
        event,
        channelId,
        memberPrincipal: memberId,
        admissionGeneration: 2,
        channelGeneration: 3,
        threadRootEventId: '$root-1',
        originServerTs: Date.now(),
        senderUserId,
      };
    },
    joinedMembers: async (r) => {
      callOrder.push('joinedMembers');
      assert.equal(r, room);
      if (revokeDuringJoin) currentBinding = { ...currentBinding, generation: 99 };
      return joinedSet;
    },
  }, 'people');

  // Both report (@alice) and manager (@bob) are joined -> reportsTo preserved, and SQL runs AFTER Synapse joinedMembers.
  const fullRes = await route(request({ room, event }));
  assert.equal(fullRes.status, 200);
  const fullBody = await fullRes.json();
  assert.deepEqual(fullBody.people, fullRoster);
  assert.deepEqual(callOrder, ['verifySource', 'joinedMembers', 'sql:s2_company_channel_people']);

  // Verified event sender absent from final Synapse joinedMembers -> 403 with zero SQL calls and zero roster.
  peopleSqlCalls = 0;
  callOrder = [];
  joinedSet = new Set(['@bob:test', '@cos:test']);
  const senderLeftRes = await route(request({ room, event }));
  assert.equal(senderLeftRes.status, 403);
  assert.deepEqual(await senderLeftRes.json(), { state: 'refused' });
  assert.equal(peopleSqlCalls, 0);
  assert.deepEqual(callOrder, ['verifySource', 'joinedMembers']);

  // Missing or malformed senderUserId from verifySource -> 403 before joinedMembers and SQL.
  senderUserId = undefined;
  callOrder = [];
  assert.equal((await route(request({ room, event }))).status, 403);
  assert.equal(peopleSqlCalls, 0);
  assert.deepEqual(callOrder, ['verifySource']);
  senderUserId = '@alice:test';
  joinedSet = new Set(['@alice:test', '@bob:test', '@cos:test']);

  // Requester loses SQL channel admission during Synapse I/O -> post-Synapse SQL refuses 403.
  rosterProvider = () => { throw new MatrixAuthorityError(403); };
  const revokedRequesterRes = await route(request({ room, event }));
  assert.equal(revokedRequesterRes.status, 403);
  assert.deepEqual(await revokedRequesterRes.json(), { state: 'refused' });

  // Member title/membership changes during Synapse I/O -> Read D reflects post-Synapse SQL state.
  let currentSqlRoster: typeof fullRoster = fullRoster;
  rosterProvider = () => currentSqlRoster;
  const routeMutating = companyHostRoute({
    enrollments: async () => [{
      computer: hostBinding.computer, incarnation: hostBinding.incarnation, owners: [hostBinding.owner], digest,
    }],
    rpc: async (name) => {
      if (name === 'company_host_binding') return currentBinding;
      assert.equal(name, 's2_company_channel_people');
      return currentSqlRoster;
    },
    verifyEvidence: async () => { throw new Error('unexpected verifyEvidence'); },
    verifySource: async () => ({
      room,
      event,
      channelId,
      memberPrincipal: memberId,
      admissionGeneration: 2,
      channelGeneration: 3,
      threadRootEventId: '$root-1',
      originServerTs: Date.now(),
      senderUserId: '@alice:test',
    }),
    joinedMembers: async () => {
      // Simulate SQL mutation occurring while Synapse I/O is in flight:
      // @bob is revoked in SQL and @alice's title is updated to Staff Engineer.
      currentSqlRoster = {
        schemaVersion: 2 as const,
        companyId: hostBinding.companyId,
        channelId,
        members: [
          {
            userId: '@alice:test',
            handle: 'alice',
            kind: 'human' as const,
            role: 'member' as const,
            channelLead: true,
            title: 'Staff Engineer',
            reportsTo: '@bob:test',
          },
          {
            userId: '@cos:test',
            handle: null,
            kind: 'assistant' as const,
            role: 'company_cos',
          },
        ],
      };
      return new Set(['@alice:test', '@bob:test', '@cos:test']);
    },
  }, 'people');
  const postSynapseRes = await routeMutating(request({ room, event }));
  assert.equal(postSynapseRes.status, 200);
  const postSynapseBody = await postSynapseRes.json();
  assert.deepEqual(postSynapseBody.people.members, [
    {
      userId: '@alice:test',
      handle: 'alice',
      kind: 'human',
      role: 'member',
      channelLead: true,
      title: 'Staff Engineer',
      reportsTo: null,
    },
    {
      userId: '@cos:test',
      handle: null,
      kind: 'assistant',
      role: 'company_cos',
    },
  ]);
  rosterProvider = () => fullRoster;

  // Manager @bob leaves the Matrix room while @alice stays -> @bob dropped and @alice.reportsTo cleared, @alice.title preserved!
  joinedSet = new Set(['@alice:test', '@cos:test']);
  const afterLeaveRes = await route(request({ room, event }));
  assert.equal(afterLeaveRes.status, 200);
  const afterLeave = await afterLeaveRes.json();
  assert.deepEqual(afterLeave.people.members, [
    {
      userId: '@alice:test',
      handle: 'alice',
      kind: 'human',
      role: 'member',
      channelLead: false,
      title: 'Engineer',
      reportsTo: null,
    },
    {
      userId: '@cos:test',
      handle: null,
      kind: 'assistant',
      role: 'company_cos',
    },
  ]);

  // Revocation during Synapse joinedMembers I/O discards result (403).
  revokeDuringJoin = true;
  const revokedRes = await route(request({ room, event }));
  assert.equal(revokedRes.status, 403);
  revokeDuringJoin = false;
  currentBinding = structuredClone(hostBinding);

  // Non-company audiences (member / company_agent) are refused 403 before verifySource/SQL.
  const memberBinding = {
    ...structuredClone(hostBinding),
    audience: { kind: 'member', id: otherId },
    memberPrincipal: otherId,
    membershipIncarnation: otherId,
    budgetScope: otherId,
  } as never;
  const { memberPrincipal: _mp, membershipIncarnation: _mi, membershipEpoch: _me, ...baseBinding } = hostBinding;
  const specialistBinding = {
    ...baseBinding,
    audience: { kind: 'company_agent', id: baseBinding.agent },
    companyRole: 'company-agent',
    hireId: otherId,
    offerId: 'researcher',
    offerVersion: '1',
    definitionRevision: 'pinned',
    channelId: otherId,
    admissionRevision: 1,
  } as never;
  for (const [label, alt] of [['member', memberBinding], ['company_agent', specialistBinding]] as const) {
    currentBinding = alt;
    assert.equal((await route(request({ room, event }))).status, 403, label);
  }
  currentBinding = structuredClone(hostBinding);

  // Malformed body (extra keys / missing event) -> 400.
  assert.equal((await route(request({ room, event, extra: 1 }))).status, 400);
  assert.equal((await route(request({ room }))).status, 400);
});

test('a cut-over host names its turn digest and Shell forwards it with the member (0655 §3.7)', async () => {
  const digest = 'c'.repeat(64);
  const seen: Array<Record<string, unknown>> = [];
  const make = (s2: boolean) => companyHostRoute({
    companyS2RuntimeEnabled: () => s2,
    enrollments: async runtime => runtime === s2 ? [enrolledHost] : [],
    async verifyEvidence() {
      return { channelId: cardId, channelGeneration: 1, memberPrincipal: cardId, memberRef: taskMember, admissionGeneration: 42,
        acceptanceKind: 'explicit_self', threadRootEventId: '$original-thread:test' };
    },
    async rpc(name, args) {
      if (name === 'company_host_binding') return hostBinding;
      assert.equal(name, 'company_host_execute');
      seen.push(args.p_verified as Record<string, unknown>);
      return { state: 'applied', card: { boardId: otherId, cardId, status: 'to_do', primaryOwner: taskMember } };
    },
  });
  const source = (extra: Record<string, unknown> = {}) => ({ 'x-atum-company-task-source': JSON.stringify({
    channelId: cardId, memberPrincipal: cardId, admissionGeneration: 42, channelGeneration: 1,
    threadRootEventId: '$original-thread:test', ...extra }) });

  const forwarded = await make(true)(request(taskRequest(), source({ capabilityDigest: digest })));
  assert.equal(forwarded.status, 200);
  assert.equal(seen.at(-1)?.capabilityDigest, digest);
  assert.equal(seen.at(-1)?.memberPrincipal, cardId);
  assert.equal(seen.at(-1)?.nativeCompanyTask, true);

  // Without a digest the verified proof keeps its predecessor shape exactly.
  assert.equal((await make(true)(request(taskRequest(), source()))).status, 200);
  assert.equal(Object.hasOwn(seen.at(-1)!, 'capabilityDigest'), false);

  const calls = seen.length;
  assert.equal((await make(false)(request(taskRequest(), source({ capabilityDigest: digest })))).status, 403);
  assert.equal((await make(true)(request(taskRequest(), source({ capabilityDigest: 'C'.repeat(64) })))).status, 400);
  assert.equal(seen.length, calls);
});
