import { atumFreePilot } from "./provider-connections.ts";
import { accountOAuthHttp } from './account-oauth-http.ts';
import type { BorrowedToken } from './account-oauth.ts';
import { BoundaryError, boundedBody, checkRequest, failure, reply, requestKey,
  objectBody, type ConnectionServices } from './connection-device-flow.ts';

/** The admission both mint routes share: the supervisor's own credential, a body that is exactly its binding, a current runtime and one claim
 * per request key. Nothing here touches a provider credential. */
async function admitMint(services: ConnectionServices, request: Request) {
  checkRequest(request);
  const authority = await services.authenticateSupervisor(request);
  const raw=await boundedBody(request);
  if (raw) {
    let body:Record<string,unknown>;
    try { body=JSON.parse(raw); } catch { throw new BoundaryError(400); }
    if (!body || Object.keys(body).sort().join(',')!=='agent,computer,generation,incarnation,owner') throw new BoundaryError(400);
    if (Object.entries(body).some(([key,value])=>authority[key as keyof typeof authority]!==value)) throw new BoundaryError(403);
  }
  if (authority.audience !== 'owner' || !await services.authorizeRuntime(authority)) throw new BoundaryError(403);
  const key = requestKey(request);
  if (!await services.claimMint(authority,key)) throw new BoundaryError(409);
  return authority;
}

/** G13 remains the sole refresh/custody implementation. The supervisor writer is invoked only
 * after a second current-runtime check and receives exactly the native BorrowedToken shape. */
export function createMintRoute(services: ConnectionServices) {
  return async (request: Request): Promise<Response> => {
    try {
      const authority = await admitMint(services, request);
      const sameAuthorizer = services.oauth.authorizeComputer === services.authorizeRuntime;
      let oauthDenied = false;
      const seam = accountOAuthHttp({...services.oauth,
        authorizeComputer: async () => {
          const ok = sameAuthorizer
            ? await services.authorizeRuntime(authority)
            : (await services.authorizeRuntime(authority) && await services.oauth.authorizeComputer(authority));
          if (!ok) oauthDenied = true;
          return ok;
        },
        authenticateOwner:async()=>{throw new BoundaryError(401);},
        authenticateComputer:async()=>authority});
      const response = await seam(new Request(request.url,{method:'POST'}),'mint');
      if (oauthDenied) throw new BoundaryError(403);
      if (!response.ok) {
        if (!await services.authorizeRuntime(authority)) throw new BoundaryError(403);
        throw new BoundaryError(503);
      }
      const result = await response.json();
      // Only a returned token guarantees OAuth checked the runtime after its last I/O.
      // A distinct computer authorizer also does I/O after our runtime check.
      if ((!sameAuthorizer || !('access_token' in result)) && !await services.authorizeRuntime(authority)) {
        throw new BoundaryError(403);
      }
      const opencode = services.borrowOpenCode ? await services.borrowOpenCode(authority.owner).catch(()=>({state:'unavailable'})) : undefined;
      if (services.borrowOpenCode) {
        if (!await services.authorizeRuntime(authority)) throw new BoundaryError(403);
      }
      const extra = opencode ? {opencode_go:opencode} : {};
      if ('access_token' in result) {
        const token: BorrowedToken = {connection_id:result.connection_id,revision:result.revision,
          access_token:result.access_token,expires_at_ms:result.expires_at_ms,lifetime_seconds:result.lifetime_seconds};
        // Pull response only. Supervisor writes locally after its own epoch check.
        return reply({...token,...extra});
      }
      return reply({state:result.state,...extra});
    } catch (error) { return failure(error); }
  };
}

/**
 * The OpenCode-only mint (plan 2026-11-21-self-work §12; the un-carry lane's contract): the same admission as the mint above, then the account's
 * OpenCode result and nothing else. It never calls `accountOAuth.mint`, never reads a Codex row and has no code path that returns a ChatGPT
 * credential: the answer is `{"state":"disconnected"}` for the Codex half, always, plus `opencode_go` when the Shell can borrow it. An
 * outage of the borrow is `{"state":"unavailable"}` inside `opencode_go`, never an error, so the app keeps its other services and retries.
 */
