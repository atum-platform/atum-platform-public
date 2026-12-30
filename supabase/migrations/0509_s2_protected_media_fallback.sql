-- Protected media: confined Vertex global/US fallback. Deploy compatible hosts first.
begin;
set local lock_timeout = '5s';
create or replace function atum_private.host_media_policy() returns jsonb
language sql immutable security invoker set search_path=pg_catalog,pg_temp as $policy$
 select '{"profile":"atum.managed-media-policy/1","policyVersion":"2026-11-17.3","mediaModels":{"image":"image","video":"gemini","video_generate":"video-gen"},"models":[{"alias":"image","providerModel":"google/gemini-3.1-flash-image","inputModalities":["text","image"],"outputModalities":["text","image"]},{"alias":"gemini","providerModel":"google/gemini-3.8-flash","inputModalities":["text","image","video","file","audio"],"outputModalities":["text"]},{"alias":"video-gen","providerModel":"minimax/hailuo-3-max","inputModalities":["text","image"],"outputModalities":["video"]}],"protectedRouting":{"image":["google-vertex/global","google-vertex/us"],"gemini":["google-vertex/global","google-vertex/us"]}}'::jsonb;
$policy$;
revoke all on function atum_private.host_media_policy() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_media text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare selected jsonb; policy jsonb; model jsonb; protected boolean; answer jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 selected:=atum.host_model_selection(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if p_media is null or p_media not in ('image','video','video_generate') then
  raise exception 'runtime_invalid';
 end if;
 -- Same durable latch predicate as 0505/0506, including ingress OFF.
 protected:=coalesce(selected->>'model'='google-protected',false) or coalesce(selected->'google_latched'='true'::jsonb,false)
  or exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched);
 if protected then
  if p_media='video_generate' then raise exception 'media_protected_refused' using errcode='42501'; end if;
  -- Same shared predicate as protected chat, independent of witness freshness.
  if not atum_private.google_protected_route_available() then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
 end if;
 if p_media='video_generate' and not atum_private.video_consent_current(p_owner) then
  raise exception 'video_consent_required' using errcode='42501';
 end if;
 policy:=atum_private.host_media_policy();
 -- Preserve the complete 0506 envelope for unlatched agents, including policyVersion.
 if not protected then policy:=(policy-'protectedRouting')||jsonb_build_object('policyVersion','2026-11-17.1'); end if;
 select value into model from jsonb_array_elements(policy->'models')
  where value->>'alias'=policy->'mediaModels'->>p_media;
 if model is null then raise exception 'media_policy_unavailable'; end if;
 answer:=jsonb_build_object('provider','openrouter','model',model->>'alias',
  'providerModel',model->>'providerModel','inputModalities',model->'inputModalities',
  'outputModalities',model->'outputModalities','mediaModels',policy->'mediaModels','mediaPolicy',policy);
 if protected then
  if jsonb_typeof(policy#>array['protectedRouting',model->>'alias']) is distinct from 'array' then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  answer:=answer||jsonb_build_object('protected',true,'google_latched',true,'providerRouting',
   jsonb_build_object('zdr',true,'data_collection','deny','allow_fallbacks',true,
    'only',policy#>array['protectedRouting',model->>'alias']));
 end if;
 if p_media='video_generate' then
  insert into atum_private.video_generation_demand values(p_owner,clock_timestamp())
  on conflict(owner) do update set requested_at=excluded.requested_at;
  answer:=answer||jsonb_build_object('keyPurpose','video');
 end if;
 return answer;
end $$;
revoke all on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text) to service_role;

commit;
