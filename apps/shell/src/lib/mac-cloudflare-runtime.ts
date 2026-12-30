import 'server-only';
import type { Rpc } from './matrix-authority';
import { CloudAuthorityError } from './cloud-execution-authority';
import { cloudflare, macProvisioner, reportMacRouteFailure } from './mac-cloudflare';
export function nativeMacConfigured() {
  return !!process.env.ATUM_MAC_ENV && !!process.env.ATUM_MAC_CLOUDFLARE_API_TOKEN
    && !!process.env.ATUM_MAC_CLOUDFLARE_ACCOUNT_ID && !!process.env.ATUM_MAC_CLOUDFLARE_ZONE_ID;
}
export function nativeMacRuntime(rpc:Rpc) {
  const parsed=Number(process.env.ATUM_MAC_ROUTE_MAX);
  const max=Number.isSafeInteger(parsed) && parsed>=1?parsed:150;
  const configured=nativeMacConfigured();
  const get=(stage:string)=>{
    try { return macProvisioner(rpc,cloudflare(process.env),max); }
    catch(error) { reportMacRouteFailure(stage,error); throw error; }
  };
  return {
    teardown:async(device:string)=>{ if(configured)try { await get('teardown.configuration').teardown(device); } catch { /* Durable SQL withdrawal is already committed. */ } },
    sweep:async(apply=false)=>{
      if(!configured)return {disabled:true};
      const provisioner=get('sweep.configuration');
      // The Work edge (D20) is reconciled in the same cron pass. ATUM_WORK_ACCESS_AUD is the shared Work Access application's audience tag (not a secret);
      // ATUM_WORK_ACCESS_READY=true is the operator's statement that the application and its service-token-only policy exist and were verified. Without READY the pass
      // only withdraws Work hostnames; with neither variable set it does not run at all (so a Shell deployed before 0528 keeps sweeping SSH routes).
      const workConfigured=!!process.env.ATUM_WORK_ACCESS_AUD || process.env.ATUM_WORK_ACCESS_READY==='true';
      let failed=false,base:Record<string,unknown>={},work:unknown={disabled:true};
      try { base=await provisioner.sweep(apply) as Record<string,unknown>; } catch { failed=true; }
      if(workConfigured)try { work=await provisioner.work(apply,{create:process.env.ATUM_WORK_ACCESS_READY==='true'}); } catch(error) {
        reportMacRouteFailure('sweep.work',error);
        failed=true; const partial=(error as {result?:unknown}).result; if(partial!==undefined)work=partial;
      }
      if(failed)throw new CloudAuthorityError(503,'mac_route_unavailable');
      return {...base,work};
    },
    prepare:(owner:string,device:string)=>{
      if(process.env.ATUM_MAC_ACCESS_READY!=='true') {
        const error=new CloudAuthorityError(503,'mac_route_unavailable');
        reportMacRouteFailure('prepare.access_readiness',error);
        throw error;
      }
      return get('prepare.configuration').prepare(owner,device);
    }
  };
}
