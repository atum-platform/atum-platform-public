import { randomBytes } from 'node:crypto';
import { z } from 'zod';
import type { Rpc } from './matrix-authority.ts';
import { CloudAuthorityError } from './cloud-execution-authority.ts';

export const prefix = 'atum-mac-';
export function macHostSuffix(env:NodeJS.ProcessEnv=process.env) {
  const value=env.ATUM_MAC_HOST_SUFFIX ?? '.atumplatform.com';
  if(!/^([.][a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?){2,}$(?![\s\S])/.test(value) || value.length>189)throw new Error('invalid Mac hostname suffix');
  return value;
}
export function macHostPrefix(env:NodeJS.ProcessEnv=process.env) {
  const value=env.ATUM_MAC_HOST_PREFIX ?? 'mac-';
  if(!/^[a-z0-9][a-z0-9-]{0,30}$(?![\s\S])/.test(value) && value!=='')throw new Error('invalid Mac hostname prefix');
  return value;
}
const rowSchema = z.object({ device:z.uuid(), owner:z.uuid(), environment:z.string(), label:z.string().regex(/^[a-f0-9]{32}$/),
  tunnel_id:z.uuid().nullable(), dns_id:z.string().regex(/^[a-f0-9]{32}$/).nullable(),
  state:z.enum(['pending','prepared','failed','teardown_pending','deleted']), fence:z.uuid(), lease_until:z.string(), updated_at:z.string() });
export type MacRoute = z.infer<typeof rowSchema>;
export interface CfObject { id:string; name:string; created_on?:string|undefined; created_at?:string|undefined; type?:string|undefined; content?:string|undefined; comment?:string|undefined }
export interface Cloudflare {
  call(method:string,path:string,body?:unknown):Promise<unknown>;
  tunnels:string; dns:string;
  list(path:string):Promise<CfObject[]>;
}
/**
 * Time bounds that keep every Cloudflare write inside the lease that authorized it. The Mac route's claim lasts five minutes (SQL `interval '5 minutes'`, 0513/0528).
 * A request is aborted after CF_REQUEST_TIMEOUT_MS (connect, response and body together; there is no retry inside `call`). One Mac's whole Work pass may run for
 * WORK_MAC_BUDGET_MS before it stops writing. Both are far below the lease, so a write that starts right after a successful lease check ends long before a takeover can begin.
 */
export const ROUTE_LEASE_MS=300_000;
export const CF_REQUEST_TIMEOUT_MS=10_000;
export const WORK_MAC_BUDGET_MS=90_000;
export class CfFailure extends Error {
  readonly quota:boolean; readonly status:number|undefined;
  readonly reason:'cloudflare_unavailable'|'cloudflare_invalid_response';
  constructor(quota=false,status?:number,reason:CfFailure['reason']='cloudflare_unavailable') {
    super('cloudflare_unavailable'); this.quota=quota; this.status=status; this.reason=reason;
  }
  /** HTTP 429: the batch backs off to the next run instead of retrying in a loop. */
  get rateLimited() { return this.status===429; }
}
const optionalCfText=z.string().nullish().transform(value=>value??undefined);
// Keep identity and the fields used for ownership/age checks. Cloudflare can send
// null for unset values and adds provider-specific metadata to both list endpoints.
const cfListSchema=z.array(z.object({id:z.string(),name:z.string(),
  created_on:optionalCfText,created_at:optionalCfText,type:optionalCfText,content:optionalCfText,comment:optionalCfText}));

export function reportMacRouteFailure(stage:string,error:unknown) {
  let reason='unavailable';
  if(error instanceof CfFailure) {
    reason=error.rateLimited?'cloudflare_rate_limited':error.quota?'cloudflare_quota':error.reason;
  } else if(error instanceof z.ZodError) {
    reason='invalid_response';
  } else if(error instanceof CloudAuthorityError && (error.reason==='mac_route_busy' || error.reason==='mac_route_capacity')) {
    reason=error.reason;
  }
  // Only fixed stage/reason codes and the numeric HTTP status. Provider bodies,
  // paths, parse issues and exception messages can contain credentials or IDs.
  console.warn('atum_mac_route_failure',{stage,reason,...(error instanceof CfFailure && error.status!==undefined?{status:error.status}:{})});
}
async function diagnose<T>(stage:string,operation:()=>Promise<T>):Promise<T> {
  try { return await operation(); } catch(error) { reportMacRouteFailure(stage,error); throw error; }
}

export function cloudflare(env:NodeJS.ProcessEnv, fetcher:typeof fetch=fetch, timeoutMs:number=CF_REQUEST_TIMEOUT_MS):Cloudflare {
  const token=env.ATUM_MAC_CLOUDFLARE_API_TOKEN, account=env.ATUM_MAC_CLOUDFLARE_ACCOUNT_ID, zone=env.ATUM_MAC_CLOUDFLARE_ZONE_ID;
  if (!token || !account?.match(/^[a-f0-9]{32}$/) || !zone?.match(/^[a-f0-9]{32}$/)) throw new CloudAuthorityError(503,'mac_route_unavailable');
  const call=async(method:string,path:string,body?:unknown):Promise<unknown>=>{
    let response:Response;
    try { response=await fetcher('https://api.cloudflare.com/client/v4'+path,{method,headers:{Authorization:`Bearer ${token}`,'Content-Type':'application/json'},
      ...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(timeoutMs),cache:'no-store'}); } catch { throw new CfFailure(); }
    if ((method==='DELETE' || method==='PATCH') && response.status===404) return null;
    const data=await response.json().catch(()=>{throw new CfFailure(false,response.status,'cloudflare_invalid_response');}) as {success?:boolean;result?:unknown;errors?:({code?:number;message?:string}|null)[]}|null;
    if (!response.ok || data?.success!==true) throw new CfFailure(response.status!==429 && Array.isArray(data?.errors) && data.errors.some(e=>(path.includes('/dns_records') && e?.code===81045) || (path.endsWith('/cfd_tunnel') && e?.code===1003 && e.message==='tunnel quota exceeded')),response.status);
    return data.result;
  };
  return {call,tunnels:`/accounts/${account}/cfd_tunnel`,dns:`/zones/${zone}/dns_records`,
    async list(path) {
      const result:CfObject[]=[];
      for(let page=1;;page++) {
        const rows=cfListSchema.safeParse(await call('GET',`${path}${path.includes('?')?'&':'?'}per_page=100&page=${page}`));
        if(!rows.success)throw new CfFailure(false,undefined,'cloudflare_invalid_response');
        result.push(...rows.data); if(rows.data.length<100)return result;
      }
    }};
}

// ---- Work edge (self-work slice A, decision D20): the Work hostname beside the Mac's own, on the SAME tunnel -------------------------------
// `work-<label><suffix>` (SQL: atum_private.work_route_host) -> the Mac's tunnel -> ingress rule -> the Mac's Work gate unix socket. Access is ONE shared
// self-hosted application on `work-*<suffix>` with a service-token-only policy (deploy/native-mac-access.mts, created once); this provisioner never
// creates or edits an Access application, and the audience tag it records per Mac is that application's (not secret) AUD tag.
export const workHostPrefix='work-';
/** The one path the Mac's gate serves (packages/protocol WORK_GATE_PATH, desktop apps/desktop/electron/work/gate/contract.ts). Anything else is a 404 at the edge. */
export const WORK_INGRESS_PATH='^/agent/mcp$';
/**
 * The ONE path the Mac's Work gate binds: `<macOS home>/.atum/w/<first 12 hex of sha256(account key)>/g` (desktop apps/desktop/electron/work/mount/gate-factory.ts
 * `workSocketPath`, base `join(home,'.atum','w')`). Anchored whole: `/Users/<short name>/.atum/w/<12 lowercase hex>/g`. Anything else the Mac "reports" (`/var/run/docker.sock`,
 * another prefix's socket, `..`, `//`) is never written into a tunnel: the ingress rule would otherwise expose that socket to the Work gate's shared Access policy.
 * `/Users/Shared` (any letter case: the macOS volume is case-insensitive) is the world-writable shared folder, not a home. Mirrored in SQL by atum_private.work_socket_valid (0528), which also refuses it at enroll time.
 * What the desktop enforces on the Mac (not repeated here): `bindGateSocket` creates the directory 0700 and refuses one that is a symlink, not a directory, not owned by the
 * macOS user or group/world accessible; it refuses a path over 100 bytes, a non-socket or live socket on the path, and checks the bound socket is 0600 and user-owned.
 */
const SOCKET_PATH=/^\/Users\/[A-Za-z0-9_][A-Za-z0-9._-]{0,30}\/\.atum\/w\/[0-9a-f]{12}\/g$/;
const AUDIENCE_TAG=/^[0-9a-f]{64}$/;
export const workSocketValid=(path:string)=>typeof path==='string' && SOCKET_PATH.test(path) && Buffer.byteLength(path)<=100 && !path.includes('..') && path.split('/')[2]!.toLowerCase()!=='shared';
export interface IngressRule { hostname?:string|undefined; path?:string|undefined; service?:string|undefined; [key:string]:unknown }
export const workIngressRule=(host:string,socketPath:string):IngressRule=>({hostname:host,path:WORK_INGRESS_PATH,service:'unix:'+socketPath});
const sameRule=(a:IngressRule|undefined,b:IngressRule)=>!!a && a.hostname===b.hostname && a.path===b.path && a.service===b.service;
/**
 * Merge one hostname's rule into a tunnel's remote ingress: every other rule (the Mac's SSH rule, any later one) is kept as it is, the rule for `host`
 * is replaced, added or (when null) removed, and exactly one catch-all stays last (Cloudflare requires it). Pure; no network.
 */
export function mergeIngress(current:IngressRule[],host:string,rule:IngressRule|null):IngressRule[] {
  const catchAll=current.find(entry=>entry.hostname===undefined && entry.path===undefined) ?? {service:'http_status:404'};
  const merged:IngressRule[]=[]; let placed=false;
  for(const entry of current) {
    if(entry.hostname===undefined && entry.path===undefined)continue; // the one catch-all is re-added last
    if(entry.hostname!==host) { merged.push(entry); continue; }
    if(rule && !placed) { merged.push(rule); placed=true; } // replaced where it stood, so a no-change merge is byte-identical
  }
  if(rule && !placed)merged.push(rule);
  return [...merged,catchAll];
}
export const ingressHas=(current:IngressRule[],host:string,rule:IngressRule|null)=>{
  const mine=current.filter(entry=>entry.hostname===host);
  return rule?mine.length===1 && sameRule(mine[0],rule):mine.length===0;
};
const tunnelConfig=z.object({config:z.object({ingress:z.array(z.record(z.string(),z.unknown())).optional()}).passthrough().nullish()}).passthrough().nullish();
const workRowSchema=z.object({device:z.uuid(),owner:z.uuid(),label:z.string().regex(/^[a-f0-9]{32}$/),tunnel_id:z.uuid(),environment:z.string(),host:z.string().min(3).max(253),
  socket_path:z.string().nullable(),route_epoch:z.number().int().min(1),audience_tag:z.string().regex(AUDIENCE_TAG).nullable(),edge_state:z.enum(['none','dirty']),
  qualifies:z.boolean(),lease_until:z.string()});
const workClaimSchema=workRowSchema.extend({fence:z.uuid()});
/** This holder no longer owns the Mac (lease lapsed or taken over) or spent its per-Mac budget: stop, write nothing more. */
class LostClaim extends Error { readonly reason:'lease_lost'|'budget_exceeded'; constructor(reason:'lease_lost'|'budget_exceeded') { super(reason); this.reason=reason; } }
export interface WorkEdgeResult { dryRun:boolean; actions:{kind:string;id:string}[]; skipped:{device:string;reason:string}[]; stopped:'rate_limited'|'quota'|null }
const objectId=(v:unknown, tunnel:boolean)=>z.object({id:tunnel?z.uuid():z.string().regex(/^[a-f0-9]{32}$/)}).parse(v).id;
export function macProvisioner(rpc:Rpc,cf:Cloudflare,max=150,environment=process.env.ATUM_MAC_ENV,suffix=macHostSuffix(),hostPrefix=macHostPrefix(),workAudience:string|null=process.env.ATUM_WORK_ACCESS_AUD??null) {
  const tag=environment && /^[a-z][a-z0-9-]{0,15}$(?![\s\S])/.test(environment)?environment:null;
  const requireTag=(stage:string)=>{
    if(tag)return;
    const error=new CloudAuthorityError(503,'mac_route_unavailable');
    reportMacRouteFailure(stage,error);
    throw error;
  };
  const host=(r:MacRoute)=>hostPrefix+r.label+suffix;
  const commentTag=(r:MacRoute)=>prefix+tag+'-'+r.device;
  const workHost=(r:{label:string})=>workHostPrefix+r.label+suffix;
  const workComment=(device:string)=>'atum-work-'+tag+'-'+device;
  const cnameList=cf.dns+'?type=CNAME';
  async function readIngress(id:string) {
    const parsed=tunnelConfig.parse(await cf.call('GET',`${cf.tunnels}/${id}/configurations`));
    const config=(parsed?.config??{}) as Record<string,unknown>;
    return {config,ingress:(Array.isArray(config.ingress)?config.ingress:[]) as IngressRule[]};
  }
  // Keep names below 100 bytes, independent of the hostname profile.
  const routeName=(r:MacRoute)=>prefix+tag+'-'+r.label+'-'+r.device;
  const tunnelList=cf.tunnels+'?is_deleted=false&include_prefix='+encodeURIComponent(prefix+tag+'-');
  async function disconnect(id:string) {
    await cf.call('PATCH',`${cf.tunnels}/${id}`,{tunnel_secret:randomBytes(32).toString('base64')});
    await cf.call('DELETE',`${cf.tunnels}/${id}/connections`);
  }
  async function deleteTunnel(id:string) {
    for(let attempt=0;attempt<3;attempt++) {
      try { await cf.call('DELETE',`${cf.tunnels}/${id}`); return; } catch(error) { if(attempt===2)throw error; await new Promise(resolve=>setTimeout(resolve,100*(attempt+1))); }
    }
  }
  const lease=async(device:string,fence:string,release:boolean)=>(await rpc('work_route_lease',{p_device:device,p_fence:fence,p_release:release}))===true;
  const edgeMark=async(device:string,fence:string,state:'none'|'dirty')=>(await rpc('work_route_edge_mark',{p_device:device,p_fence:fence,p_state:state}))===true;
  const step=async(r:MacRoute,action:string,id?:string)=>rowSchema.parse(await rpc('mac_route_step',{p_device:r.device,p_fence:r.fence,p_action:action,p_id:id??null}));
  const begin=(owner:string,device:string)=>diagnose('prepare.begin',async()=>{
    const answer=await rpc('mac_route_begin',{p_owner:owner,p_device:device,p_max:max,p_env:tag});
    if(answer && typeof answer==='object' && 'error' in answer)throw new CloudAuthorityError(503,String(answer.error));
    return rowSchema.parse(answer);
  });
  async function cleanup(r:MacRoute) {
    let stage='cleanup.list_tunnels';
    try {
      if(!r.tunnel_id) {
        const objects=(await cf.list(tunnelList)).filter(o=>o.name===routeName(r));
        if(objects.length>1)throw new Error('ambiguous tunnel');
        if(objects[0])r={...r,tunnel_id:objectId(objects[0],true)};
      }
      // Inspect both DNS names before mutating the route. A failed inventory
      // leaves the provider resources available for the next cleanup attempt.
      stage='cleanup.list_dns';
      const records=await cf.list(cnameList);
      if(!r.dns_id && r.tunnel_id) {
        const objects=records.filter(o=>o.name===host(r) && o.comment===commentTag(r) && o.content===r.tunnel_id+'.cfargotunnel.com');
        if(objects.length>1)throw new Error('ambiguous DNS');
        if(objects[0])r={...r,dns_id:objectId(objects[0],false)};
      }

      // Rotate credentials and disconnect connectors before deleting DNS and tunnel.
      stage='cleanup.disconnect';
      if(r.tunnel_id)await disconnect(r.tunnel_id);
      stage='cleanup.delete_dns';
      if(r.dns_id)await cf.call('DELETE',`${cf.dns}/${r.dns_id}`);
      // The Work hostname goes with its Mac's route. The ingress rule is part of the tunnel's remote configuration and is deleted with the tunnel.
      for(const record of records.filter(o=>o.name===workHost(r) && o.comment===workComment(r.device))) {
        await cf.call('DELETE',`${cf.dns}/${record.id}`);
      }
      stage='cleanup.delete_tunnel';
      if(r.tunnel_id)await deleteTunnel(r.tunnel_id);
    } catch(error) {
      reportMacRouteFailure(stage,error);
      await diagnose('cleanup.journal',()=>step(r,'failed'));
      throw new CloudAuthorityError(503,'mac_route_unavailable');
    }
    await diagnose('cleanup.journal',()=>step(r,'deleted'));
  }
  return {
    async prepare(owner:string,device:string) {
      requireTag('prepare.environment');
      // SQL authorizes and returns recoverable cleanup work for this owned active device.
      let r=await begin(owner,device);
      if(['failed','teardown_pending'].includes(r.state)) {
        await cleanup(r);
        r=await begin(owner,device);
      }
      const reused=!!r.tunnel_id;
      let stage='prepare.tunnel';
      try {
        if(!r.tunnel_id) {
          const id=objectId(await cf.call('POST',cf.tunnels,{name:routeName(r),config_src:'cloudflare'}),true);
          r={...r,tunnel_id:id}; // Keep in memory too, in case journal persistence itself fails.
          await step(r,'tunnel',id);
        } else {
          // GET /token alone does not rotate. Never derive the replacement from the old credential.
          await disconnect(r.tunnel_id);
        }
        // Merge, never overwrite: a reissue must keep the Work rule (and anything else) the tunnel's remote configuration already holds. An unreadable
        // configuration falls back to the SSH rule alone; the Work reconcile restores its rule on the next run.
        const current=reused && r.tunnel_id?await readIngress(r.tunnel_id).catch(()=>({config:{} as Record<string,unknown>,ingress:[] as IngressRule[]})):{config:{} as Record<string,unknown>,ingress:[] as IngressRule[]};
        // The read above may have outlived this route's lease (a sweep or a newer begin then owns the tunnel): the whole-configuration PUT below would write that stale
        // snapshot over theirs. `tunnel` with the id it already holds is the fenced, lease-checked, idempotent step that proves this holder still owns the route.
        stage='prepare.ingress';
        await step(r,'tunnel',r.tunnel_id!);
        await cf.call('PUT',`${cf.tunnels}/${r.tunnel_id}/configurations`,{config:{...current.config,ingress:mergeIngress(current.ingress,host(r),{hostname:host(r),service:'ssh://localhost:22'})}});
        if(!r.dns_id) {
          stage='prepare.dns';
          await step(r,'tunnel',r.tunnel_id!); // same fence check before the next external write
          const id=objectId(await cf.call('POST',cf.dns,{type:'CNAME',name:host(r),content:r.tunnel_id+'.cfargotunnel.com',proxied:true,ttl:1,comment:commentTag(r)}),false);
          r={...r,dns_id:id}; await step(r,'dns',id);
        }
        stage='prepare.token';
        const tunnelToken=z.string().min(1).max(16384).parse(await cf.call('GET',`${cf.tunnels}/${r.tunnel_id}/token`));
        stage='prepare.publish';
        await step(r,'prepared');
        return {deviceServiceId:device,host:host(r),tunnelToken};
      } catch(error) {
        reportMacRouteFailure(stage,error);
        if(error instanceof CfFailure && error.quota) { try { await step(r,'quota'); } catch { /* recovery still required */ } }
        try { await cleanup(r); } catch { /* durable pending row remains sweepable */ }
        throw new CloudAuthorityError(503,error instanceof CfFailure && error.quota?'mac_route_capacity':'mac_route_unavailable');
      }
    },
    async teardown(device:string) {
      requireTag('teardown.environment');
      const claim=await rpc('mac_route_cleanup_claim',{p_device:device,p_env:tag});
      if(claim!==null) { const r=rowSchema.parse(claim); if(r.environment!==tag)throw new CloudAuthorityError(503,'mac_route_unavailable'); await cleanup(r); }
    },
    /**
     * Work edge reconcile (self-work slice A, D20). For every prepared Mac the scan returns: a Mac that qualifies (route prepared, socket path reported,
     * Work screen accepted, current enrollment epoch) gets, in this order, (1) its Work ingress rule merged into its tunnel's remote configuration beside the
     * SSH rule, (2) a proxied CNAME `work-<label><suffix>` to the same tunnel, (3) the shared Work application's audience tag via work_route_provision (write-once).
     * The Mac reads its facts only after (3), so nothing is advertised before the edge exists. A Mac that stops qualifying (or whose Work Access is not READY) loses its Work DNS
     * record and ingress rule. Every step is idempotent, so any failure is retried whole on the next run; no Cloudflare id is journaled (the record is found by
     * exact name and comment). `create:false` (Work Access not declared ready, or no audience tag configured) only removes. A 429 or a quota error ends the run.
     *
     * Ownership. Each Mac is claimed with the Mac route's own fence and 5-minute lease (a concurrent prepare or cleanup is excluded). A claim is only proof of ownership while
     * the lease lives, and a stale holder (a stalled request, a paused process) must never write after a newer holder took over, so: after EVERY external read the lease is
     * renewed or the Mac is abandoned, and before EVERY external write the same (`read` / `write` below; the fenced renewal answers false for a lapsed lease or a changed fence).
     * Nothing read before a lost lease can be written after it: the whole-configuration PUT, the DNS write and the tag only ever follow a renewal that came after the read they
     * rest on. The dirty mark is a fenced call made unconditionally before any provisioning write, whatever the scan snapshot said. Every request is bounded by
     * CF_REQUEST_TIMEOUT_MS and one Mac's pass by WORK_MAC_BUDGET_MS, both far below the lease. The residual window is a process frozen for the whole lease length between
     * a renewal and the request it guards; Cloudflare offers no conditional write to close it.
     */
    async work(apply=false,options:{create?:boolean}={}):Promise<WorkEdgeResult> {
      requireTag('work.environment');
      const create=options.create!==false && !!workAudience && AUDIENCE_TAG.test(workAudience);
      const rows=z.array(workRowSchema).parse(await rpc('work_route_scan',{p_env:tag}));
      const result:WorkEdgeResult={dryRun:!apply,actions:[],skipped:[],stopped:null};
      if(rows.length===0)return result;
      let failed=false;
      for(const row of rows) {
        if(result.stopped)break;
        if(row.environment!==tag)continue;
        let fence:string|null=null;
        try {
          let c:z.infer<typeof workRowSchema>=row, deadline=Infinity;
          if(apply) {
            const claim=await rpc('work_route_claim',{p_device:row.device,p_env:tag});
            if(claim===null) { result.skipped.push({device:row.device,reason:'busy'}); continue; }
            const claimed=workClaimSchema.parse(claim); c=claimed; fence=claimed.fence; deadline=Date.now()+WORK_MAC_BUDGET_MS;
          }
          // Still the holder? Renews the lease (false for a lapsed lease, a changed fence or a route no longer prepared) and enforces the per-Mac budget. A dry run holds nothing.
          const own=async()=>{
            if(!apply)return;
            if(Date.now()>deadline)throw new LostClaim('budget_exceeded');
            if(!await lease(c.device,fence!,false))throw new LostClaim('lease_lost');
          };
          const read=async<T,>(fn:()=>Promise<T>):Promise<T>=>{ const value=await fn(); await own(); return value; };
          const write=async<T,>(fn:()=>Promise<T>):Promise<T>=>{ await own(); return fn(); };
          const mark=async(state:'none'|'dirty')=>{ if(!await edgeMark(c.device,fence!,state))throw new LostClaim('lease_lost'); };
          // The SQL settings and the Shell's hostname environment must agree; a mismatch would hand out a name this provisioner did not make.
          if(c.host!==workHost(c)) { result.skipped.push({device:c.device,reason:'host_mismatch'}); failed=true; continue; }
          // Create only what the SQL says qualifies AND this Shell is allowed to create AND whose socket path is the gate's exact shape (a second check: SQL and Shell
          // must agree). A qualifying Mac that may not be created for (Work Access not READY, no audience tag) is withdrawn like one that no longer qualifies.
          let wanted=c.qualifies && create, refused=false;
          if(wanted && (!c.socket_path || !workSocketValid(c.socket_path))) { result.skipped.push({device:c.device,reason:'socket_invalid'}); failed=true; wanted=false; refused=true; }
          // This Mac's Work name only, read AFTER the claim (a list taken before it could miss a record a previous holder just made), by exact name.
          const readRecords=()=>read(async()=>(await cf.list(cf.dns+'?type=CNAME&name='+encodeURIComponent(c.host))).filter(o=>o.name===c.host));
          if(wanted) {
            if(c.audience_tag!==null && c.audience_tag!==workAudience) { result.skipped.push({device:c.device,reason:'audience_conflict'}); failed=true; continue; }
            const rule=workIngressRule(c.host,c.socket_path!);
            const records=await readRecords();
            const current=await read(()=>readIngress(c.tunnel_id));
            const body={type:'CNAME',name:c.host,content:c.tunnel_id+'.cfargotunnel.com',proxied:true,ttl:1,comment:workComment(c.device)};
            const record=records[0];
            if(records.length>1 || (record && record.comment!==body.comment)) { result.skipped.push({device:c.device,reason:'dns_conflict'}); failed=true; continue; }
            // Durable intent BEFORE the first external write, and unconditionally (not "if the snapshot was clean"): this fenced call is also what proves this holder still owns the
            // Mac. From here the Mac stays in the scan until its Work resources are confirmed gone, so a half-made edge (ingress and DNS written, the tag failed, the key rotated
            // meanwhile) is still found and withdrawn.
            if(apply)await mark('dirty');
            if(!ingressHas(current.ingress,c.host,rule)) {
              result.actions.push({kind:'work-ingress',id:c.device});
              if(apply)await write(()=>cf.call('PUT',`${cf.tunnels}/${c.tunnel_id}/configurations`,{config:{...current.config,ingress:mergeIngress(current.ingress,c.host,rule)}}));
            }
            if(!record) {
              result.actions.push({kind:'work-dns',id:c.device});
              if(apply)await write(async()=>objectId(await cf.call('POST',cf.dns,body),false));
            } else if(record.content!==body.content) {
              result.actions.push({kind:'work-dns',id:record.id});
              if(apply)await write(()=>cf.call('PUT',`${cf.dns}/${record.id}`,body));
            }
            if(c.audience_tag===null) {
              result.actions.push({kind:'work-tag',id:c.device});
              if(apply)await write(()=>rpc('work_route_provision',{p_device:c.device,p_audience_tag:workAudience}));
            }
          } else {
            // The Mac does not qualify (key rotation, bad path, device change) or this Shell may not create (Work Access not READY): withdraw its Work hostname and rule,
            // whatever is installed. The tag stays (write-once); the facts are already null. Only records carrying this Mac's own comment are touched.
            for(const r of (await readRecords()).filter(o=>o.comment===workComment(c.device))) {
              result.actions.push({kind:'work-dns-remove',id:r.id});
              if(apply)await write(()=>cf.call('DELETE',`${cf.dns}/${r.id}`));
            }
            const current=await read(()=>readIngress(c.tunnel_id));
            if(!ingressHas(current.ingress,c.host,null)) {
              result.actions.push({kind:'work-ingress-remove',id:c.device});
              if(apply)await write(()=>cf.call('PUT',`${cf.tunnels}/${c.tunnel_id}/configurations`,{config:{...current.config,ingress:mergeIngress(current.ingress,c.host,null)}}));
            }
            // Both are gone (every write above succeeded, or there was nothing to remove): the Mac no longer needs to stay in the scan. A socket path the Shell refused
            // keeps the run failed, and its mark stays so the next run checks again.
            if(apply && c.edge_state==='dirty' && !refused)await mark('none');
          }
        } catch(error) {
          if(error instanceof LostClaim) {
            // Someone else owns the Mac now (or this pass ran out of time): nothing more is written for it. A lost lease is another worker's turn, not a fault; a spent
            // budget is retried whole on the next run.
            result.skipped.push({device:row.device,reason:error.reason});
            if(error.reason==='budget_exceeded')failed=true;
          } else {
            failed=true;
            if(error instanceof CfFailure && (error.rateLimited || error.quota)) {
              result.stopped=error.quota?'quota':'rate_limited';
              // The shared operator alert of the Mac route (0513), once per hour; it needs the claim's fence.
              if(error.quota && fence) { try { await rpc('mac_route_step',{p_device:row.device,p_fence:fence,p_action:'quota',p_id:null}); } catch { /* the next run alerts again */ } }
            }
            result.skipped.push({device:row.device,reason:error instanceof CfFailure?'cloudflare_unavailable':'unavailable'});
          }
        } finally {
          if(apply && fence) { try { await lease(row.device,fence,true); } catch { /* the lease lapses in five minutes */ } }
        }
      }
      if(failed)throw Object.assign(new CloudAuthorityError(503,result.stopped==='quota'?'mac_route_capacity':'mac_route_unavailable'),{result});
      return result;
    },
    async sweep(apply=false) {
      requireTag('sweep.environment');
      const scan=()=>diagnose('sweep.scan',async()=>z.array(rowSchema).parse(await rpc('mac_route_scan',{})));
      const rows=await scan();
      const due=rows.filter(r=>r.environment===tag && !['prepared','deleted'].includes(r.state) && Date.parse(r.lease_until)<=Date.now());
      const actions:{kind:string;id:string}[]=due.map(r=>({kind:'journal',id:r.device}));
      let failed=false;
      if(apply) for(const r of due) {
        try {
          const claim=await diagnose('sweep.claim',async()=>{
            const answer=await rpc('mac_route_cleanup_claim',{p_device:r.device,p_env:tag});
            if(answer===null)return null;
            const row=rowSchema.parse(answer);
            if(row.environment!==tag)throw new CloudAuthorityError(503,'mac_route_unavailable');
            return row;
          });
          if(claim)await cleanup(claim);
        } catch { failed=true; }
      }
      // Creation always follows its durable intent; names include the random label.
      // Re-read after inventory so newly admitted work is protected from orphan deletion.
      const tunnels=await diagnose('sweep.list_tunnels',()=>cf.list(tunnelList));
      const dns=await diagnose('sweep.list_dns',()=>cf.list(cnameList));
      const live=(await scan()).filter(r=>r.state!=='deleted');
      const ownedName=new RegExp('^atum-mac-'+tag+'-[a-f0-9]{32}-[a-f0-9-]{36}$');
      const ownedComment=new RegExp('^atum-mac-'+tag+'-[a-f0-9-]{36}$');
      const old=(date:string|undefined)=>!!date && Number.isFinite(Date.parse(date)) && Date.parse(date)<=Date.now()-600000;
      const orphanTunnels=tunnels.filter(o=>ownedName.test(o.name) && old(o.created_at) && !live.some(r=>routeName(r)===o.name));
      const ownedWorkComment=new RegExp('^atum-work-'+tag+'-[a-f0-9-]{36}$');
      const orphanDns=dns.filter(o=>o.name.endsWith(suffix) && /^[a-f0-9-]{36}[.]cfargotunnel[.]com$/.test(o.content??'') && old(o.created_on) && (
        (o.name.startsWith(hostPrefix) && /^[a-f0-9]{32}$/.test(o.name.slice(hostPrefix.length,-suffix.length)) && ownedComment.test(o.comment??'') && !live.some(r=>host(r)===o.name))
        || (o.name.startsWith(workHostPrefix) && /^[a-f0-9]{32}$/.test(o.name.slice(workHostPrefix.length,-suffix.length)) && ownedWorkComment.test(o.comment??'') && !live.some(r=>workHost(r)===o.name))));
      // Rotate/disconnect first, then DNS, then tunnel. Keep failed resources for the next sweep.
      for(const tunnel of orphanTunnels) {
        actions.push({kind:'tunnel',id:tunnel.id});
        const records=orphanDns.filter(o=>o.content===tunnel.id+'.cfargotunnel.com');
        records.forEach(o=>actions.push({kind:'dns',id:o.id}));
        if(apply)try {
          await disconnect(tunnel.id);
          for(const record of records)await cf.call('DELETE',`${cf.dns}/${record.id}`);
          await deleteTunnel(tunnel.id);
        } catch(error) { reportMacRouteFailure('sweep.orphan_tunnel',error); failed=true; }
      }
      for(const record of orphanDns.filter(o=>!tunnels.some(t=>o.content===t.id+'.cfargotunnel.com'))) {
        actions.push({kind:'dns',id:record.id});
        if(apply)try { await cf.call('DELETE',`${cf.dns}/${record.id}`); } catch(error) { reportMacRouteFailure('sweep.orphan_dns',error); failed=true; }
      }
      if(failed)throw new CloudAuthorityError(503,'mac_route_unavailable');
      return {dryRun:!apply,actions};
    }
  };
}
