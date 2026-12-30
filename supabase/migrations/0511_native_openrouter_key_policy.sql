-- Owner-wide native OpenRouter authority. Server writes only, no client grants.
begin;
create table atum_private.chat_key_policy_attestations (
 key_hash text primary key references atum_private.hermes_usage_keys(key_hash),
 digest text check(digest ~ '^[a-f0-9]{64}$'),
 attested_at timestamptz not null,
 consecutive_violations integer not null default 0,
 status text not null check(status in ('ok','violated','unknown')),
 check(status <> 'ok' or digest is not null)
);
alter table atum_private.chat_key_policy_attestations enable row level security;
revoke all on atum_private.chat_key_policy_attestations
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_gateway_billing') then
grant select, insert, update on table atum_private.chat_key_policy_attestations to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.chat_key_policy_attestations;
create policy atum_gateway_billing_select on atum_private.chat_key_policy_attestations for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.chat_key_policy_attestations;
create policy atum_gateway_billing_insert on atum_private.chat_key_policy_attestations for insert to atum_gateway_billing with check (true);
drop policy if exists atum_gateway_billing_update on atum_private.chat_key_policy_attestations;
create policy atum_gateway_billing_update on atum_private.chat_key_policy_attestations for update to atum_gateway_billing using (true) with check (true);
 end if;
end $$;
create function atum_private.owner_chat_key_policy_attested(p_owner uuid) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.hermes_usage_keys k where k.payer=p_owner
   and k.audience_type='owner' and k.purpose='chat' and (k.state->>'final')::boolean is not true)
 and not exists(select 1 from atum_private.hermes_usage_keys k
   left join atum_private.chat_key_policy_attestations a using(key_hash)
   where k.payer=p_owner and k.audience_type='owner' and k.purpose='chat'
   and (k.state->>'final')::boolean is not true
   and (a.status is distinct from 'ok' or a.digest is distinct from '3f1bce8ed543237303cfa3d535296695dd55722d027fb85cccb16255e4af97a9'
        or a.attested_at is null or a.attested_at<=clock_timestamp()-interval '5 minutes'
        or a.attested_at>clock_timestamp()));
$$;
revoke all on function atum_private.owner_chat_key_policy_attested(uuid)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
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
create or replace function atum.host_google_route(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_image text,p_route_url text,p_route_digest text,p_publish boolean)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; w atum_private.agent_runtime_google_fences;
begin
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if r->>'image' is distinct from p_image then raise exception 'runtime_binding_invalid'; end if;
 if atum_private.owner_chat_key_policy_attested(p_owner) then
  if not coalesce((select enabled from atum_private.google_mcp_settings where singleton),false) then return false; end if;
  if atum_private.agent_runtime_google_refusal(p_owner,p_agent) is not null then return false; end if;
  if p_publish then perform atum_private.google_latch(p_owner,p_agent,'token',gen_random_uuid()); end if;
  return true;
 end if;
 perform 1 from atum_private.provider_connection_policy
  where provider='atum_nguyet_thuc_zdr' and google_data='allowed' for share;
 if not found then return false; end if;
 if p_publish then
  insert into atum_private.google_model_routes values(p_route_digest,p_route_url,array['atum_nguyet_thuc_zdr'],true)
   on conflict(digest) do nothing;
  perform 1 from atum_private.google_model_routes where digest=p_route_digest and route_url=p_route_url
   and providers=array['atum_nguyet_thuc_zdr'] and enabled for share;
  if not found then return false; end if;
  insert into atum_private.agent_runtime_google_fences values(p_agent,p_owner,p_generation,p_computer,p_incarnation,
   p_image,p_route_digest,p_route_url,true,true,clock_timestamp()+interval '5 minutes')
  on conflict(agent) do update set owner=excluded.owner,generation=excluded.generation,computer=excluded.computer,
   incarnation=excluded.incarnation,image=excluded.image,route_digest=excluded.route_digest,route_url=excluded.route_url,
   fence_active=true,latched=true,verified_until=excluded.verified_until;
 end if;
 select * into w from atum_private.agent_runtime_google_fences where agent=p_agent and owner=p_owner for share;
 if not found or (w.generation,w.computer,w.incarnation,w.image,w.route_digest,w.route_url)
  is distinct from (p_generation,p_computer,p_incarnation,p_image,p_route_digest,p_route_url)
  or not w.fence_active or not w.latched or w.verified_until<=clock_timestamp() then return false; end if;
 return atum_private.agent_runtime_google_refusal(p_owner,p_agent) is null;
