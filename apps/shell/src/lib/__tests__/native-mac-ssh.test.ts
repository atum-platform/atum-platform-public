// @vitest-environment node
import { readFileSync } from 'node:fs';
import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest';
import { devicesOperationInput, devicesOperationResult, sshPublicKey } from '../agent-home-authority.ts';
import { deviceSshOperationInput, deviceSshOperationResult, matrixDeviceServices } from '../device-services.ts';
import { matrixCloudController } from '../matrix-cloud-controller.ts';
import { domainRpcError } from '../domain-rpc-error.ts';
import type { DomainIdentity, MasAuthority } from '../matrix-authority.ts';
// Exercise frozen 1.3 with its legacy server configuration.
beforeEach(()=>{vi.stubEnv('ATUM_MAC_HOST_PREFIX','');vi.stubEnv('ATUM_MAC_HOST_SUFFIX','.mac.atumplatform.com');});
afterEach(()=>vi.unstubAllEnvs());
const root = new URL('../../../../../spec/device-service/v1.3/', import.meta.url);
const read = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/native-${name}.json`,root),'utf8'));
// Frozen packs stay immutable; extend the legacy request fixture with the A4 target.
const sshInput = (name: string) => name === 'authorized-request'
  ? {...read(name), deviceServiceId:read('enroll-request').deviceServiceId, enrollmentEpoch:read('enroll-request').enrollmentEpoch}
  : read(name);
const owner: DomainIdentity = { principal:'18000000-0000-4000-8000-000000000001',issuer:'https://auth.test/',subject:'OWNER' };
const controller = '18000000-0000-4000-8000-0000000000c1';
const executor = '18000000-0000-4000-8000-0000000000e1';
const agent = '18000000-0000-4000-8000-0000000000a1';
const mas = { userStatus: vi.fn(async()=> 'active'), introspect:vi.fn(async()=>null) } as unknown as MasAuthority;
const post = (body:unknown) => new Request('https://api.test/api/matrix/v1/device-services',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(body)});
describe('native SSH frozen fixtures and strict edge validators',()=> {
  it('carries every base fixture byte for byte',()=> {
    const baseRoot = new URL('../../../../../spec/device-service/v1.2/',import.meta.url);
    const base = JSON.parse(readFileSync(new URL('contract.json',baseRoot),'utf8'));
    for(const file of base.pack_files.filter((f:string)=>f.startsWith('fixtures/')))
      expect(readFileSync(new URL(file,root)).equals(readFileSync(new URL(file,baseRoot)))).toBe(true);
  });
  it('new pack rejection fixtures reach the real validators',()=> {
    for(const name of ['publish-private-refused','publish-wrong-type-refused']) expect(()=>devicesOperationInput(read(name))).toThrow();
    for (const name of ['enroll-host-invalid','enroll-host-internal']) expect(()=>deviceSshOperationInput(read(name))).toThrow();
  });
  it('feeds the same actual OpenSSH bytes to SQL and TypeScript',()=> {
    const sql = readFileSync(new URL('../../../../../supabase/tests/fixtures/0512_native_mac_ssh.seed.sql',import.meta.url),'utf8');
    expect(sql).toContain(`'${read('publish-request').publicKey}'`);
  });
  for (const name of ['list-request','publish-request']) it(name,()=> expect(devicesOperationInput(read(name))).toEqual(read(name)));
  for (const name of ['list-positive','list-absent','list-epoch-stale','list-ssh-revoked','list-revoked-device'])
    it(name,()=>expect(devicesOperationResult(read(name),'list_native')).toEqual(read(name)));
  for (const [name,operation] of [['enroll','ssh_enroll'],['revoke','ssh_revoke'],['authorized','ssh_authorized_keys']]) {
    it(`${name} input`,()=>expect(deviceSshOperationInput(sshInput(`${name}-request`))).toEqual(sshInput(`${name}-request`)));
    const result = name==='authorized'?'authorized-positive':`${name}-response`;
    it(`${name} output`,()=>expect(deviceSshOperationResult(operation!,read(result))).toEqual(read(result)));
  }
  it('publication output',()=>expect(devicesOperationResult(read('publish-positive'),'ssh_publish_key')).toEqual(read('publish-positive')));
  it('retired authorized list',()=>expect(deviceSshOperationResult('ssh_authorized_keys',read('authorized-retired-dropped'))).toEqual([]));
  it('rejects extra authority and private material',()=> {
    for(const name of ['list-request','publish-request']) expect(()=>devicesOperationInput({...read(name),owner:owner.principal})).toThrow();
    for(const name of ['enroll','revoke','authorized']) expect(()=>deviceSshOperationInput({...sshInput(`${name}-request`),state:'active'})).toThrow();
    expect(()=>devicesOperationInput({...read('publish-request'),publicKey:'-----BEGIN OPENSSH PRIVATE KEY-----'})).toThrow();
    for(const host of ['mac.example.com\n','MAC.example.com','localhost','a..com','-bad.example.com','a.example.com.','a;id.example.com','a'.repeat(64)+'.com'])
      expect(()=>deviceSshOperationInput({...read('enroll-request'),host})).toThrow();
    for(const user of ['owner\n','owner;id','-owner','a'.repeat(33)]) expect(()=>deviceSshOperationInput({...read('enroll-request'),user})).toThrow();
    const wrong = 'ssh-ed25519 '+Buffer.alloc(51).toString('base64');
    expect(sshPublicKey(wrong)).toBe(false);
    expect(sshPublicKey(read('publish-request').publicKey+'\n')).toBe(false);
    expect(sshPublicKey(read('publish-request').publicKey)).toBe(true);
  });
  it('preserves NM through enrollment, response and native list validators',()=> {
    for (const user of ['NM','Nm_01-test','A','_A','N'.repeat(32)]) {
      const input={...read('enroll-request'),user};
      expect(deviceSshOperationInput(input)).toEqual(input);
      const response=read('enroll-response'); response.nativeSsh.user=user;
      expect(deviceSshOperationResult('ssh_enroll',response)).toEqual(response);
      const list=read('list-positive'); list.deviceServices[0].nativeSsh.user=user;
      expect(devicesOperationResult(list,'list_native')).toEqual(list);
    }
    for (const user of ['', '1NM','-NM','NM ', ' NM','NM\n','NM\r','NM\tX','NM\0','NM;id','NM@host','NM/foo','N.M','NÉ','ＮＭ','N'.repeat(33),null,42]) {
      expect(()=>deviceSshOperationInput({...read('enroll-request'),user})).toThrow();
      const response=read('enroll-response'); response.nativeSsh.user=user;
      expect(()=>deviceSshOperationResult('ssh_enroll',response)).toThrow();
      const list=read('list-positive'); list.deviceServices[0].nativeSsh.user=user;
      expect(()=>devicesOperationResult(list,'list_native')).toThrow();
    }
  });
  it('old list stays strict and native epoch/state must be current',()=> {
    expect(()=>devicesOperationResult(read('list-positive'))).toThrow();
    const row = read('list-positive').deviceServices[0];
    for(const patch of [{enrollmentEpoch:row.enrollmentEpoch+1},{state:'revoked'},{nativeSsh:null},{scopes:['files']}])
      expect(()=>devicesOperationResult({deviceServices:[{...row,...patch}]},'list_native')).toThrow();
  });
});
describe('existing owner route state matrix',()=> {
  it('dispatches all three operations with authenticated owner',async()=> {
    for(const [name,operation,result] of [['enroll','ssh_enroll','enroll-response'],['revoke','ssh_revoke','revoke-response'],['authorized','ssh_authorized_keys','authorized-positive']]) {
      const rpc=vi.fn(async()=>read(result!));
      const handle=matrixDeviceServices(rpc,{open:()=>true,mas:()=>mas});
      const response=await handle(owner,post(sshInput(`${name}-request`)),'device-services');
      expect(response.status).toBe(200);
      expect(rpc).toHaveBeenCalledWith(`device_${operation}`,{p_owner:owner.principal,p_input:sshInput(`${name}-request`)});
      expect(await response.json()).toEqual(read(result!));
    }
  });
  it('passes NM unchanged with the authenticated owner binding',async()=> {
    const input={...read('enroll-request'),user:'NM'};
    const result=read('enroll-response'); result.nativeSsh.user='NM';
    const rpc=vi.fn(async()=>result);
    const handle=matrixDeviceServices(rpc,{open:()=>true,mas:()=>mas});
    const response=await handle(owner,post(input),'device-services');
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(result);
    expect(rpc).toHaveBeenCalledWith('device_ssh_enroll',{p_owner:owner.principal,p_input:input});
  });
  const { deviceServiceId, enrollmentEpoch } = read('enroll-request');
  const legacyKeysRequest = { operation: 'ssh_authorized_keys' };
  const desktopKeysRequest = { ...legacyKeysRequest, deviceServiceId, enrollmentEpoch };
  const probeKeysRequest = { ...legacyKeysRequest, deviceServiceId: '00000000-0000-0000-0000-000000000000', enrollmentEpoch: 1 };
  const keyReadArgs = (input: unknown) => ['device_ssh_authorized_keys', { p_owner: owner.principal, p_input: input }];
  const invalidKeysShape = (name: string) => domainRpcError(name, { code: 'P0001', message: 'matrix_invalid', details: 'invalid' });
  it('passes the desktop 0.20.57 request to the scoped registry', async () => {
    const keys = read('authorized-positive');
    const rpc = vi.fn(async () => keys);
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    const response = await handle(owner, post(desktopKeysRequest), 'device-services');
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(keys);
    expect(rpc).toHaveBeenCalledExactlyOnceWith('device_ssh_authorized_keys', {
      p_owner: owner.principal, p_input: desktopKeysRequest,
    });
  });
  it.each([
    ['scoped', desktopKeysRequest, desktopKeysRequest],
    ['bare', legacyKeysRequest, probeKeysRequest],
  ])('serves the pre-A4 owner keys for a %s request after the scoped shape is refused', async (_label, input, firstRead) => {
    const keys = read('authorized-positive');
    const rpc = vi.fn()
      .mockRejectedValueOnce(invalidKeysShape('device_ssh_authorized_keys'))
      .mockResolvedValueOnce(keys);
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    const response = await handle(owner, post(input), 'device-services');
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(keys);
    expect(rpc.mock.calls).toEqual([keyReadArgs(firstRead), keyReadArgs(legacyKeysRequest)]);
  });
  it('preserves the explicit legacy purposes opt-in on fallback', async () => {
    const keys = [{ ...read('authorized-positive')[0], purpose: 'relay' }];
    const rpc = vi.fn()
      .mockRejectedValueOnce(invalidKeysShape('device_ssh_authorized_keys'))
      .mockResolvedValueOnce(keys);
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    const input = { ...desktopKeysRequest, purposes: true };
    const response = await handle(owner, post(input), 'device-services');
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(keys);
    expect(rpc.mock.calls).toEqual([keyReadArgs(input), keyReadArgs({ ...legacyKeysRequest, purposes: true })]);
  });
  it('rejects a bare request after A4 even if the same handler just served legacy keys', async () => {
    const rpc = vi.fn()
      .mockRejectedValueOnce(invalidKeysShape('device_ssh_authorized_keys'))
      .mockResolvedValueOnce(read('authorized-positive'))
      .mockRejectedValueOnce(domainRpcError('device_ssh_authorized_keys', { code: 'P0001', message: 'matrix_denied' }));
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    expect((await handle(owner, post(legacyKeysRequest), 'device-services')).status).toBe(200);
    const response = await handle(owner, post(legacyKeysRequest), 'device-services');
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: 'matrix_400', details: { reason: 'invalid' } });
    expect(rpc.mock.calls).toEqual([keyReadArgs(probeKeysRequest), keyReadArgs(legacyKeysRequest), keyReadArgs(probeKeysRequest)]);
  });
  it('discards scoped probe data for a bare request on A4', async () => {
    const rpc = vi.fn(async () => read('authorized-positive'));
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    const response = await handle(owner, post(legacyKeysRequest), 'device-services');
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: 'matrix_400', details: { reason: 'invalid' } });
    expect(rpc.mock.calls).toEqual([keyReadArgs(probeKeysRequest)]);
  });
  it.each([
    [{ code: 'P0001', message: 'matrix_invalid' }, 400],
    [{ code: 'P0001', message: 'invalid' }, 400],
    [{ code: '57014', message: 'query canceled' }, 503],
  ])('does not read owner keys on an unrelated registry error %j', async (error, status) => {
    const rpc = vi.fn(async (name: string) => {
      throw domainRpcError(name, error);
    });
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    expect((await handle(owner, post(desktopKeysRequest), 'device-services')).status).toBe(status);
    expect(rpc.mock.calls).toEqual([keyReadArgs(desktopKeysRequest)]);
  });
  it.each([
    { ...legacyKeysRequest, deviceServiceId },
    { ...legacyKeysRequest, enrollmentEpoch },
    { ...legacyKeysRequest, owner: owner.principal },
    { ...desktopKeysRequest, enrollmentEpoch: String(enrollmentEpoch) },
  ])('rejects malformed key reads before querying the registry: %j', async input => {
    const rpc = vi.fn();
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    expect((await handle(owner, post(input), 'device-services')).status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
  });
  it('preserves a scoped registry denial without retrying the key read', async () => {
    const rpc = vi.fn(async () => {
      throw domainRpcError('device_ssh_authorized_keys', { code: 'P0001', message: 'matrix_denied' });
    });
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    expect((await handle(owner, post(desktopKeysRequest), 'device-services')).status).toBe(403);
    expect(rpc).toHaveBeenCalledTimes(1);
  });
  it.each([
    ['the legacy owner is denied', domainRpcError('device_ssh_authorized_keys', { code: 'P0001', message: 'matrix_denied' }), 403],
    ['0563 lands between calls', invalidKeysShape('device_ssh_authorized_keys'), 400],
  ])('returns the registry refusal when %s', async (_label, error, status) => {
    const rpc = vi.fn()
      .mockRejectedValueOnce(invalidKeysShape('device_ssh_authorized_keys'))
      .mockRejectedValueOnce(error);
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    expect((await handle(owner, post(desktopKeysRequest), 'device-services')).status).toBe(status);
    expect(rpc.mock.calls).toEqual([keyReadArgs(desktopKeysRequest), keyReadArgs(legacyKeysRequest)]);
  });
  it('successful empty list, failure, partial result and refusal stay distinct',async()=> {
    for(const [value,status] of [[[],200],[null,503],[{},503],[[{agentId:agent}],503]]) {
      const handle=matrixDeviceServices(async()=>value,{open:()=>true,mas:()=>mas});
      expect((await handle(owner,post(sshInput('authorized-request')),'device-services')).status).toBe(status);
    }
    for(const error of [new Error('database unavailable'),domainRpcError('device_ssh_enroll',{code:'PT409',message:'matrix_conflict',details:'stale_enrollment'}),
      domainRpcError('device_ssh_enroll',{message:'matrix_denied',details:'revoked'}),
      domainRpcError('device_ssh_enroll',{message:'matrix_denied',details:'not_eligible'})]) {
      const handle=matrixDeviceServices(async()=>{throw error;},{open:()=>true,mas:()=>mas});
      const response=await handle(owner,post(read('enroll-request')),'device-services');
      expect(response.status).toBe(error instanceof Error && 'status' in error?error.status:503);
      expect(await response.json()).not.toEqual([]);
    }
  });
  it('invalid input and closed gate never query the registry',async()=> {
    const rpc=vi.fn();
    const handle=matrixDeviceServices(rpc,{open:()=>true,mas:()=>mas});
    expect((await handle(owner,post({...read('enroll-request'),owner:owner.principal}),'device-services')).status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
    expect((await matrixDeviceServices(rpc,{open:()=>false,mas:()=>mas})(owner,post(read('authorized-request')),'device-services')).status).toBe(503);
    expect(rpc).not.toHaveBeenCalled();
  });
});
describe('existing controller bearer and binding route',()=> {
  function setup(result:unknown,kind='cloud',failure=false) {
    const rpc=vi.fn(async(name:string)=> {
      if(name==='cloud_controller_mas_binding') return {kind,issuer:owner.issuer,ownerPrincipal:owner.principal,agentPrincipal:kind==='cloud'?agent:null,masUser:'AGENT',ownerMasUser:'OWNER'};
      if(failure) throw new Error('database failed');
      return result;
    });
    const handle=matrixCloudController({issuer:owner.issuer},mas,rpc,()=>true,()=>true);
    const call=(body:unknown,authorization='Bearer '+'c'.repeat(43))=>handle(new Request('https://api.test/api/matrix/v1/cloud/controller/devices',{
      method:'POST',headers:{authorization,'x-atum-controller':controller,'content-type':'application/json'},body:JSON.stringify(body)}),['devices']);
    return {rpc,call};
  }
  it('routes legacy list, native list and key publish to their own RPCs',async()=> {
    for(const [request,operation,result,name] of [['list-request','list_native','list-positive','cloud_controller_devices_list_native'],
      ['publish-request','ssh_publish_key','publish-positive','cloud_controller_ssh_publish_key'],['list-request','list','list-absent','cloud_controller_devices']]) {
      const f=setup(read(result!));
      expect((await f.call({...read(request!),operation})).status).toBe(200);
      expect(f.rpc.mock.calls.map(c=>c[0])).toEqual(['cloud_controller_mas_binding',name]);
    }
  });
  it('controller route permits shell and rejects relay publication',async()=> {
    expect((await setup(read('publish-positive')).call({...read('publish-request'),purpose:'shell'})).status).toBe(200);
    const f=setup(read('publish-positive'));
    expect((await f.call({...read('publish-request'),purpose:'relay'})).status).toBe(400);
    expect(f.rpc).not.toHaveBeenCalled();
  });
  it('refuses sibling publication before the registry RPC',async()=> {
    const f=setup(read('publish-positive'));
    const response=await f.call({...read('publish-request'),agentId:'18000000-0000-4000-8000-0000000000a2'});
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual(read('publish-sibling-refused'));
    expect(f.rpc).toHaveBeenCalledTimes(1);
  });
  it('returns duplicate-key conflict from SQL',async()=> {
    const rpc=vi.fn(async(name:string)=> {
      if(name==='cloud_controller_mas_binding') return {kind:'cloud',issuer:owner.issuer,ownerPrincipal:owner.principal,agentPrincipal:agent,masUser:'AGENT',ownerMasUser:'OWNER'};
      throw domainRpcError(name,{code:'PT409',message:'matrix_conflict',details:'key_conflict'});
    });
    const handle=matrixCloudController({issuer:owner.issuer},mas,rpc,()=>true,()=>true);
    const response=await handle(new Request('https://api.test/api/matrix/v1/cloud/controller/devices',{
      method:'POST',headers:{authorization:'Bearer '+'c'.repeat(43),'x-atum-controller':controller,'content-type':'application/json'},body:JSON.stringify(read('publish-request'))}),['devices']);
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual(read('publish-duplicate-refused'));
  });
  it('empty, malformed and failed reads preserve state',async()=> {
    for(const [result,status] of [[{deviceServices:[]},200],[null,503],[{},503]]) expect((await setup(result).call(read('list-request'))).status).toBe(status);
    expect((await setup(null,'cloud',true).call(read('list-request'))).status).toBe(503);
    const reader=setup({deviceServices:[]},'owner_reader');
    expect((await reader.call(read('list-request'))).status).toBe(403);
    expect(reader.rpc).toHaveBeenCalledTimes(1);
  });
  it('invalid credentials and fields fail before binding',async()=> {
    const f=setup({deviceServices:[]});
    expect((await f.call(read('list-request'),'wrong')).status).toBe(401);
    expect((await f.call({...read('list-request'),owner:owner.principal})).status).toBe(400);
    expect(f.rpc).not.toHaveBeenCalled();
  });
});

it('accepts purpose-separated publication and owner authorized rows',()=> {
  for(const purpose of ['shell','relay']) {
    const request={...read('publish-request'),purpose};
    if (purpose === 'shell') expect(devicesOperationInput(request)).toEqual(request);
    else expect(()=>devicesOperationInput(request)).toThrow();
    const rows=[{...read('publish-positive'),purpose}];
    expect(()=>deviceSshOperationResult('ssh_authorized_keys',rows)).toThrow();
    expect(deviceSshOperationResult('ssh_authorized_keys',rows,true)).toEqual(rows);
  }
  for(const purpose of [null,true,'other']) {
    expect(()=>devicesOperationInput({...read('publish-request'),purpose})).toThrow();
    expect(()=>deviceSshOperationResult('ssh_authorized_keys',[{...read('publish-positive'),purpose}])).toThrow();
  }
});

it('requires an explicit true purpose opt-in',()=> {
  const request={...sshInput('authorized-request'),purposes:true};
  expect(deviceSshOperationInput(request)).toEqual(request);
  for (const purposes of [false,null,'true']) expect(()=>deviceSshOperationInput({...request,purposes})).toThrow();
});

it('accepts the frozen bare shape for the registry capability check', () => {
  const request = read('authorized-request');
  expect(deviceSshOperationInput(request)).toEqual(request);
});

describe('ssh_heartbeat route and strict contract validation (REQ-MAC-CONNECTIVITY-RELIABILITY-01)', () => {
  const { deviceServiceId, enrollmentEpoch } = read('enroll-request');
  const validHeartbeat = (tunnelState: 'online' | 'sleeping' | 'offline' = 'online') => ({
    operation: 'ssh_heartbeat',
    deviceServiceId,
    enrollmentEpoch,
    tunnelState,
  });

  it.each(['online', 'sleeping', 'offline'] as const)('dispatches %s ssh_heartbeat to device_service_ssh_heartbeat', async (tunnelState) => {
    const input = validHeartbeat(tunnelState);
    const reply = { ok: true, recordedAt: 1791100800456 };
    const rpc = vi.fn(async () => reply);
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    const response = await handle(owner, post(input), 'device-services');
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(reply);
    expect(rpc).toHaveBeenCalledExactlyOnceWith('device_service_ssh_heartbeat', {
      p_owner: owner.principal,
      p_input: input,
    });
  });

  it.each([
    ['extra lastHeartbeatAt', { ...validHeartbeat(), lastHeartbeatAt: 1791100800456 }],
    ['extra recordedAt', { ...validHeartbeat(), recordedAt: 1791100800456 }],
    ['extra owner', { ...validHeartbeat(), owner: owner.principal }],
    ['unsupported tunnelState', { ...validHeartbeat(), tunnelState: 'degraded' }],
    ['zero epoch', { ...validHeartbeat(), enrollmentEpoch: 0 }],
    ['overflow epoch', { ...validHeartbeat(), enrollmentEpoch: 2147483648 }],
    ['string epoch', { ...validHeartbeat(), enrollmentEpoch: '1' }],
    ['missing tunnelState', { operation: 'ssh_heartbeat', deviceServiceId, enrollmentEpoch }],
    ['bad deviceServiceId', { ...validHeartbeat(), deviceServiceId: 'bad-id' }],
  ])('rejects invalid ssh_heartbeat (%s) before calling RPC', async (_label, badInput) => {
    const rpc = vi.fn();
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    const response = await handle(owner, post(badInput), 'device-services');
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: 'matrix_400', details: { reason: 'invalid' } });
    expect(rpc).not.toHaveBeenCalled();
  });

  it.each([
    ['revoked', domainRpcError('device_service_ssh_heartbeat', { code: 'P0001', message: 'matrix_denied', details: 'revoked' }), 403],
    ['stale_enrollment', domainRpcError('device_service_ssh_heartbeat', { code: 'P0001', message: 'matrix_denied', details: 'stale_enrollment' }), 403],
    ['not_eligible', domainRpcError('device_service_ssh_heartbeat', { code: 'P0001', message: 'matrix_denied', details: 'not_eligible' }), 403],
    ['bare matrix_denied', domainRpcError('device_service_ssh_heartbeat', { code: 'P0001', message: 'matrix_denied' }), 403],
  ])('maps SQL %s denial cleanly', async (_label, error, status) => {
    const rpc = vi.fn(async () => { throw error; });
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    const response = await handle(owner, post(validHeartbeat()), 'device-services');
    expect(response.status).toBe(status);
  });

  it.each([
    null,
    {},
    { ok: false, recordedAt: 1791100800456 },
    { ok: true, recordedAt: -1 },
    { ok: true, recordedAt: 1791100800456, extra: 1 },
  ])('returns 503 response_invalid on malformed ssh_heartbeat RPC reply %j', async (badReply) => {
    const rpc = vi.fn(async () => badReply);
    const handle = matrixDeviceServices(rpc, { open: () => true, mas: () => mas });
    const response = await handle(owner, post(validHeartbeat()), 'device-services');
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: 'matrix_503', details: { reason: 'response_invalid' } });
  });
});
