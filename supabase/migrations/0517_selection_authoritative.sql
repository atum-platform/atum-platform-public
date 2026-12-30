-- Permanent native assignment on the existing private, one-way Google latch.
-- No new model tool, provider, credential or witness. 0515 is not a dependency.
begin;
alter table atum_private.google_agent_latches add column if not exists native_protected boolean not null default false;
create or replace function atum_private.owner_chat_key_policy_attested(p_owner uuid) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.hermes_usage_keys k where k.payer=p_owner
   and k.audience_type='owner' and k.purpose='chat' and (k.state->>'final')::boolean is not true)
 and not exists(select 1 from atum_private.hermes_usage_keys k
   left join atum_private.chat_key_policy_attestations a using(key_hash)
   where k.payer=p_owner and k.audience_type='owner' and k.purpose='chat'
   and (k.state->>'final')::boolean is not true
   and ((k.state->>'provider_disabled')::boolean is true or k.state->>'disable_reason' is not null
        or (k.state->>'policy_violated')::boolean is true or a.status is distinct from 'ok' or a.digest is distinct from '3f1bce8ed543237303cfa3d535296695dd55722d027fb85cccb16255e4af97a9'
        or a.attested_at is null
        or a.attested_at>clock_timestamp()));
$$;
revoke all on function atum_private.owner_chat_key_policy_attested(uuid)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum_private.google_latch(
  p_owner uuid,p_agent uuid,p_source text,p_request uuid) returns atum_private.google_agent_latches
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.google_agent_latches; v_now timestamptz:=clock_timestamp();
begin
  if p_source not in ('token','desktop') or p_request is null
    or not atum_private.google_main_agent(p_owner,p_agent)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.google-latch:'||p_owner::text||':'||p_agent::text,235));
  insert into atum_private.google_agent_latches(
      agent,owner,source,latched_at,request_id,native_protected)
    values(p_agent,p_owner,p_source,v_now,p_request,atum_private.owner_chat_key_policy_attested(p_owner))
    on conflict(agent) do update set native_protected=google_agent_latches.native_protected or excluded.native_protected
    where google_agent_latches.owner=excluded.owner;
  select * into row from atum_private.google_agent_latches
    where agent=p_agent and owner=p_owner;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  return row;
end $$;

-- Upgrade existing latches and legacy fence-only latches. No expiry is authority.
insert into atum_private.google_agent_latches(agent,owner,source,latched_at,request_id,native_protected)
 select f.agent,f.owner,'token',clock_timestamp(),gen_random_uuid(),true
 from atum_private.agent_runtime_google_fences f
 where f.latched and atum_private.owner_chat_key_policy_attested(f.owner)
 on conflict(agent) do update set native_protected=true
 where google_agent_latches.owner=excluded.owner;
update atum_private.google_agent_latches l set native_protected=true
 where atum_private.owner_chat_key_policy_attested(l.owner);
create or replace function atum_private.agent_runtime_google_refusal(p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; w atum_private.agent_runtime_google_fences;
 route atum_private.google_model_routes; provider_id text;
begin
 if not atum_private.google_main_agent(p_owner,p_agent) then return 'not_eligible'; end if;
 if coalesce((select s.gates from atum_private.agent_source_gates s where s.owner=p_owner),
     atum_private.agent_source_gate_default())->>'google' is distinct from 'true' then return 'not_eligible'; end if;
 select * into r from atum_private.agent_runtime where owner=p_owner and agent=p_agent for share;
 if not found or r.runtime<>'hermes' or r.state<>'active' then return 'not_eligible'; end if;
 if atum_private.owner_chat_key_policy_attested(p_owner) then return null; end if;
 if exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent and native_protected)
 then return 'not_eligible'; end if;
 select * into w from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent for share;
 if not found or not w.fence_active or not w.latched or w.verified_until<=clock_timestamp()
   or (w.generation,w.computer,w.incarnation,w.image) is distinct from (r.generation,r.computer,r.incarnation,r.image)
   then return 'not_eligible'; end if;
 select * into route from atum_private.google_model_routes where digest=w.route_digest for share;
 if not found or not route.enabled or route.route_url<>w.route_url then return 'not_eligible'; end if;
 -- Includes every reachable helper/fallback provider certified by this digest.
 -- Hold policy rows until prepare/confirm completes, including revocation races.
 foreach provider_id in array route.providers loop
   perform 1 from atum_private.provider_connection_policy where provider=provider_id and google_data='allowed' for share;
   if not found then return 'not_eligible'; end if;
 end loop;
 return null;
