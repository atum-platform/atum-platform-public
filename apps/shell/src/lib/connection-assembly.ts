import {videoGenerationConsentRoutes} from './video-generation-consent.ts';
import {trainingConfirmationRoutes} from './training-confirmation.ts';
import { chatGptCarry } from './chatgpt-carry.ts';
import {trustedAgentControlResolver, agentControlBucket, AGENT_CONTROL_LIMIT, AGENT_CONTROL_WINDOW_SECONDS} from './host-agent-control.ts';
import {trustedDeskResolver} from './host-desk.ts';
import {createHash} from 'node:crypto';
import { BoundaryError, registerConnectionServices, type AgentLearningTarget, type ConnectionServices, type SupervisorAuthority } from './connection-device-flow.ts';
import { authenticateSupervisor, type SupervisorEnrollment, type RuntimeMintBinding } from './connection-mint.ts';
import { durableConnectionReceipts, serializedOAuthRpc, connectionStatus, type ConnectionRpc } from './connection-receipts.ts';
import type { ComputerAuthority } from './account-oauth.ts';
import { configuredConnectionTransports, connectionTransportConfig } from './connection-transport.ts';
import { openProviderKey, providerCustody } from './provider-connection-custody.ts';

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
let activeTransports: ReturnType<typeof configuredConnectionTransports> | undefined;

/** Physical supervisor operations must be supplied by its trusted composition root. G12 DB Stop
 * alone cannot prove process exit, and G14's operation journal cannot be inferred from SQL queues. */
export interface ConnectionControl {
  enrollments(): Promise<readonly SupervisorEnrollment[]>;
  drainAccount: ConnectionServices['drainAccount'];
  resumeAccount: ConnectionServices['resumeAccount'];
  resolveStop: ConnectionServices['resolveStop'];
  runtime?(owner:string,agent:string):Promise<unknown>;
  primaryRuntime?(owner:string):Promise<unknown>;
}
/** This is the single registration seam. Validate every required configuration before installing
 * any service. No provider network or DB mutation occurs while assembling. */
