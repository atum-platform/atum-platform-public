// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
vi.mock('server-only',()=>({}));
import { nativeMacRuntime } from '../mac-cloudflare-runtime';
describe('native Mac runtime configuration',()=>{
 afterEach(()=>{vi.unstubAllEnvs();vi.unstubAllGlobals();});
 it('unconfigured teardown skips journal and Cloudflare',async()=>{
  vi.stubEnv('ATUM_MAC_CLOUDFLARE_API_TOKEN','');const rpc=vi.fn();
  await nativeMacRuntime(rpc).teardown('device');expect(rpc).not.toHaveBeenCalled();
 });
 for(const max of ['', 'invalid', '0', '-1', '1.5'])it(`invalid ceiling ${max} defaults to 150`,async()=>{
  vi.stubEnv('ATUM_MAC_CLOUDFLARE_API_TOKEN','fake');vi.stubEnv('ATUM_MAC_CLOUDFLARE_ACCOUNT_ID','a'.repeat(32));vi.stubEnv('ATUM_MAC_CLOUDFLARE_ZONE_ID','b'.repeat(32));
  vi.stubEnv('ATUM_MAC_ENV','test');vi.stubEnv('ATUM_MAC_ACCESS_READY','true');vi.stubEnv('ATUM_MAC_ROUTE_MAX',max);
  const rpc=vi.fn(async()=>({error:'mac_route_capacity'}));
  await expect(nativeMacRuntime(rpc).prepare('owner','device')).rejects.toMatchObject({reason:'mac_route_capacity'});
  expect(rpc).toHaveBeenCalledWith('mac_route_begin',expect.objectContaining({p_max:150,p_env:'test'}));
 });
});

it('disabled sweep skips SQL and provider access with missing configuration or environment',async()=>{
 for(const missing of ['ATUM_MAC_ENV','ATUM_MAC_CLOUDFLARE_API_TOKEN']) {
  vi.stubEnv('ATUM_MAC_ENV','test');vi.stubEnv('ATUM_MAC_CLOUDFLARE_API_TOKEN','fake');
  vi.stubEnv('ATUM_MAC_CLOUDFLARE_ACCOUNT_ID','a'.repeat(32));vi.stubEnv('ATUM_MAC_CLOUDFLARE_ZONE_ID','b'.repeat(32));
  vi.stubEnv(missing,'');const rpc=vi.fn(),fetch=vi.fn();vi.stubGlobal('fetch',fetch);
  expect(await nativeMacRuntime(rpc).sweep(true)).toEqual({disabled:true});
  expect(rpc).not.toHaveBeenCalled();expect(fetch).not.toHaveBeenCalled();
 }
 vi.unstubAllEnvs();vi.unstubAllGlobals();
});

describe('Work edge in the cron sweep',()=>{
 const configure=()=>{
  vi.stubEnv('ATUM_MAC_ENV','test');vi.stubEnv('ATUM_MAC_CLOUDFLARE_API_TOKEN','fake');
  vi.stubEnv('ATUM_MAC_CLOUDFLARE_ACCOUNT_ID','a'.repeat(32));vi.stubEnv('ATUM_MAC_CLOUDFLARE_ZONE_ID','b'.repeat(32));
  vi.stubGlobal('fetch',vi.fn(async()=>Response.json({success:true,result:[]})));
  return vi.fn(async(name:string)=>name==='mac_route_scan'||name==='work_route_scan'?[]:null);
 };
 afterEach(()=>{vi.unstubAllEnvs();vi.unstubAllGlobals();});
 it('does not run the Work pass at all while neither ATUM_WORK_ACCESS_AUD nor READY is set',async()=>{
  vi.stubEnv('ATUM_WORK_ACCESS_AUD','');vi.stubEnv('ATUM_WORK_ACCESS_READY','');
  const rpc=configure();const result=await nativeMacRuntime(rpc).sweep(true);
  expect(rpc.mock.calls.map(c=>c[0])).not.toContain('work_route_scan');
  expect(result).toMatchObject({dryRun:false,work:{disabled:true}});
 });
 it('runs a withdraw-only pass with the audience tag but without READY, and the full pass with READY',async()=>{
  vi.stubEnv('ATUM_WORK_ACCESS_AUD','f'.repeat(64));vi.stubEnv('ATUM_WORK_ACCESS_READY','false');
  const rpc=configure();
  expect(await nativeMacRuntime(rpc).sweep(true)).toMatchObject({work:{dryRun:false,actions:[]}});
  expect(rpc).toHaveBeenCalledWith('work_route_scan',{p_env:'test'});
  vi.stubEnv('ATUM_WORK_ACCESS_READY','true');
  expect(await nativeMacRuntime(rpc).sweep(false)).toMatchObject({work:{dryRun:true}});
 });
 it('a Work failure fails the cron pass but never blocks the SSH sweep that ran first',async()=>{
  vi.stubEnv('ATUM_WORK_ACCESS_AUD','f'.repeat(64));vi.stubEnv('ATUM_WORK_ACCESS_READY','true');
  const rpc=configure();const failing=vi.fn(async(name:string,args:unknown)=>{if(name==='work_route_scan')throw new Error('0528 not applied');return rpc(name);});
  await expect(nativeMacRuntime(failing).sweep(true)).rejects.toMatchObject({status:503});
  expect(failing.mock.calls.map(c=>c[0])).toContain('mac_route_scan');
 });
});