end $$;
create or replace function atum.google_mcp_prepare(p_owner uuid,p_agent uuid,p_request uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then
  raise exception 'matrix_denied' using errcode='42501';
 end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 if not coalesce((select enabled from atum_private.google_mcp_settings where singleton),false) then raise exception 'google_route_unavailable' using errcode='42501'; end if;
 if atum_private.agent_runtime_google_refusal(p_owner,p_agent) is not null then
   raise exception 'google_route_unavailable' using errcode='42501';
 end if;
 update atum_private.agent_runtime_google_fences set latched=true where owner=p_owner and agent=p_agent;
 if not found and not atum_private.owner_chat_key_policy_attested(p_owner) then
  raise exception 'google_route_unavailable' using errcode='42501'; end if;
 return atum.google_owner_token_prepare(p_owner,p_agent,jsonb_build_object(
   'profile','atum.google-connection/1','requestId',p_request));
end $$;
create or replace function atum_private.agent_runtime_google_prepare(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t jsonb:=atum_private.agent_runtime_host_term(p_credential); v_reason text; c atum_private.google_connections;
begin
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||(t->>'agent'),0));
  if atum_private.owner_chat_key_policy_attested((t->>'owner')::uuid)
    and not coalesce((select enabled from atum_private.google_mcp_settings where singleton),false) then
    raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  v_reason:=atum_private.agent_runtime_google_refusal((t->>'owner')::uuid,(t->>'agent')::uuid);
  if v_reason is not null then raise exception 'matrix_denied' using detail=v_reason; end if;
  select * into c from atum_private.google_connections where owner=(t->>'owner')::uuid and state='ready' for share;
  if not found then raise exception 'matrix_denied' using detail='not_connected'; end if;
  perform atum_private.google_latch((t->>'owner')::uuid,(t->>'agent')::uuid,'token',gen_random_uuid());
  return jsonb_build_object('ownerPrincipal',t->'owner','agentPrincipal',t->'agent','revision',c.revision,
    'refreshCiphertext',c.refresh_ciphertext,'keyVersion',c.key_version,'scopes',to_jsonb(c.scopes),'latchedAt',0);
end $$;

create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; v_latched boolean;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 result:=atum.host_model_selection_pre_0503(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);

 v_latched:=exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched);
 -- Unlatched output is byte-compatible with 0493, including optional fields.
 if not v_latched then return result; end if;
 if atum_private.owner_chat_key_policy_attested(p_owner) then
  if result->>'provider'='openrouter' then
   return (result-'subscription_fallback')||jsonb_build_object('native_protected',true,'google_latched',true,
    'providerRouting',jsonb_build_object('zdr',true,'data_collection','deny'));
  end if;
  if not coalesce(result->>'provider'='openai-codex' and jsonb_typeof(result->'chatgpt_relay')='object'
     and result#>'{chatgpt_google,current}'='true'::jsonb,false) then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  return (result-'subscription_fallback')||jsonb_build_object('google_latched',true);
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

-- Video custody remains a boolean denial even when protected chat cannot route.
create or replace function atum_private.host_media_allowed(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare selected jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched) then
  return false;
 end if;
 selected:=atum.host_model_selection(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 return not (coalesce(selected->>'model'='google-protected',false) or coalesce(selected->'google_latched'='true'::jsonb,false));
end $$;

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
 native:=protected and atum_private.owner_chat_key_policy_attested(p_owner);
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
