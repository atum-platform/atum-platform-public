-- Add native video output to the existing host-only media authority.
-- CREATE OR REPLACE retains the selector signature and existing bridge grants.
begin;
create or replace function atum_private.host_media_policy() returns jsonb
language sql immutable security invoker set search_path=pg_catalog,pg_temp as $policy$
 select '{"profile":"atum.managed-media-policy/1","policyVersion":"2026-11-17.1","mediaModels":{"image":"image","video":"gemini","video_generate":"video-gen"},"models":[{"alias":"image","providerModel":"google/gemini-3.1-flash-image","inputModalities":["text","image"],"outputModalities":["text","image"]},{"alias":"gemini","providerModel":"google/gemini-3.8-flash","inputModalities":["text","image","video","file","audio"],"outputModalities":["text"]},{"alias":"video-gen","providerModel":"minimax/hailuo-3-max","inputModalities":["text","image"],"outputModalities":["video"]}]}'::jsonb;
$policy$;
revoke all on function atum_private.host_media_policy() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Preserve the six-argument RPC and its ACL. No renamed predecessor exists.
create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_media text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare selected jsonb; policy jsonb; model jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 selected:=atum.host_model_selection(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if p_media is null or p_media not in ('image','video','video_generate') then
  raise exception 'runtime_invalid';
 end if;
 -- Read the durable latch even when MCP ingress is OFF. No media certification
 -- is implied by the text route, a witness, or a subscription exception.
 if selected->>'model'='google-protected' or selected->'google_latched'='true'::jsonb
  or exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched)
 then raise exception 'media_protected_refused' using errcode='42501'; end if;
 policy:=atum_private.host_media_policy();
 select value into model from jsonb_array_elements(policy->'models')
  where value->>'alias'=policy->'mediaModels'->>p_media;
 if model is null then raise exception 'media_policy_unavailable'; end if;
 return jsonb_build_object('provider','openrouter','model',model->>'alias',
  'providerModel',model->>'providerModel','inputModalities',model->'inputModalities',
  'outputModalities',model->'outputModalities','mediaModels',policy->'mediaModels','mediaPolicy',policy);
end $$;
revoke all on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text) to service_role;
commit;
