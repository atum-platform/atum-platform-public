import 'server-only';
import { isAuthorizedCronRequest } from '@/lib/cron-auth';
import { createServiceRoleClient } from '@/lib/supabase/service';
import { nativeMacRuntime, nativeMacConfigured } from '@/lib/mac-cloudflare-runtime';
export const runtime='nodejs';
export const maxDuration=60;
export async function POST(request:Request) {
  if(!isAuthorizedCronRequest(request))return Response.json({error:'unauthorized'},{status:401});
  if(!nativeMacConfigured())return Response.json({disabled:true});
  try {
    const service=createServiceRoleClient(); if(!service)throw new Error('unavailable');
    const result=await nativeMacRuntime(async(name,args)=>{
      const {data,error}=await service.schema('atum').rpc(name,args);
      if(error)throw new Error('journal unavailable'); return data;
    }).sweep(new URL(request.url).searchParams.get('apply')==='true');
    return Response.json(result);
  } catch { return Response.json({error:'mac_route_unavailable'},{status:503}); }
}

// Vercel Cron uses GET, with the same bearer authentication as sibling cron handlers.
export function GET(request:Request) {
  const url=new URL(request.url);
  url.searchParams.set('apply','true');
  return POST(new Request(url,request));
}
