import {readFileSync} from 'node:fs';
import {randomUUID} from 'node:crypto';
import {registerConfiguredConnectionServices} from './connection-assembly.ts';
import {runtimeConnectionEnrollments} from './connection-enrollment.ts';
import {connectionTransportConfig,configuredConnectionTransports} from './connection-transport.ts';
import {trustedStopResolver,type PlatformStopReaders} from './connection-source.ts';
import type {ConnectionRpc} from './connection-receipts.ts';
export const MAX_SYNC_DRAIN_TIMEOUT_MS = 75_000;

interface DrainWait {
 timeoutMs?:number; pollMs?:number; now?:()=>number; sleep?:(ms:number)=>Promise<void>;
}
export async function waitForAccountDrain(control:(action:string,body:unknown,timeoutMs?:number)=>Promise<Record<string,unknown>>,
 owner:string,requestId:string,options:DrainWait={}):Promise<boolean>{
 const timeoutMs=Math.min(options.timeoutMs??MAX_SYNC_DRAIN_TIMEOUT_MS, MAX_SYNC_DRAIN_TIMEOUT_MS),pollMs=options.pollMs??2_000;
 const now=options.now??(()=>performance.now());
 const sleep=options.sleep??(ms=>new Promise(resolve=>setTimeout(resolve,ms)));
 // Reserve the last five seconds of the edge budget for durable timeout
 // reconciliation. The transport otherwise gives that call another 30s.
 const started=now();
 const deadline=started+Math.min(timeoutMs,MAX_SYNC_DRAIN_TIMEOUT_MS-5_000);
 const timedOut=async()=>{
  const remaining=Math.max(1,started+MAX_SYNC_DRAIN_TIMEOUT_MS-now());
  await control('drain/timeout',{owner,requestId},Math.min(5_000,remaining));
  return false;
 };
 let receipt=await control('drain',{owner,requestId},Math.min(30_000,timeoutMs));
 if(now()>=deadline)return timedOut();
 if(receipt.requestId!==requestId) return false;
 while(receipt.state==='pending' && receipt.resume_requested===false){
  const remaining=deadline-now();
  if(remaining<=0)return timedOut();
  await sleep(Math.min(pollMs,remaining));
  if(now()>=deadline)return timedOut();
  receipt=await control('drain/status',{owner,requestId},Math.min(30_000,deadline-now()));
  if(now()>=deadline)return timedOut();
  if(receipt.requestId!==requestId) return false;
 }
 return receipt.state==='drained' && receipt.resume_requested===false;
}
/** Next's Node startup calls this once; all local validation precedes registration. */
export function startConnectionServices(rpc:ConnectionRpc,read:PlatformStopReaders,
 env:Record<string,string|undefined>=process.env, authenticateOwnerBearer?: (request: Request) => Promise<string>):boolean {
 try {
  const enrollments=()=>runtimeConnectionEnrollments(rpc);
  const config=env.ATUM_HOST_BRIDGE_CONFIG?JSON.parse(readFileSync(env.ATUM_HOST_BRIDGE_CONFIG,'utf8')):{};
  const seconds=config.drain_timeout_seconds??900,poll=config.drain_poll_seconds??2;
  if(!Number.isInteger(seconds)||seconds<30||seconds>3600||!Number.isFinite(poll)||poll<0.05||poll>30) return false;
  const transport=configuredConnectionTransports(connectionTransportConfig(env));
  registerConfiguredConnectionServices(rpc,{
   runtime:(owner,agent)=>read.runtime(owner,agent),
   primaryRuntime:(owner)=>read.primaryRuntime ? read.primaryRuntime(owner) : rpc('owner_mcp_primary_assistant',{p_owner:owner}),
   enrollments,resolveStop:trustedStopResolver({...read,
    async runtime(owner,agent){
     const value=await read.runtime(owner,agent) as Record<string,unknown>|null;
     if(!value || !(await enrollments()).some(host=>host.computer===value.computer
       && host.incarnation===value.incarnation && host.owners.includes(owner))) return null;
     return value;
    },
   }),
   async drainAccount(owner,requestId=randomUUID()){
    return waitForAccountDrain(transport.control,owner,requestId,{timeoutMs:Math.min(seconds*1000,MAX_SYNC_DRAIN_TIMEOUT_MS),pollMs:poll*1000});
   },
   async resumeAccount(owner,requestId){
    const result=await transport.control('resume',{owner,requestId});
    return result.requestId===requestId && result.resume_requested===true;
   },

  },env,authenticateOwnerBearer,transport);
  return true;
 } catch {return false;}
}
