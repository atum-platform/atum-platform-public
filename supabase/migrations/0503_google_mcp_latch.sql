-- APPLY GATE: do not apply until EVERY home (including running homes) accepts
-- google_latched/google_witness_refresh, maps openrouter/google-protected to the
-- certified ZDR, data_collection=deny, no-fallback alias, and fails closed on
-- selection errors. Default OFF is a compatibility backstop, not rollout proof.
-- Activation is effectively one-way. Turning OFF after ON restores unprotected
-- predecessor model selection for latched agents. OFF is unsafe after Google ingestion.
begin;
do $$ begin
 if position('chatgpt_google' in pg_get_functiondef('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure))=0 then
  raise exception '0493_required_before_0503';
 end if;
end $$;
-- Same singleton/default-off pattern as 0425. Operator SQL only.
create table atum_private.google_mcp_settings (
 singleton boolean primary key default true check(singleton), enabled boolean not null default false
);
alter table atum_private.google_mcp_settings enable row level security;
revoke all on atum_private.google_mcp_settings from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
insert into atum_private.google_mcp_settings values(true,false);
create or replace function atum.host_google_route(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_image text,p_route_url text,p_route_digest text,p_publish boolean)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; w atum_private.agent_runtime_google_fences;
begin
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if r->>'image' is distinct from p_image then raise exception 'runtime_binding_invalid'; end if;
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
revoke all on function atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean) to service_role;
-- Wrap required 0493, preserving optional ChatGPT facts.
alter function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint) rename to host_model_selection_pre_0503;
-- RENAME preserves ACLs. The bridge must only execute its current wanted RPCs.
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
  execute 'revoke execute on function atum.host_model_selection_pre_0503(uuid,uuid,text,uuid,uuid,bigint) from atum_host_bridge';
 end if;
end $$;
create function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; v_latched boolean;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 result:=atum.host_model_selection_pre_0503(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if not coalesce((select enabled from atum_private.google_mcp_settings where singleton),false) then return result; end if;
 v_latched:=exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched);
 -- Unlatched output is byte-compatible with 0493, including optional fields.
 if not v_latched then return result; end if;
 if not coalesce((result->>'provider'='openai-codex' and jsonb_typeof(result->'chatgpt_relay')='object'
   and coalesce(result#>'{chatgpt_google,current}','false'::jsonb)='true'::jsonb),false) then
  -- Witness freshness gates Google release, NEVER protected model access.
  -- This alias is certified by the app rollout gate; absence there MUST refuse.
  if not exists(select 1 from atum_private.google_model_routes where enabled and providers=array['atum_nguyet_thuc_zdr'])
   or not exists(select 1 from atum_private.provider_connection_policy where provider='atum_nguyet_thuc_zdr' and google_data='allowed' for share) then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  result:=(result-'subscription_fallback'-'chatgpt_relay'-'chatgpt_google')||jsonb_build_object('provider','openrouter','model','google-protected');
 end if;
 return result||jsonb_build_object('google_latched',true,'google_witness_refresh',
   atum_private.agent_runtime_google_refusal(p_owner,p_agent) is not null);
end $$;
revoke all on function atum.host_model_selection_pre_0503(uuid,uuid,text,uuid,uuid,bigint)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint) to service_role;

-- Matrix-authenticated Shell caller supplies only its server-resolved identity.
-- Existing certified witness is mandatory; MCP cannot invent host attestations.
create function atum.google_mcp_prepare(p_owner uuid,p_agent uuid,p_request uuid) returns jsonb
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
 if not found then raise exception 'google_route_unavailable' using errcode='42501'; end if;
 return atum.google_owner_token_prepare(p_owner,p_agent,jsonb_build_object(
   'profile','atum.google-connection/1','requestId',p_request));
end $$;
create function atum.google_mcp_confirm(p_owner uuid,p_agent uuid,p_revision bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then
  raise exception 'matrix_denied' using errcode='42501';
 end if;
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 return atum_private.agent_runtime_google_refusal(p_owner,p_agent) is null
   and atum.google_owner_token_confirm(p_owner,p_agent,p_revision);
end $$;
revoke all on function atum.google_mcp_prepare(uuid,uuid,uuid),atum.google_mcp_confirm(uuid,uuid,bigint)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.google_mcp_prepare(uuid,uuid,uuid),atum.google_mcp_confirm(uuid,uuid,bigint) to service_role;
commit;