export function createOpenCodeMintRoute(services: ConnectionServices) {
  return async (request: Request): Promise<Response> => {
    try {
      const authority = await admitMint(services, request);
      const opencode = services.borrowOpenCode ? await services.borrowOpenCode(authority.owner).catch(()=>({state:'unavailable'})) : undefined;
      if (!await services.authorizeRuntime(authority)) throw new BoundaryError(403);
      return reply({state:'disconnected',...(opencode ? {opencode_go:opencode} : {})});
    } catch (error) { return failure(error); }
  };
}

export function createOpenRouterFreeMintRoute(services: ConnectionServices) {
  return async (request: Request): Promise<Response> => {
    try {
      const authority = await admitMint(services, request);
      if (!atumFreePilot(authority.owner)) return reply({state:'disconnected'});
      if (!services.borrowOpenRouterFree) throw new BoundaryError(503);
      const result = await services.borrowOpenRouterFree(authority.owner, authority.agent);
      if (!await services.authorizeRuntime(authority)) throw new BoundaryError(403);
      return reply(result);
    } catch (error) { return failure(error); }
  };
}

export interface SupervisorEnrollment {
  computer: string;
  incarnation: string;
  digest: string;
  owners: readonly string[];
}
export interface RuntimeMintBinding {
  owner: string;
  agent: string;
  computer: string;
  incarnation: string;
  generation: number;
  audience: string;
  desired: string;
  runtime: string;
  state: string;
}
/** Match W3's enrollment authentication before reading runtime authority. Runtime check must call
 * W3 credential/check with exact version validation, never decode bearer claims locally. */
export function authenticateSupervisor(deps: {
  enrollments(): Promise<readonly SupervisorEnrollment[]>;
  checkRuntime(credential: string): Promise<RuntimeMintBinding>;
  checkBinding?(host: SupervisorEnrollment, body: Record<string,unknown>): Promise<RuntimeMintBinding>;
}) {
  return async (request: Request) => {
    checkRequest(request);
    const authorization = request.headers.get('authorization') ?? '';
    const runtimeCredential = request.headers.get('x-atum-runtime-credential');
    if (!/^Bearer [A-Za-z0-9_-]{1,8192}$/.test(authorization)
      || (runtimeCredential !== null && !/^[A-Za-z0-9_-]{1,8192}$/.test(runtimeCredential))) throw new BoundaryError(401);
    const {createHash,timingSafeEqual} = await import('node:crypto');
    const digest = createHash('sha256').update(authorization.slice(7)).digest();
    const computer = request.headers.get('x-atum-computer');
    const incarnation = request.headers.get('x-atum-incarnation');
    const enrollment = (await deps.enrollments()).find(entry => entry.computer === computer
      && entry.incarnation === incarnation && /^[a-f0-9]{64}$/.test(entry.digest)
      && timingSafeEqual(digest,Buffer.from(entry.digest,'hex')));
    if (!enrollment) throw new BoundaryError(403);
    let binding: RuntimeMintBinding;
    if (runtimeCredential) binding=await deps.checkRuntime(runtimeCredential);
    else {
      if (!deps.checkBinding) throw new BoundaryError(401);
      const body=await objectBody(request.clone());
      if (Object.keys(body).sort().join(',')!=='agent,computer,generation,incarnation,owner') throw new BoundaryError(400);
      binding=await deps.checkBinding(enrollment,body);
      if (Object.entries(body).some(([key,value])=>binding[key as keyof RuntimeMintBinding]!==value)) throw new BoundaryError(403);
    }
    if (!enrollment.owners.includes(binding.owner) || binding.computer !== computer
      || binding.incarnation !== incarnation || binding.audience !== 'owner'
      || !Number.isSafeInteger(binding.generation) || binding.generation < 0
      || !['running','draining'].includes(binding.desired) || binding.runtime !== 'hermes'
      || !['active','moving'].includes(binding.state)) throw new BoundaryError(403);
    return {owner:binding.owner,agent:binding.agent,computer:binding.computer,
      incarnation:binding.incarnation,generation:binding.generation,audience:binding.audience};
  };
}