describe('native Mac recovery with Cloudflare inventory responses',()=>{
 const owner='18000000-0000-4000-8000-000000000001',device='18000000-0000-4000-8000-000000000002';
 const oldTunnel='18000000-0000-4000-8000-000000000003',newTunnel='18000000-0000-4000-8000-000000000004';
 const fence='18000000-0000-4000-8000-000000000005';
 const oldLabel='a'.repeat(32),newLabel='b'.repeat(32);
 const oldDns='c'.repeat(32),workDns='d'.repeat(32),newDns='e'.repeat(32);
 const account='1'.repeat(32),zone='2'.repeat(32);
 const tunnels=`/client/v4/accounts/${account}/cfd_tunnel`,dns=`/client/v4/zones/${zone}/dns_records`;
 const host=(label:string)=>`mac-${label}.atumplatform.com`;
 const tunnelName=`atum-mac-test-${oldLabel}-${device}`;
 const created='2020-12-04T05:06:07.000Z';
 const oldRow={device,owner,environment:'test',label:oldLabel,tunnel_id:oldTunnel,dns_id:oldDns,
  state:'failed',fence,lease_until:created,updated_at:created};
 const oldRecord={id:oldDns,name:host(oldLabel),type:'CNAME',content:oldTunnel+'.cfargotunnel.com',
  created_on:created,modified_on:created,comment_modified_on:created,proxied:true,proxiable:true,
  ttl:1,settings:{},meta:{},tags:[],comment:'atum-mac-test-'+device};
 const workRecord={...oldRecord,id:workDns,name:`work-${oldLabel}.atumplatform.com`,comment:'atum-work-test-'+device};
 const {comment_modified_on: _commentTimestamp,...recordWithoutCommentTimestamp}=oldRecord;
 // An aged tunnel CNAME with no ownership marker must survive cleanup and the orphan sweep.
 const unrelated={...recordWithoutCommentTimestamp,id:'f'.repeat(32),name:host('0'.repeat(32)),comment:null};
 const tunnel={id:oldTunnel,name:tunnelName,account_tag:account,config_src:'cloudflare',remote_config:true,
  created_at:created,deleted_at:null,conns_active_at:null,conns_inactive_at:created,
  connections:[],metadata:{},status:'down',tun_type:'cfd_tunnel'};

 beforeEach(()=>{
  vi.stubEnv('ATUM_MAC_ENV','test');vi.stubEnv('ATUM_MAC_ACCESS_READY','true');
  vi.stubEnv('ATUM_MAC_HOST_PREFIX','mac-');vi.stubEnv('ATUM_MAC_HOST_SUFFIX','.atumplatform.com');
  vi.stubEnv('ATUM_MAC_CLOUDFLARE_API_TOKEN','fake');vi.stubEnv('ATUM_MAC_CLOUDFLARE_ACCOUNT_ID',account);
  vi.stubEnv('ATUM_MAC_CLOUDFLARE_ZONE_ID',zone);vi.stubEnv('ATUM_WORK_ACCESS_READY','false');
  vi.stubEnv('ATUM_WORK_ACCESS_AUD','');
 });
 afterEach(()=>{vi.unstubAllEnvs();vi.unstubAllGlobals();vi.restoreAllMocks();});

 function mockCloudflare(records: {name:string;id:unknown}[]=[unrelated,oldRecord,workRecord],tunnelResponse:unknown[]=[tunnel]){
  const calls:string[]=[];
  vi.stubGlobal('fetch',vi.fn(async(input:string,init:RequestInit)=>{
   const {pathname,searchParams}=new URL(input);
   const operation=`${init.method} ${pathname}`;
   calls.push(operation);
   let result:unknown;
   switch(operation) {
    case 'GET '+tunnels: result=tunnelResponse; break;
    case 'GET '+dns: result=records.filter(record=>!searchParams.has('name') || record.name===searchParams.get('name')); break;
    case 'POST '+tunnels: result={...tunnel,id:newTunnel,name:`atum-mac-test-${newLabel}-${device}`,conns_inactive_at:null,status:'inactive'}; break;
    case 'POST '+dns: result={...oldRecord,id:newDns,name:host(newLabel),content:newTunnel+'.cfargotunnel.com'}; break;
    case `GET ${tunnels}/${newTunnel}/token`: result='fixture-run-token'; break;
    case `PATCH ${tunnels}/${oldTunnel}`:
    case `DELETE ${tunnels}/${oldTunnel}/connections`:
    case `DELETE ${tunnels}/${oldTunnel}`:
    case `DELETE ${dns}/${oldDns}`:
    case `DELETE ${dns}/${workDns}`:
    case `PUT ${tunnels}/${newTunnel}/configurations`: result={}; break;
    default: throw new Error('unexpected Cloudflare request: '+operation);
   }
   return Response.json({success:true,errors:[],messages:[],result});
  }));
  return calls;
 }

 it.each([
  {state:'failed',tunnel_id:oldTunnel,dns_id:oldDns},
  {state:'teardown_pending',tunnel_id:null,dns_id:null},
 ])('cleans $state ownership before preparing a fresh tunnel and hostname',async(journal)=>{
  const calls=mockCloudflare();
  let row={...oldRow,...journal};
  const journalActions:string[]=[];
  const rpc=vi.fn(async(name:string,args:Record<string,unknown>)=>{
   if(name==='mac_route_begin'){
    journalActions.push('begin');
    if(row.state==='deleted')row={...row,state:'pending',label:newLabel,tunnel_id:null,dns_id:null};
   } else if(name==='mac_route_step'){
    const action=String(args.p_action);
    journalActions.push(action);
    if(action==='tunnel')row.tunnel_id=String(args.p_id);
    if(action==='dns')row.dns_id=String(args.p_id);
    if(['deleted','failed','prepared'].includes(action))row.state=action;
   } else throw new Error('unexpected journal call');
   return {...row};
  });
  await expect(nativeMacRuntime(rpc).prepare(owner,device)).resolves.toEqual({
   deviceServiceId:device,host:host(newLabel),tunnelToken:'fixture-run-token',
  });
  expect(journalActions).toEqual(['begin','deleted','begin','tunnel','tunnel','tunnel','dns','prepared']);
  expect(row).toMatchObject({state:'prepared',tunnel_id:newTunnel,dns_id:newDns});
  expect(calls.filter(call=>!call.startsWith('GET '))).toEqual([
   `PATCH ${tunnels}/${oldTunnel}`,`DELETE ${tunnels}/${oldTunnel}/connections`,
   `DELETE ${dns}/${oldDns}`,`DELETE ${dns}/${workDns}`,`DELETE ${tunnels}/${oldTunnel}`,
   `POST ${tunnels}`,`PUT ${tunnels}/${newTunnel}/configurations`,`POST ${dns}`,
  ]);
 });

 it('dry-run inventories nulls and reports only owned, aged orphans',async()=>{
  const calls=mockCloudflare(undefined,[tunnel,{...tunnel,id:newTunnel,created_at:null}]);
  const rpc=vi.fn(async()=>[]);
  await expect(nativeMacRuntime(rpc).sweep()).resolves.toMatchObject({dryRun:true,actions:[
   {kind:'tunnel',id:oldTunnel},{kind:'dns',id:oldDns},{kind:'dns',id:workDns},
  ]});
  expect(calls).toEqual(['GET '+tunnels,'GET '+dns]);
 });

 it('reports invalid inventory in prepare and sweep without logging provider data',async()=>{
  const warn=vi.spyOn(console,'warn').mockImplementation(()=>{});
  const calls=mockCloudflare([{...unrelated,id:{credential:'fixture-private-value'}}]);
  const rpc=vi.fn(async(name:string)=>name==='mac_route_scan'?[]:{...oldRow});
  await expect(nativeMacRuntime(rpc).prepare(owner,device)).rejects.toMatchObject({reason:'mac_route_unavailable'});
  await expect(nativeMacRuntime(rpc).sweep()).rejects.toMatchObject({reason:'mac_route_unavailable'});
  expect(rpc).toHaveBeenCalledWith('mac_route_step',expect.objectContaining({p_action:'failed'}));
  expect(calls).toEqual(['GET '+dns,'GET '+tunnels,'GET '+dns]);
  expect(warn.mock.calls).toEqual([
   ['atum_mac_route_failure',{stage:'cleanup.list_dns',reason:'cloudflare_invalid_response'}],
   ['atum_mac_route_failure',{stage:'sweep.list_dns',reason:'cloudflare_invalid_response'}],
  ]);
 });
});
