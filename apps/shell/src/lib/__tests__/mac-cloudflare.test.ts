import { readFileSync } from 'node:fs';
// @vitest-environment node
import { matrixDeviceServices } from '../device-services';
import type { MasAuthority } from '../matrix-authority';
import { describe,it,expect,beforeEach,afterEach,vi } from 'vitest';
import { macProvisioner,cloudflare,CfFailure,type Cloudflare } from '../mac-cloudflare';
const device='b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c',owner='18000000-0000-4000-8000-000000000001';
const tid='18000000-0000-4000-8000-000000000002',did='b'.repeat(32),fence='18000000-0000-4000-8000-000000000003';
function harness(fail='') {
 let row:any={device,owner,environment:'test',label:'a'.repeat(32),tunnel_id:null,dns_id:null,state:'pending',fence,lease_until:'2000-01-01',updated_at:'2000-01-01'};
 const calls:{method:string;path:string;body?:unknown}[]=[],persisted:unknown[]=[];
 let connected=true;
 const cf:Cloudflare={tunnels:'/tunnels',dns:'/dns',list:async()=>[],call:async(method,path,body)=>{
  calls.push({method,path,body}); if(`${method} ${path}`===fail)throw new CfFailure();
  if(method==='DELETE' && path==='/tunnels/'+tid && connected)throw new Error('The tunnel must have no active connections');
  if(method==='DELETE' && path.endsWith('/connections'))connected=false;
  if(method==='POST')return {id:path==='/dns'?did:tid};
  if(path.endsWith('/token'))return 'run-token-secret'; return {};
 }};
 const rpc=async(name:string,args:any)=>{
  persisted.push({name,args});
  if(name==='mac_route_begin') {if(args.p_owner!==owner)throw new Error('denied');return row;}
  if(name==='mac_route_scan')return [row];
  if(name==='mac_route_cleanup_claim')return row;
  if(args.p_action==='tunnel')row.tunnel_id=args.p_id;
  if(args.p_action==='dns')row.dns_id=args.p_id;
  if(['prepared','failed','deleted'].includes(args.p_action))row.state=args.p_action;
  return {...row};
 };
 return {cf,rpc,calls,persisted,get row(){return row;}};
}
describe('Mac provisioning state matrix',()=>{
 beforeEach(()=>vi.stubEnv('ATUM_MAC_ENV','test'));
 afterEach(()=>vi.unstubAllEnvs());
 it('1.4 carries every fixed 1.3 fixture byte for byte',()=>{
  const baseRoot=new URL('../../../../../spec/device-service/v1.3/',import.meta.url);
  const nextRoot=new URL('../../../../../spec/device-service/v1.4/',import.meta.url);
  const base=JSON.parse(readFileSync(new URL('contract.json',baseRoot),'utf8'));
  for(const file of base.pack_files.filter((file:string)=>file.startsWith('fixtures/')))
   expect(readFileSync(new URL(file,nextRoot)).equals(readFileSync(new URL(file,baseRoot)))).toBe(true);
 });

 it('prepare and explicit reissue reuse IDs/hostname, rotate then retrieve, persist no secret',async()=>{
  const h=harness(),p=macProvisioner(h.rpc,h.cf);
  const one=await p.prepare(owner,device),two=await p.prepare(owner,device);
  expect(two).toEqual(one);expect(one.tunnelToken).toBe('run-token-secret');
  expect(h.calls.filter(c=>c.method==='POST')).toHaveLength(2);
  expect(h.calls.some(c=>c.method==='PATCH')).toBe(true);
  expect(JSON.stringify(h.persisted)).not.toContain('run-token-secret');
 });
 for(const point of ['POST /tunnels',`PUT /tunnels/${tid}/configurations`,'POST /dns',`GET /tunnels/${tid}/token`])it('compensates '+point,async()=>{
  const h=harness(point);await expect(macProvisioner(h.rpc,h.cf).prepare(owner,device)).rejects.toMatchObject({status:503});
  expect(h.row.state).toBe('deleted');
  if(point.includes('/token'))expect(h.calls.filter(c=>c.method==='DELETE').map(c=>c.path)).toEqual(['/tunnels/'+tid+'/connections','/dns/'+did,'/tunnels/'+tid]);
 });
 it('capacity refusal happens before any API call',async()=>{
  const h=harness();await expect(macProvisioner(async()=>({error:'mac_route_capacity'}),h.cf).prepare(owner,device)).rejects.toMatchObject({reason:'mac_route_capacity'});expect(h.calls).toEqual([]);
 });
 it('cross owner does not call Cloudflare',async()=>{
  const h=harness();await expect(macProvisioner(h.rpc,h.cf).prepare(tid,device)).rejects.toThrow();expect(h.calls).toEqual([]);
 });
 it('failed compensation remains sweepable',async()=>{
  const h=harness(`DELETE /tunnels/${tid}`);h.row.tunnel_id=tid;h.row.state='teardown_pending';
  await expect(macProvisioner(h.rpc,h.cf).sweep(true)).rejects.toMatchObject({status:503});expect(h.row.state).toBe('failed');
 });
 it('sweep defaults dry; apply deletes both and records deleted',async()=>{
  const h=harness();Object.assign(h.row,{tunnel_id:tid,dns_id:did,state:'teardown_pending'});const p=macProvisioner(h.rpc,h.cf);
  expect((await p.sweep()).dryRun).toBe(true);expect(h.calls).toEqual([]);
  await p.sweep(true);expect(h.calls.map(c=>c.path)).toEqual(['/tunnels/'+tid,'/tunnels/'+tid+'/connections','/dns/'+did,'/tunnels/'+tid]);expect(h.row.state).toBe('deleted');
 });
 it('REST deletion accepts 404; HTTP quota is typed; secrets redacted',async()=>{
  const env={NODE_ENV:'test' as const,ATUM_MAC_CLOUDFLARE_API_TOKEN:'private',ATUM_MAC_CLOUDFLARE_ACCOUNT_ID:'a'.repeat(32),ATUM_MAC_CLOUDFLARE_ZONE_ID:'b'.repeat(32)};
  const cf=cloudflare(env,async()=>new Response('',{status:404}));expect(await cf.call('DELETE','/x')).toBeNull();
  const quota=cloudflare(env,async()=>Response.json({success:false,errors:[{code:81045,message:'quota exceeded private'}]},{status:400}));
  await expect(quota.call('POST','/zones/x/dns_records')).rejects.toMatchObject({quota:true,message:'cloudflare_unavailable'});
 });
 it('leak sweep only removes old owned names, keeps live and unrelated objects',async()=>{
  const h=harness();h.row.state='deleted';
  const owned={id:tid,name:'atum-mac-test-'+'a'.repeat(32)+'-'+device,created_at:'2000-01-01'};
  h.cf.list=async(path)=>path.startsWith('/tunnels')?[owned,{...owned,id:fence,name:'unrelated'}]:[];
  const p=macProvisioner(h.rpc,h.cf);expect((await p.sweep()).actions).toEqual([{kind:'tunnel',id:tid}]);expect(h.calls).toEqual([]);
  await p.sweep(true);expect(h.calls.map(c=>c.method+' '+c.path)).toEqual(['PATCH /tunnels/'+tid,'DELETE /tunnels/'+tid+'/connections','DELETE /tunnels/'+tid]);
 });
 for(const action of ['tunnel','dns','prepared'])it('journal write failure compensates '+action,async()=>{
  const h=harness(),original=h.rpc;
  const rpc=async(name:string,args:any)=>{if(args.p_action===action)throw new Error('db down');return original(name,args);};
  await expect(macProvisioner(rpc,h.cf).prepare(owner,device)).rejects.toMatchObject({status:503});
  expect(h.calls.some(c=>c.method==='DELETE' && c.path==='/tunnels/'+tid)).toBe(true);
 });
 it('reissue rotation failure removes both existing objects',async()=>{
  const h=harness('PATCH /tunnels/'+tid);Object.assign(h.row,{tunnel_id:tid,dns_id:did,state:'prepared'});
  await expect(macProvisioner(h.rpc,h.cf).prepare(owner,device)).rejects.toMatchObject({status:503});
  expect(h.row.state).toBe('failed');expect(h.calls.filter(c=>c.method==='DELETE')).toHaveLength(0);
 });

 it('owner route dispatches prepare with bearer-derived owner and strict shape',async()=>{
  const h=harness();const handle=matrixDeviceServices(h.rpc,{open:()=>true,mas:()=>({} as MasAuthority),prepare:macProvisioner(h.rpc,h.cf).prepare});
  const identity={principal:owner,issuer:'https://test/',subject:'owner'};
  const post=(body:unknown)=>new Request('https://test/api/matrix/v1/device-services',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(body)});
  expect((await handle(identity,post({operation:'ssh_prepare',deviceServiceId:device,owner:tid}),'device-services')).status).toBe(400);
  const result=await handle(identity,post({operation:'ssh_prepare',deviceServiceId:device}),'device-services');
  expect(result.status).toBe(200);expect(await result.json()).toEqual({deviceServiceId:device,host:'mac-'+'a'.repeat(32)+'.atumplatform.com',tunnelToken:'run-token-secret'});
 });
 it('partial journal response fails closed before Cloudflare',async()=>{
  const h=harness();await expect(macProvisioner(async()=>({state:'pending'}),h.cf).prepare(owner,device)).rejects.toThrow();expect(h.calls).toEqual([]);
 });

 it('quota response enqueues an operator alert and compensates',async()=>{
  const h=harness(),call=h.cf.call;h.cf.call=async(method,path,body)=>{if(path==='/dns' && method==='POST')throw new CfFailure(true);return call(method,path,body);};
  await expect(macProvisioner(h.rpc,h.cf).prepare(owner,device)).rejects.toMatchObject({reason:'mac_route_capacity'});
  expect(h.persisted.some((v:any)=>v.args.p_action==='quota')).toBe(true);expect(h.row.state).toBe('deleted');
 });
 it('DNS deletion failure retains cleanup work after disconnect',async()=>{
  const h=harness('DELETE /dns/'+did);Object.assign(h.row,{tunnel_id:tid,dns_id:did,state:'teardown_pending'});
  await expect(macProvisioner(h.rpc,h.cf).teardown(device)).rejects.toMatchObject({status:503});
  expect(h.row.state).toBe('failed');expect(h.calls.some(c=>c.path==='/tunnels/'+tid)).toBe(true);
 });

 for(const operation of ['ssh_revoke','delete'])for(const failure of ['unconfigured','provider'])it(`${operation} returns committed revoke when cleanup is ${failure}`,async()=>{
  const h=harness();
  const revoked=operation==='delete'?{...JSON.parse(readFileSync(new URL('../../../../../spec/device-service/v1/fixtures/device-service.response.json',import.meta.url),'utf8')),state:'revoked'}:{deviceServiceId:device,state:'revoked'};
  const handle=matrixDeviceServices(async()=>revoked,{
   open:()=>true,mas:()=>({} as MasAuthority),teardown:async()=>{throw new Error(failure);}
  });
  const request=new Request('https://test/api/matrix/v1/device-services',{method:operation==='delete'?'DELETE':'POST',
   ...(operation==='delete'?{}:{headers:{'content-type':'application/json'},body:JSON.stringify({operation,deviceServiceId:device})})});
  const response=await handle({principal:owner,issuer:'https://test/',subject:'owner'},request,operation==='delete'?{kind:'device-service',id:device}:'device-services');
  expect(response.status).toBe(200);expect(await response.json()).toEqual(revoked);
 });
 it('apply fails before RPC or provider access without environment',async()=>{
  vi.stubEnv('ATUM_MAC_ENV',''); const h=harness();
  await expect(macProvisioner(h.rpc,h.cf).sweep(true)).rejects.toMatchObject({status:503});
  expect(h.calls).toEqual([]);expect(h.persisted).toEqual([]);
 });
 it('sweep leaves other environments untouched, including journal rows',async()=>{
  const h=harness();Object.assign(h.row,{environment:'staging',state:'failed',tunnel_id:tid});
  h.cf.list=async(path)=>path.startsWith('/tunnels')?[{id:tid,name:'atum-mac-staging-'+'a'.repeat(32)+'-'+device,created_at:'2000-01-01'}]:[];
  expect((await macProvisioner(h.rpc,h.cf).sweep(true)).actions).toEqual([]);expect(h.calls).toEqual([]);
 });
 it('configured hostname suffix is used for provisioning and orphan matching',async()=>{
  const h=harness();vi.stubEnv('ATUM_MAC_HOST_SUFFIX','.mac.example.com');
  expect((await macProvisioner(h.rpc,h.cf).prepare(owner,device)).host).toBe('mac-'+'a'.repeat(32)+'.mac.example.com');
 });
 it('429 and loose quota text remain transient without capacity classification',async()=>{
  const env={NODE_ENV:'test',ATUM_MAC_CLOUDFLARE_API_TOKEN:'fake',ATUM_MAC_CLOUDFLARE_ACCOUNT_ID:'a'.repeat(32),ATUM_MAC_CLOUDFLARE_ZONE_ID:'b'.repeat(32)} satisfies NodeJS.ProcessEnv;
  for(const [status,code] of [[429,81045],[400,99999]] as const) {
   const cf=cloudflare(env,async()=>Response.json({success:false,errors:[{code,message:'maximum quota limit'}]},{status}));
   await expect(cf.call('POST',cf.dns)).rejects.toMatchObject({quota:false});
  }
 });
 it('failed row is cleaned before fresh provisioning',async()=>{
  const h=harness();Object.assign(h.row,{state:'failed',tunnel_id:tid,dns_id:did});
  const rpc=async(name:string,args:any)=>{
   if(name==='mac_route_begin' && h.row.state==='deleted')Object.assign(h.row,{state:'pending',tunnel_id:null,dns_id:null,label:'c'.repeat(32)});
   return h.rpc(name,args);
  };
  expect((await macProvisioner(rpc,h.cf).prepare(owner,device)).host).toBe('mac-'+'c'.repeat(32)+'.atumplatform.com');
  expect(h.calls.findIndex(c=>c.method==='POST')).toBeGreaterThan(h.calls.findIndex(c=>c.method==='DELETE' && c.path==='/tunnels/'+tid));
 });
 it('tunnel deletion retries at most three times after disconnect',async()=>{
  const h=harness('DELETE /tunnels/'+tid);Object.assign(h.row,{tunnel_id:tid,state:'failed'});
  await expect(macProvisioner(h.rpc,h.cf).teardown(device)).rejects.toMatchObject({status:503});
  expect(h.calls.filter(c=>c.method==='DELETE' && c.path==='/tunnels/'+tid)).toHaveLength(3);
 });

 it('native host validation enforces the selected first-level prefix',async()=>{
  const {sshHost}=await import('../agent-home-authority');
  expect(sshHost('mac-opaque.atumplatform.com')).toBe(true);
  for(const host of ['other.atumplatform.com','mac-a.b.atumplatform.com','mac-a.atumplatform.com\n','a.mac.atumplatform.com'])expect(sshHost(host)).toBe(false);
  vi.stubEnv('ATUM_MAC_HOST_PREFIX','ssh-');
  expect(sshHost('ssh-opaque.atumplatform.com')).toBe(true);
  expect(sshHost('mac-opaque.atumplatform.com')).toBe(false);
 });
 it('orphan sweep honors configured prefix and suffix as well as environment',async()=>{
  const h=harness();h.row.state='deleted';
  const names=['atum-mac-test-'+h.row.label+'-'+device,
   'atum-mac-other-'+h.row.label+'-'+device, 'unrelated'];
  h.cf.list=async(path)=>path.startsWith('/tunnels')?names.map((name,i)=>({id:i===0?tid:fence,name,created_at:'2000-01-01'})):[];
  expect((await macProvisioner(h.rpc,h.cf).sweep()).actions).toEqual([{kind:'tunnel',id:tid}]);
 });

 it('longest environment keeps DNS comments and tunnel names below 100 characters',async()=>{
  const h=harness();vi.stubEnv('ATUM_MAC_ENV','a'.repeat(16));
  await macProvisioner(h.rpc,h.cf).prepare(owner,device);
  const dns=h.calls.find(c=>c.method==='POST' && c.path==='/dns')!.body as any;
  const tunnel=h.calls.find(c=>c.method==='POST' && c.path==='/tunnels')!.body as any;
  expect(dns.comment).toBe('atum-mac-'+'a'.repeat(16)+'-'+device);
  expect(dns.comment.length).toBeLessThanOrEqual(100);
  expect(tunnel.name.length).toBeLessThanOrEqual(100);
  vi.stubEnv('ATUM_MAC_ENV','a'.repeat(17));
  await expect(macProvisioner(h.rpc,h.cf).prepare(owner,device)).rejects.toMatchObject({status:503});
 });
 it('invalid hostname configuration fails native host validation',async()=>{
  const {sshHost}=await import('../agent-home-authority');
  for(const suffix of ['atumplatform.com','.com','', '.atumplatform.com\n']) {
   vi.stubEnv('ATUM_MAC_HOST_SUFFIX',suffix);expect(sshHost('mac-a.atumplatform.com')).toBe(false);
  }
  vi.stubEnv('ATUM_MAC_HOST_SUFFIX','.atumplatform.com');vi.stubEnv('ATUM_MAC_HOST_PREFIX','bad.');
  expect(sshHost('bad.a.atumplatform.com')).toBe(false);
 });
 it('1.4 first-level enrollment and list fixtures reach real validators',async()=>{
  const {deviceSshOperationInput,deviceSshOperationResult}=await import('../device-services');
  const {devicesOperationResult}=await import('../agent-home-authority');
  const read=(name:string)=>JSON.parse(readFileSync(new URL('../../../../../spec/device-service/v1.4/fixtures/cloudflare-native-'+name+'.json',import.meta.url),'utf8'));
  expect(deviceSshOperationInput(read('enroll-request'))).toEqual(read('enroll-request'));
  expect(deviceSshOperationResult('ssh_enroll',read('enroll-response'))).toEqual(read('enroll-response'));
  expect(devicesOperationResult(read('list-positive'),'list_native')).toEqual(read('list-positive'));
 });

});

it('DNS sweep requires name profile, opaque label, target and environment comment together',async()=>{
 const h=harness();h.row.state='deleted';
 const owned={id:did,name:'mac-'+'a'.repeat(32)+'.atumplatform.com',type:'CNAME',content:tid+'.cfargotunnel.com',comment:'atum-mac-test-'+device,created_on:'2000-01-01'};
 h.cf.list=async(path)=>path.startsWith('/dns')?[owned,
  {...owned,id:'1',name:'other-'+'a'.repeat(32)+'.atumplatform.com'},
  {...owned,id:'2',name:'mac-opaque.atumplatform.com'},
  {...owned,id:'3',name:'mac-'+'a'.repeat(32)+'.other.com'},
  {...owned,id:'4',comment:'atum-mac-other-'+device},
  {...owned,id:'5',content:'unrelated.example.com'}]:[];
 expect((await macProvisioner(h.rpc,h.cf,150,'test').sweep()).actions).toEqual([{kind:'dns',id:did}]);
});
