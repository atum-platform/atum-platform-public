/** Owner-authorized one-time Mac carry-over. No refresh exchange, credential logging or echo. */
import { oauthTokens } from './account-oauth.ts';
import { sealProviderKey, type ProviderCustody } from './provider-connection-custody.ts';
import { BoundaryError, accountChange, checkRequest, objectBody, ownerSession, reply, failure,
  type ConnectionServices } from './connection-device-flow.ts';

export function chatGptCarry(deps: {
  rpc(name:string,input:Record<string,unknown>):Promise<unknown>;
  custody:ProviderCustody;
  validate(token:string,signal:AbortSignal):Promise<boolean>;
  now?:()=>number;
}) {
  const status=(owner:string)=>deps.rpc('chatgpt_carry_status',{p_owner:owner});
  return {status,
    /** One idempotent call (atum.chatgpt_uncarry): fences the old writers, persists the Atum model selection, revokes the carried row by
     * compare-and-set under the refresh fence and marks the account `work`. Answers work, busy or conflict; it never creates a login. */
    async uncarry(owner:string,input:Record<string,unknown>) {
      const result=await deps.rpc('chatgpt_uncarry',{p_owner:owner,p_input:input});
      const state=(result as {state?:unknown}|null)?.state;
      if(state!=='work'&&state!=='retiring'&&state!=='busy'&&state!=='conflict') throw new BoundaryError(503);
      return {state};
    },
    async import(owner:string,value:unknown) {
    const current=await status(owner);
    if(current !== 'pending') return {state:current};
    const tokens=oauthTokens(value,(deps.now ?? Date.now)());
    let valid:boolean;
    try {valid=await deps.validate(tokens.access_token,AbortSignal.timeout(20_000));}
    catch {return {state:'not_imported'};} // No custody mutation began: Mac may safely resume.
    if(!valid) throw new BoundaryError(403);
    const sealed=sealProviderKey(JSON.stringify(tokens),deps.custody,'openai_codex',owner);
    const state=await deps.rpc('chatgpt_carry_commit',{p_owner:owner,p_sealed:sealed,
      p_key_version:deps.custody.keyVersion,p_expiry:new Date(tokens.expires_at_ms).toISOString(),
      p_lifetime:tokens.lifetime_seconds});
    return {state};
  }};
}

export function createCarryRoute(services:ConnectionServices) {
  return async(request:Request):Promise<Response>=>{
    try {
      const owner=await ownerSession(request,services,{ownerBearer:true});
      checkRequest(request);
      if(!await services.authorizeOwner(owner)) throw new BoundaryError(403);
      if(!services.carry) throw new BoundaryError(503);
      const body=await objectBody(request);
      if(Object.keys(body).length===0) return reply({state:await services.carry.status(owner)});
      if(Object.keys(body).some(key=>!['access_token','refresh_token'].includes(key))) throw new BoundaryError(400);
      return reply(await services.carry.import(owner,body));
    } catch(error) {return failure(error);}
  };
}

/**
 * POST /api/connections/openai-codex/uncarry (the owner's bearer, like the carry route). Order, per account: (1) the platform FENCES the old
 * writers (login, carry, mint, refresh), (2) the controller's existing durable drain stops the owner's runtimes (resumed in `finally`, even when
 * the platform answers busy), (3) the platform persists the Atum model selection and revokes the cloud copy. Body: {} or
 * {"expectedConnectionId": uuid}. Reply: {"state":"work"|"busy"|"conflict"}; `busy` and `conflict` change nothing but the fence and are retried
 * by the caller. Idempotent: an account already in `work` answers `work` without a drain.
 */
export function createUncarryRoute(services:ConnectionServices) {
  return async(request:Request):Promise<Response>=>{
    try {
      const owner=await ownerSession(request,services,{ownerBearer:true});
      checkRequest(request);
      if(!await services.authorizeOwner(owner)) throw new BoundaryError(403);
      if(!services.carry?.uncarry) throw new BoundaryError(503);
      const body=await objectBody(request);
      if(Object.keys(body).some(key=>key!=='expectedConnectionId')) throw new BoundaryError(400);
      if('expectedConnectionId' in body && !(typeof body.expectedConnectionId==='string'
        && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(body.expectedConnectionId))) throw new BoundaryError(400);
      const uncarry=services.carry.uncarry.bind(services.carry);
      if(await services.carry.status(owner)==='work') return reply({state:'work'});
      const fenced=await uncarry(owner,{...body,phase:'fence'}) as {state:string};
      if(fenced.state==='conflict'||fenced.state==='work') return reply({state:fenced.state});
      return reply(await accountChange(services,owner,()=>uncarry(owner,{...body,phase:'retire'})));
    } catch(error) {return failure(error);}
  };
}