end $$;
create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; v_latched boolean; v_native boolean;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 -- 0493 -> 0483 performs host_model_key_check before resolving any choice.
 result:=atum.host_model_selection_pre_0503(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);

 v_latched:=exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched);
 -- Unlatched output is byte-compatible with 0493, including optional fields.
 if not v_latched then return result; end if;
 -- The real 0493 resolver binds relay identity and current personal consent.
 -- Resolve it before managed keys, ingress switches or source-release gates.
 if coalesce(result->>'provider'='openai-codex' and jsonb_typeof(result->'chatgpt_relay')='object'
     and result#>'{chatgpt_google,current}'='true'::jsonb,false) then
  return (result-'subscription_fallback')||jsonb_build_object('google_latched',true);
 end if;
 v_native:=exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent and native_protected);
 if not v_native then v_native:=atum_private.owner_chat_key_policy_attested(p_owner); end if;
 if v_native then
  -- Enrollment is permanent; monitor availability is not turn authority.
  -- Preserve explicit credential revocation/disablement and loss stops. The
  -- provider enforces current key policy/credentials at use; billing reconciles.
  if not exists(select 1 from atum_private.hermes_usage_keys k
      where k.payer=p_owner and k.audience_type='owner' and k.audience_scope_id=p_owner
        and k.purpose='chat' and (k.state->>'final')::boolean is not true)
    or exists(select 1 from atum_private.hermes_usage_keys k
      where k.payer=p_owner and k.audience_type='owner' and k.purpose='chat'
        and (k.state->>'final')::boolean is not true
        and ((k.state->>'provider_disabled')::boolean is true
          or k.state->>'disable_reason' is not null or (k.state->>'policy_violated')::boolean is true)) then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  -- Record permanent protection once; reads stay read-mostly (no per-call write).
  if not exists(select 1 from atum_private.google_agent_latches
                where owner=p_owner and agent=p_agent and native_protected) then
   insert into atum_private.google_agent_latches(agent,owner,source,latched_at,request_id,native_protected)
    values(p_agent,p_owner,'token',clock_timestamp(),gen_random_uuid(),true)
    on conflict(agent) do update set native_protected=true
    where google_agent_latches.owner=excluded.owner;
  end if;
  if result->>'provider' is distinct from 'openrouter' then
   result:=jsonb_strip_nulls(jsonb_build_object('provider','openrouter','model','nguyet-thuc','effort',result->'effort'));
  end if;
  return (result-'subscription_fallback')||jsonb_build_object('native_protected',true,'google_latched',true,
   'providerRouting',jsonb_build_object('zdr',true,'data_collection','deny'));
 end if;
 if not coalesce((select enabled from atum_private.google_mcp_settings where singleton),false) then
  raise exception 'google_route_unavailable' using errcode='42501'; end if;
 if not coalesce((result->>'provider'='openai-codex' and jsonb_typeof(result->'chatgpt_relay')='object'
   and coalesce(result#>'{chatgpt_google,current}','false'::jsonb)='true'::jsonb),false) then
  -- Witness freshness gates Google release, NEVER protected model access.
  -- This alias is certified by the app rollout gate; absence there MUST refuse.
  if not atum_private.google_protected_route_available() then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  result:=(result-'subscription_fallback'-'chatgpt_relay'-'chatgpt_google')||jsonb_build_object('provider','openrouter','model','google-protected');
 end if;
 return result||jsonb_build_object('google_latched',true,'google_witness_refresh',
   atum_private.agent_runtime_google_refusal(p_owner,p_agent) is not null);
end $$;
-- Media uses the same permanent enrollment, including when chat selects a relay.
create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_media text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare selected jsonb; policy jsonb; model jsonb; protected boolean; native boolean; answer jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 -- Refuse latched video generation before chat-route eligibility or consent.
 if p_media='video_generate' then
  perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
  if exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
    or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched) then
   raise exception 'media_protected_refused' using errcode='42501';
  end if;
 end if;
 selected:=atum.host_model_selection(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if p_media is null or p_media not in ('image','video','video_generate') then
  raise exception 'runtime_invalid';
 end if;
 -- Same durable latch predicate as 0505/0506, including ingress OFF.
 protected:=coalesce(selected->>'model'='google-protected',false) or coalesce(selected->'google_latched'='true'::jsonb,false)
  or exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched);
 native:=protected and exists(select 1 from atum_private.google_agent_latches
   where owner=p_owner and agent=p_agent and native_protected);
 if protected and not native then native:=atum_private.owner_chat_key_policy_attested(p_owner); end if;
 if protected and p_media='video_generate' then raise exception 'media_protected_refused' using errcode='42501'; end if;
 if protected and not native then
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
 if protected and not native then
  if jsonb_typeof(policy#>array['protectedRouting',model->>'alias']) is distinct from 'array' then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  answer:=answer||jsonb_build_object('protected',true,'google_latched',true,'providerRouting',
   jsonb_build_object('zdr',true,'data_collection','deny','allow_fallbacks',true,
    'only',policy#>array['protectedRouting',model->>'alias']));
 end if;
 if native then
  -- Enrollment is permanent; monitor availability is not turn authority.
  -- Preserve explicit credential revocation/disablement and loss stops. The
  -- provider enforces current key policy/credentials at use; billing reconciles.
  if not exists(select 1 from atum_private.hermes_usage_keys k
      where k.payer=p_owner and k.audience_type='owner' and k.audience_scope_id=p_owner
        and k.purpose='chat' and (k.state->>'final')::boolean is not true)
    or exists(select 1 from atum_private.hermes_usage_keys k
      where k.payer=p_owner and k.audience_type='owner' and k.purpose='chat'
        and (k.state->>'final')::boolean is not true
        and ((k.state->>'provider_disabled')::boolean is true
          or k.state->>'disable_reason' is not null or (k.state->>'policy_violated')::boolean is true)) then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  answer:=answer||jsonb_build_object('native_protected',true,'google_latched',true,
   'providerRouting',jsonb_build_object('zdr',true,'data_collection','deny'));
 end if;
 if p_media='video_generate' then
  insert into atum_private.video_generation_demand values(p_owner,clock_timestamp())
  on conflict(owner) do update set requested_at=excluded.requested_at;
  answer:=answer||jsonb_build_object('keyPurpose','video');
 end if;
 return answer;
end $$;
commit;
