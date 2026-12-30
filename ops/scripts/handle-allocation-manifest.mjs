#!/usr/bin/env node
// READ ONLY: consumes a SELECT snapshot and authenticated native Matrix profiles.
// Emits proposals; never calls allocation RPCs, PUT/POST, or applies SQL.
import {readFile,writeFile} from 'node:fs/promises';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {pathToFileURL} from 'node:url';

export function handleCandidates(name,kind,principal) {
  const suffix=['agent','app'].includes(kind)?'_bot':'';
  let stem=(name??'').toLowerCase().replaceAll('đ','d').normalize('NFD').replace(/[\u0300-\u036f]/gu,'')
    .replace(/[^a-z0-9]+/gu,'_').replace(/^_+|_+$/gu,'');
  if(suffix)stem=stem.replace(/_bot$/u,'');
  if(stem && !/^[a-z]/u.test(stem))stem='user_'+stem;
  if(stem && stem.length<3 && !suffix)stem+='_user';
  const candidates=[];
  if(stem)for(let n=0;n<32;n++){
    const number=n===0?'':String(n+1);
    candidates.push(stem.slice(0,32-suffix.length-number.length).replace(/_+$/u,'')+number+suffix);
  }
  const seed=parseInt(createHash('md5').update(principal).digest('hex').slice(0,8),16);
  for(let n=0;n<100;n++)candidates.push((suffix?'helper':'user')+String((seed+n)%1000000)+suffix);
  return candidates;
}
export function cosCandidates(company,member=null){
  if(!company)throw Error('company_handle_required');
  return Array.from({length:32},(_,n)=>{
    const number=n===0?'':String(n+1);
    if(member===null)return company.slice(0,22-number.length).replace(/_+$/u,'')+'_cos'+number+'_bot';
    const companyPart=company.slice(0,24-number.length).replace(/_+$/u,'');
    const memberPart=member.slice(0,25-companyPart.length-number.length).replace(/_+$/u,'');
    return companyPart+'_'+memberPart+number+'_bot';
  });
}
export function reserved(handle,roots){
  const base=handle.replace(/_bot$/u,'');const forms=[base];
  const stripped=base.replace(/^(the|real|official|iam|im|its|team|hi)_?/u,'');
  if(stripped && stripped!==base)forms.push(stripped);
  for(const f of [...forms]){
    const first=f.replace(/_?(official|team|support|help|hq|vn|vietnam|app|admin|staff|real|s|[0-9]{1,4})$/u,'');
    if(first && first!==f){forms.push(first);const next=first.replace(/_?(official|team|support|help|hq|vn|vietnam|app|admin|staff|real|s|[0-9]{1,4})$/u,'');if(next && next!==first)forms.push(next);}
  }
  return roots.some(r=>forms.some(f=>[r.root,...r.variants].includes(f.replaceAll('_',''))));
}
export async function proposeManifest(snapshot,profile){
  const occupied=new Set(snapshot.aliases.filter(a=>a.state!=='available').map(a=>a.handle));
  const rows=[];
  const principals=new Map(snapshot.principals.map(p=>[p.principal,p]));
  const allocated=new Map();
  const visiting=new Set();
  const allocate=async p=>{
    if(!p?.usable)return null;
    if(p.existing){
      if(p.registeredHandle && p.existing!==p.registeredHandle)throw Error('registered_handle_mismatch');
      return p.existing;
    }
    if(allocated.has(p.principal))return allocated.get(p.principal);
    if(visiting.has(p.principal))throw Error('identity_dependency_cycle');
    visiting.add(p.principal);
    const company=p.companyPrincipal?await allocate(principals.get(p.companyPrincipal)):null;
    const member=p.memberPrincipal?await allocate(principals.get(p.memberPrincipal)):null;
    if(p.companyPrincipal && !company || p.memberPrincipal && !member)throw Error('identity_dependency_unavailable');
    const fact=p.matrixUser?await profile(p.matrixUser):null;
    const displayName=fact?.displayName?.trim() || p.databaseName?.trim() || null;
    const candidates=p.registeredHandle?[p.registeredHandle]:company?cosCandidates(company,member):handleCandidates(displayName,p.kind,p.principal);
    const proposedHandle=candidates.find(h=>!occupied.has(h)&&(p.registeredHandle || !reserved(h,snapshot.roots)));
    if(!proposedHandle)throw Error(p.registeredHandle?'registered_handle_unavailable':'candidate_exhausted');
    occupied.add(proposedHandle);allocated.set(p.principal,proposedHandle);visiting.delete(p.principal);
    rows.push({principal:p.principal,kind:p.kind,matrixUser:p.matrixUser??null,displayName,
      proposedHandle,source:p.registeredHandle?'app_bots.handle':company?member?'company_and_member_handle':'company_handle':p.matrixUser?'matrix_profile':'canonical_database',reviewed:false});
    return proposedHandle;
  };
  for(const p of [...snapshot.principals].sort((a,b)=>a.principal.localeCompare(b.principal)))await allocate(p);
  return rows;
}
if(process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href){
  try{
    const options=Object.fromEntries(process.argv.slice(2).map(a=>{const i=a.indexOf('=');return [a.slice(0,i),a.slice(i+1)];}));
    if(!options['--snapshot']||!options['--output'])throw Error('usage: --snapshot=SELECT.json --output=manifest.json [--ssm-token=true]');
    const raw=JSON.parse(await readFile(options['--snapshot'],'utf8'));
    const snapshot=raw.principals?raw:raw.rows[0].jsonb_build_object;
    const token=process.env.ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN || (options['--ssm-token']==='true'
      ?execFileSync('aws',['ssm','get-parameter','--region','ap-southeast-1','--name','/atum/prod/chat/room_verifier_access_token','--with-decryption','--query','Parameter.Value','--output','text'],{encoding:'utf8',stdio:['ignore','pipe','pipe']}).trim():undefined);
    const base=options['--profile-base'] || process.env.ATUM_MATRIX_PROFILE_BASE_URL || process.env.ATUM_MATRIX_ADMIN_BASE_URL;
    if(!token||!base||new URL(base).protocol!=='https:')throw Error('profile_credentials_required');
    const rows=await proposeManifest(snapshot,async matrixUser=>{
      const response=await fetch(new URL('/_matrix/client/v3/profile/'+encodeURIComponent(matrixUser),base),{
        method:'GET',redirect:'error',signal:AbortSignal.timeout(15000),headers:{Authorization:'Bearer '+token,
          ...(process.env.ATUM_MATRIX_ADMIN_ACCESS_CLIENT_ID && new URL(base).origin===new URL(process.env.ATUM_MATRIX_ADMIN_BASE_URL).origin?{'CF-Access-Client-Id':process.env.ATUM_MATRIX_ADMIN_ACCESS_CLIENT_ID,
            'CF-Access-Client-Secret':process.env.ATUM_MATRIX_ADMIN_ACCESS_CLIENT_SECRET}:{}),
        }});
      const body=await response.json();
      if(response.status===404 && body.errcode==='M_NOT_FOUND')return {displayName:null};
      if(!response.ok)throw Error('profile_read_'+response.status);
      if(!(body.displayname===undefined||body.displayname===null||typeof body.displayname==='string'))throw Error('invalid_profile');
      return {displayName:body.displayname??null};
    });
    await writeFile(options['--output'],JSON.stringify({schemaVersion:1,generatedAt:new Date().toISOString(),readOnly:true,
      snapshotSha256:createHash('sha256').update(JSON.stringify(snapshot)).digest('hex'),rows},null,2)+'\n',{mode:0o600});
    console.log(JSON.stringify({proposed:rows.length,output:options['--output'],writes:0}));
  }catch(error){console.error(error instanceof Error && /^(profile_read_|candidate_|usage:|profile_credentials|invalid_profile)/u.test(error.message)?error.message:'manifest_failed');process.exitCode=1;}
}