export function registerConfiguredConnectionServices(rpc: ConnectionRpc, control: ConnectionControl,
  env: Record<string,string|undefined> = process.env,
  authenticateOwnerBearer?: (request: Request) => Promise<string>,
  transports = configuredConnectionTransports(connectionTransportConfig(env))): void {
  const custody = providerCustody(env);
  if (!custody || !control || !['enrollments','drainAccount','resumeAccount','resolveStop']
    .every(name=>typeof control[name as keyof ConnectionControl] === 'function')) throw new BoundaryError(503);
  const credentials = new WeakMap<SupervisorAuthority,string>();
  const hostProofs=new WeakMap<SupervisorAuthority,string>();
  const checkBinding=async(host:SupervisorEnrollment,body:Record<string,unknown>):Promise<RuntimeMintBinding>=>{
    const rows=await rpc('agent_runtime_host_snapshot',{p_computer:host.computer,p_incarnation:host.incarnation,p_digest:host.digest});
    if (!Array.isArray(rows)) throw new BoundaryError(503);
    const row=rows.find(row=>row && Object.entries(body).every(([key,value])=>row[key]===value));
    if (!row || !host.owners.includes(row.owner) || row.computer!==host.computer || row.incarnation!==host.incarnation
      || row.audience!=='owner' || row.runtime!=='hermes' || !['running','draining'].includes(row.desired)
      || !['active','moving'].includes(row.state)) throw new BoundaryError(403);
    return row as RuntimeMintBinding;
  };
  const authenticate = authenticateSupervisor({enrollments:()=>control.enrollments(),checkRuntime:transports.checkRuntime,checkBinding});
  const authorizeRuntime = async (authority: SupervisorAuthority) => {
    const credential = credentials.get(authority);
    let current: RuntimeMintBinding;
    if (credential) {
      current = await transports.checkRuntime(credential);
    } else {
      const proof = hostProofs.get(authority);
      if (!proof) return false;
      const host = (await control.enrollments()).find(
        h => h.computer === authority.computer && h.incarnation === authority.incarnation
          && h.digest === proof && h.owners.includes(authority.owner),
      );
      if (!host) return false;
      current = await checkBinding(host, {
        owner: authority.owner, agent: authority.agent, computer: authority.computer,
        incarnation: authority.incarnation, generation: authority.generation,
      });
    }
    return current.owner === authority.owner && current.agent === authority.agent
      && current.computer === authority.computer && current.incarnation === authority.incarnation
      && current.generation === authority.generation && current.audience === authority.audience;
  };
  const primaryRuntime = control.primaryRuntime ?? ((owner: string) => rpc('owner_mcp_primary_assistant', { p_owner: owner }));
  const providerPost = (path: string, body: BodyInit, signal: AbortSignal, contentType: string) =>
    fetch(`https://auth.openai.com${path}`,{method:'POST',body,signal,redirect:'error',
      headers:{'content-type':contentType}});
  const services: ConnectionServices = {
    ...(authenticateOwnerBearer ? {authenticateOwnerBearer} : {}),
    oauth:{rpc:serializedOAuthRpc(rpc),custody,
      authorizeComputer: authorizeRuntime as (authority: ComputerAuthority) => Promise<boolean>,
      tokenEndpoint:(body,signal)=>providerPost('/oauth/token',body,signal,'application/x-www-form-urlencoded')},
    async borrowOpenRouterFree(owner, agent) {
      const value = await rpc('provider_openrouter_free_borrow', {p_owner: owner, p_agent: agent});
      if (!value || typeof value !== 'object') throw new BoundaryError(503);
      const row = value as Record<string, unknown>;
      if (row.state === 'disconnected') return {state: 'disconnected'};
      if (typeof row.sealed !== 'string') throw new BoundaryError(503);
      return {api_key: openProviderKey(row.sealed, custody, 'openrouter_free', owner)};
    },
    async borrowOpenCode(owner) {
      const value=await rpc('provider_opencode_borrow',{p_owner:owner});
      if(!value || typeof value!=='object') throw new BoundaryError(503);
      const row=value as Record<string,unknown>;
      if(row.state==='disconnected') return {state:'disconnected'};
      if(typeof row.sealed!=='string' || !Number.isSafeInteger(row.revision) || Number(row.revision)<1) throw new BoundaryError(503);
      return {api_key:openProviderKey(row.sealed,custody,'opencode_go',owner),revision:Number(row.revision)};
    },
    carry:chatGptCarry({rpc,custody,validate:async(token,signal)=>{
      const claims=JSON.parse(Buffer.from(token.split('.')[1] ?? '', 'base64url').toString());
      const account=claims['https://api.openai.com/auth']?.chatgpt_account_id;
      if(typeof account !== 'string' || !account || /[\r\n]/.test(account)) return false;
      const response=await fetch('https://chatgpt.com/backend-api/codex/models?client_version=99.0.0',{
        headers:{authorization:`Bearer ${token}`,'ChatGPT-Account-ID':account},signal,redirect:'error'});
      await response.body?.cancel();
      return response.ok;
    }}),
    receipts:durableConnectionReceipts(rpc,custody),
    async authenticateSupervisor(request) {
      const authority = await authenticate(request);
      const runtime=request.headers.get('x-atum-runtime-credential');
      if (runtime) credentials.set(authority,runtime);
      else hostProofs.set(authority,createHash('sha256').update(request.headers.get('authorization')!.slice(7)).digest('hex'));
      return authority;
    },
    authorizeRuntime,
    authorizeOwner:async owner=>(await control.enrollments()).some(host=>host.owners.includes(owner)),
    async deviceInterval(owner,hash,interval) {
      const result = await rpc('shell_connection_poll',{p_owner:owner,p_hash:hash,p_interval:interval ?? null});
      if (typeof result !== 'boolean') throw new BoundaryError(503);
      return result;
    },
    devicePost(step,body,signal) {
      if (step === 'exchange') return providerPost('/oauth/token',new URLSearchParams(body),signal,'application/x-www-form-urlencoded');
      return providerPost(step === 'usercode' ? '/api/accounts/deviceauth/usercode' : '/api/accounts/deviceauth/token',
        JSON.stringify(body),signal,'application/json');
    },
    drainAccount:(owner,requestId)=>control.drainAccount(owner,requestId),
    resumeAccount:(owner,requestId)=>control.resumeAccount(owner,requestId),
    resolveStop:(owner,input)=>control.resolveStop(owner,input),
    async stop(target) {
      if (env.ATUM_AUDIENCE_SCOPES_ENABLED === "true" && !("source" in target)
        && /^![^\s]{1,1023}$/.test(target.room_id) && /^\$[^\s]{1,1023}$/.test(target.source_event_id)) {
        // Persist the already-verified Matrix turn stop before forwarding the
        // interruption. S1a approval checks this authority under the same lock.
        await rpc("cloud_stop_turn", { p_owner: target.owner, p_agent: target.agent,
          p_room: target.room_id, p_event: target.source_event_id });
      }
      return transports.stop(target);
    },
    resolveAgentControl:trustedAgentControlResolver(control.runtime ?? (async()=>null),()=>control.enrollments()),
    agentControl:transports.agentControl,
    async resolvePrimaryAgentLearning(owner, input, requestId): Promise<AgentLearningTarget | null> {
      const raw = await primaryRuntime(owner);
      if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
      const row = raw as Record<string, unknown>;
      if (
        row.owner !== owner
        || typeof row.agent !== 'string' || !uuid.test(row.agent)
        || row.runtime !== 'hermes'
        || row.audience !== 'owner'
        || !Number.isSafeInteger(row.generation) || (row.generation as number) < 0
        || row.state !== 'active'
        || row.desired !== 'running'
        || typeof row.computer !== 'string' || !row.computer
        || typeof row.incarnation !== 'string' || !row.incarnation
      ) {
        return null;
      }
      const enrollments = await control.enrollments();
      if (!enrollments.some(
        (host) => host.computer === row.computer
          && host.incarnation === row.incarnation
          && host.owners.includes(owner),
      )) {
        return null;
      }
      return {
        owner,
        agent: row.agent,
        tool: input.tool,
        arguments: input.arguments,
        requestId,
        computer: row.computer,
        incarnation: row.incarnation,
        generation: row.generation as number,
      };
    },
    agentLearning:transports.agentLearning,
    resolveDesk:trustedDeskResolver(control.runtime ?? (async()=>null),()=>control.enrollments()),
    desk:transports.desk,
    async admitDesk(owner,input){
      // Refresh, focus, and the read after a successful write can occur seconds apart.
      if (input.read === 'schedule' && input.summary) {
        const rows = await rpc('check_rate_limit', { bucket_key: `host-desk-schedule:${owner}:${input.agent}`,
          limit_count: 12, window_seconds: 10 });
        const verdict = (Array.isArray(rows) ? rows[0] : rows) as { allowed?: unknown } | null;
        if (typeof verdict?.allowed !== 'boolean') throw new BoundaryError(503);
        return verdict.allowed;
      }
      const allowed=await rpc('host_desk_read_admit',{p_owner:owner,p_agent:input.agent,p_read:input.read});
      if(typeof allowed!=='boolean') throw new BoundaryError(503);
      return allowed;
    },
    /** Same atum.rate_limits store, own bucket: a panel read never spends a switch's budget.
     *  The 0471 read cooldown stays untouched (0472 pins its exact body), so this uses the older
     *  generic fixed-window counter the store already exposes to service_role. */
    async admitAgentControl(owner,input){
      const rows=await rpc('check_rate_limit',{bucket_key:agentControlBucket(owner,input),
        limit_count:AGENT_CONTROL_LIMIT,window_seconds:AGENT_CONTROL_WINDOW_SECONDS});
      const verdict=(Array.isArray(rows)?rows[0]:rows) as {allowed?:unknown}|null|undefined;
      if(!verdict || typeof verdict.allowed!=='boolean') throw new BoundaryError(503);
      return verdict.allowed;
    },
    async status(owner) { return connectionStatus(await rpc('shell_connection_status',{p_owner:owner})); },
    async claimMint(authority,requestId) {
      const result = await rpc('shell_connection_mint_claim',{p_owner:authority.owner,p_agent:authority.agent,
        p_computer:authority.computer,p_incarnation:authority.incarnation,p_generation:authority.generation,p_request:requestId});
      if (typeof result !== 'boolean') throw new BoundaryError(503);
      return result;
    },
  };
  services.videoGenerationConsent = videoGenerationConsentRoutes(services,rpc);
  services.trainingConfirmation = trainingConfirmationRoutes(services,rpc);
  registerConnectionServices(services);
  if (activeTransports !== transports) activeTransports?.destroy();
  activeTransports = transports;
}
