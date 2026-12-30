/** Three-call Codex device login adapted from Hermes auth_codex.py (MIT).
 * Polling is one request per call: no long-lived Shell request or in-process custody.
 * An owner-bound sealed 15-minute ticket holds the challenge, using existing envelope custody.
 */
import { openProviderKey, sealProviderKey, type ProviderCustody } from './provider-connection-custody.ts';

const clientId='app_EMoamEEZ73f0CkXaXp7hrann';
export interface DeviceLoginDependencies {
  custody: ProviderCustody;
  post(step:'usercode'|'poll'|'exchange',body:Record<string,string>,signal:AbortSignal):Promise<Response>;
  connect(owner:string,tokens:unknown):Promise<unknown>;
  now?:()=>number;
}
function text(value:unknown):value is string{return typeof value==='string'&&value.length>0&&value.length<2048;}
export function accountOAuthDevice(deps:DeviceLoginDependencies){
  const now=deps.now??Date.now;
  return {
    async start(owner:string){
      const response=await deps.post('usercode',{client_id:clientId},AbortSignal.timeout(30_000));
      if(!response.ok)throw new Error(response.status===429?'retry_later':'login_unavailable');
      const data=await response.json();
      if(!text(data.user_code)||!text(data.device_auth_id))throw new Error('login_unavailable');
      const interval=Math.max(3,Math.min(60,Number(data.interval)||5));
      const ticket=sealProviderKey(JSON.stringify({kind:'device_login',device_auth_id:data.device_auth_id,
        user_code:data.user_code,expires:now()+900000}),deps.custody,'openai_codex_device',owner);
      return {user_code:data.user_code,url:'https://auth.openai.com/codex/device',interval,ticket};
    },
    async poll(owner:string,ticket:string){
      const challenge=JSON.parse(openProviderKey(ticket,deps.custody,'openai_codex_device',owner));
      if(challenge.kind!=='device_login'||!text(challenge.device_auth_id)||!text(challenge.user_code)
        ||typeof challenge.expires!=='number'||challenge.expires<=now())throw new Error('login_expired');
      const response=await deps.post('poll',{device_auth_id:challenge.device_auth_id,user_code:challenge.user_code},AbortSignal.timeout(30_000));
      if([403,404].includes(response.status))return {state:'pending'};
      if(!response.ok)throw new Error(response.status===429?'retry_later':'login_unavailable');
      const code=await response.json();
      if(!text(code.authorization_code)||!text(code.code_verifier))throw new Error('login_unavailable');
      const exchanged=await deps.post('exchange',{grant_type:'authorization_code',code:code.authorization_code,
        redirect_uri:'https://auth.openai.com/deviceauth/callback',client_id:clientId,code_verifier:code.code_verifier},AbortSignal.timeout(30_000));
      if(!exchanged.ok)throw new Error('login_unavailable');
      const connection=await deps.connect(owner,await exchanged.json());
      return {state:'connected',connection_id:connection};
    },
  };
}
