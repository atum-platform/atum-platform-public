import "server-only";

import {companyHostErasureVerifier} from './company-host-erasure.ts';
import {randomUUID} from "node:crypto";
import {AwsHomeErasureStorage,companyPrivateCosErasureWorker,type HomeErasureAuthority,
  type NativeErasureWitnessVerifier} from "./company-private-cos-erasure-worker.ts";
import {createServiceRoleClient} from "./supabase/service.ts";

export function createCompanyPrivateCosErasureAuthority(rpc:(name:string,args:Record<string,unknown>)=>Promise<any>):HomeErasureAuthority{
  return {
    claim:async workerId=>{const value=await rpc('company_private_cos_erasure_claim',{p_worker:workerId,p_limit:1});
      if(value?.schemaVersion!==1||!Array.isArray(value.items)||value.items.some((i:any)=>typeof i.nativeRequired!=='boolean'))
        throw Error('home_erasure_claim_invalid');return value.items},
    refresh:async item=>{const value=await rpc('company_private_cos_erasure_refresh',{p_erasure:item.erasureId});
      if(typeof value?.nativeRequired!=='boolean'||!Object.hasOwn(value,'nativeInventory'))throw Error('home_erasure_inventory_unavailable');
      return {...item,...value}},
    progress:async(workerId,input)=>{const value=await rpc('company_private_cos_erasure_worker',{p_worker:workerId,p_input:input});
      if(!value||value._error||input.operation==='complete'&&value.state!=='verified_complete'||
        input.operation==='native_inventory'&&value.nativeVerified!==input.report.verified)
        throw Error('home_erasure_progress_refused')}
  };
}

// D1 injects the enrolled-host verifier after authenticated transport assembly.
// No verifier is synthesized from worker identity or the witness's complete bit.
export function runCompanyPrivateCosErasureSweep(options:{nativeWitnessVerifier?:NativeErasureWitnessVerifier}={}){
  const service=createServiceRoleClient(),region=(process.env.AWS_REGION??'').trim(),
    bucket=(process.env.ATUM_AGENT_HOMES_BUCKET??'').trim(),roleArn=(process.env.ATUM_HOME_ERASER_ROLE_ARN??'').trim(),
    stateVolumeId=(process.env.ATUM_EXECUTOR_STATE_VOLUME_ID??'').trim(),
    snapshotPolicyId=(process.env.ATUM_EXECUTOR_SNAPSHOT_POLICY_ID??'').trim(),
    snapshotTag=(process.env.ATUM_EXECUTOR_SNAPSHOT_TAG??'').trim(),
    backupBucket=(process.env.ATUM_NATIVE_BACKUPS_BUCKET??'').trim(),
    accessKeyId=(process.env.AWS_ACCESS_KEY_ID??'').trim(),secretAccessKey=(process.env.AWS_SECRET_ACCESS_KEY??'').trim(),
    sessionToken=(process.env.AWS_SESSION_TOKEN??'').trim();
  if(!service||!region||!bucket||!roleArn||!stateVolumeId||
    !snapshotPolicyId||!snapshotTag||!accessKeyId||!secretAccessKey)throw Error('home_erasure_not_configured');
  const rpc=async(name:string,args:Record<string,unknown>)=>{const {data,error}=await service.schema('atum').rpc(name,args);
    if(error)throw Error('home_erasure_store_unavailable');return data};
  const authority=createCompanyPrivateCosErasureAuthority(rpc);
  const storage=new AwsHomeErasureStorage({region,bucket,roleArn,stateVolumeId,
    snapshotPolicyId,snapshotTag,backupBucket,
    issuer:{accessKeyId,secretAccessKey,...(sessionToken?{sessionToken}:{})},fetchImpl:fetch});
  return companyPrivateCosErasureWorker({authority,storage,nativeWitnessVerifier:options.nativeWitnessVerifier??companyHostErasureVerifier(rpc),workerId:randomUUID()});
}
