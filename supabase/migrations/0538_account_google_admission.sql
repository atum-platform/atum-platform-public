-- Account Google admission after owner attestation. Preserve the RPC OIDs,
-- so existing service and bridge grants survive.
begin;
do $migration$
declare predecessor record;
begin
 for predecessor in select * from (values
   ('atum_private.agent_runtime_google_refusal(uuid,uuid)', '3affb8497640f91b59360a577ef98e26'),
   ('atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean)', '2a4b49cea808bebff4bd4154e0945dd2'),
   ('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)', '36411c14f60992b04804f12abcbb364b'),
   ('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)', 'c9f549508a2e38aee51edf21ed786024'),
   ('atum_private.host_media_allowed(uuid,uuid,text,uuid,uuid,bigint)', '577e98dc079ad56dbd9e3faa4e99fb21'),
   ('atum_private.video_funding_current(uuid)', 'efa2baeb57dc6fdd597e1bffc077c0ed'),
   ('atum_private.agent_runtime_google_prepare(text)', 'e86dd6ef6e791169224c2498b4414f64'),
   ('atum.google_mcp_prepare(uuid,uuid,uuid)', '856942ab96442e707939cd1f302677f4'),
   ('atum_private.google_protected_route_available()', '1bc6ea847fd958f218ae50bc30b34cbd'),
   ('atum.host_chatgpt_relay(uuid,uuid,text,uuid,uuid,bigint,uuid,uuid,bigint,boolean,bigint,text)', 'ba9475bb060323c469c0ca3e7fdf5583')
 ) expected(signature, body_hash) loop
  if (select md5(prosrc) from pg_proc where oid=to_regprocedure(predecessor.signature))
    is distinct from predecessor.body_hash then
   raise exception '0538 predecessor drift: %', predecessor.signature;
  end if;
 end loop;
end $migration$;

-- Single provider-data policy point. A future provider policy belongs here.
create function atum_private.google_data_allowed(p_owner uuid,p_provider text) returns boolean
language sql stable set search_path=pg_catalog,pg_temp as $$
 select true
$$;
revoke all on function atum_private.google_data_allowed(uuid,text)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create or replace function atum_private.agent_runtime_google_refusal(p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.google_main_agent(p_owner,p_agent) then return 'not_eligible'; end if;
 if coalesce((select s.gates from atum_private.agent_source_gates s where s.owner=p_owner),
     atum_private.agent_source_gate_default())->>'google' is distinct from 'true' then return 'not_eligible'; end if;
 perform 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent
   and runtime='hermes' and state='active' for share;
 if not found then return 'not_eligible'; end if;
 if exists(select 1 from atum_private.provider_connections pc
    where pc.owner=p_owner and pc.state='connected'
      and not atum_private.google_data_allowed(p_owner,pc.provider)) then return 'not_eligible'; end if;
 return null;
end $$;

-- Compatibility for older hosts. Keep binding and image checks, but no witness
-- publication or latch is needed to use the owner's connection.
create or replace function atum.host_google_route(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_image text,p_route_url text,p_route_digest text,p_publish boolean)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if r->>'image' is distinct from p_image then raise exception 'runtime_binding_invalid'; end if;
 return atum_private.agent_runtime_google_refusal(p_owner,p_agent) is null
   and atum_private.google_data_allowed(p_owner,'atum_nguyet_thuc_zdr');
end $$;

create or replace function atum_private.google_protected_route_available() returns boolean
language sql security invoker set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.google_model_routes
   where enabled and providers=array['atum_nguyet_thuc_zdr'])
  and exists(select 1 from atum_private.provider_connection_policy
   where provider='atum_nguyet_thuc_zdr' and atum_private.google_data_allowed(null,provider));
$$;

create or replace function atum_private.agent_runtime_google_prepare(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t jsonb:=atum_private.agent_runtime_host_term(p_credential); v_reason text; c atum_private.google_connections;
begin
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||(t->>'agent'),0));
  v_reason:=atum_private.agent_runtime_google_refusal((t->>'owner')::uuid,(t->>'agent')::uuid);
  if v_reason is not null then raise exception 'matrix_denied' using detail=v_reason; end if;
  select * into c from atum_private.google_connections where owner=(t->>'owner')::uuid and state='ready' for share;
  if not found then raise exception 'matrix_denied' using detail='not_connected'; end if;
  return jsonb_build_object('ownerPrincipal',t->'owner','agentPrincipal',t->'agent','revision',c.revision,
    'refreshCiphertext',c.refresh_ciphertext,'keyVersion',c.key_version,'scopes',to_jsonb(c.scopes),'latchedAt',0);
end $$;

create or replace function atum.google_mcp_prepare(p_owner uuid,p_agent uuid,p_request uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.google_connections;
begin
 if p_request is null then raise exception 'matrix_invalid'; end if;
 if not atum_private.cloud_owner_serial(p_owner) then
  raise exception 'matrix_denied' using errcode='42501';
 end if;
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 if atum_private.agent_runtime_google_refusal(p_owner,p_agent) is not null then
  raise exception 'matrix_denied' using errcode='42501',detail='not_eligible';
 end if;
 select * into c from atum_private.google_connections where owner=p_owner and state='ready' for share;
 if not found then raise exception 'matrix_denied' using detail='not_connected'; end if;
 return jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'revision',c.revision,
   'refreshCiphertext',c.refresh_ciphertext,'keyVersion',c.key_version,'scopes',to_jsonb(c.scopes),'latchedAt',0);
end $$;

-- 0493 supplies the current model and relay identity after the host binding
-- check. Historical latches no longer alter the effective selection.
create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 return atum.host_model_selection_pre_0503(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
end $$;

create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_media text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare policy jsonb; model jsonb; answer jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if p_media is null or p_media not in ('image','video','video_generate') then raise exception 'runtime_invalid'; end if;
 if p_media='video_generate' and not atum_private.video_consent_current(p_owner) then
  raise exception 'video_consent_required' using errcode='42501';
 end if;
 policy:=(atum_private.host_media_policy()-'protectedRouting')||jsonb_build_object('policyVersion','2026-11-17.1');
 select value into model from jsonb_array_elements(policy->'models')
  where value->>'alias'=policy->'mediaModels'->>p_media;
 if model is null then raise exception 'media_policy_unavailable'; end if;
 answer:=jsonb_build_object('provider','openrouter','model',model->>'alias',
  'providerModel',model->>'providerModel','inputModalities',model->'inputModalities',
  'outputModalities',model->'outputModalities','mediaModels',policy->'mediaModels','mediaPolicy',policy);
 if p_media='video_generate' then
  insert into atum_private.video_generation_demand values(p_owner,clock_timestamp())
  on conflict(owner) do update set requested_at=excluded.requested_at;
  answer:=answer||jsonb_build_object('keyPurpose','video');
 end if;
 return answer;
end $$;

create or replace function atum_private.host_media_allowed(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 return true;
end $$;

create or replace function atum_private.video_funding_current(p_owner uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.video_consent_current(p_owner) and exists(select 1 from atum_private.agent_runtime r
 where r.owner=p_owner and r.runtime='hermes' and r.state='active' and r.desired='running'
) and exists(
 select 1 from atum_private.video_generation_demand where owner=p_owner and requested_at>clock_timestamp()-interval '30 minutes')
$$;

-- Keep connection, generation and in-flight receipt checks for the old SSH
-- relay. Only legacy requests already carrying a confirmation consult 0502.
create or replace function atum.host_chatgpt_relay(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_invocation uuid,p_connection uuid,p_revision bigint,
 p_google boolean,p_confirmation bigint,p_action text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.chatgpt_relays; a atum_private.chatgpt_relay_admissions; c jsonb;
 v_model text; v_effort text;
begin
 if p_action not in ('admit','check','complete','release') or p_action is null or p_invocation is null then raise exception 'matrix_invalid'; end if;
 -- Serialize admission with the committed revoke fence.
 perform pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||p_owner::text,159));
 select * into a from atum_private.chatgpt_relay_admissions where invocation=p_invocation for update;
 if p_action='release' then
  if a.owner is distinct from p_owner or a.agent is distinct from p_agent or a.generation is distinct from p_generation then raise exception 'runtime_binding_invalid'; end if;
  if a.computer is distinct from p_computer or a.incarnation is distinct from p_incarnation
   or not exists(select 1 from atum_private.agent_runtime_hosts where computer=p_computer and incarnation=p_incarnation and digest=p_digest)
   then raise exception 'runtime_host_denied'; end if;
  update atum_private.chatgpt_relay_admissions set finished=true where invocation=p_invocation;
  return '{}'::jsonb;
 end if;
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if not exists(select 1 from atum.principals p join atum_private.cloud_enrollments e on e.owner=p.id
  where p.id=p_owner and p.kind='human' and p.state='active' and e.agent=p_agent and e.kind='cloud' and e.state='active')
  then raise exception 'runtime_ineligible'; end if;
 if p_google and exists(select 1 from atum_private.provider_training_confirmations where owner=p_owner and pending_revoke is not null)
  then raise exception 'subscription_revoked'; end if;
 select * into r from atum_private.chatgpt_relays where owner=p_owner for share;
 if r.state is distinct from 'enabled' or r.migrated_at is not null then raise exception 'subscription_relay_unavailable'; end if;
 if r.connection_id is distinct from p_connection or r.revision is distinct from p_revision then raise exception 'subscription_connection_changed'; end if;
 select model,effort into v_model,v_effort from atum_private.matrix_chatgpt_model_choices where owner=p_owner and agent=p_agent for share;
 if not found or not exists(select 1 from atum_private.chatgpt_relay_models where owner=p_owner and device_service_id=r.device_service_id and model=v_model)
  then raise exception 'subscription_relay_unavailable'; end if;
 if p_google is null then raise exception 'subscription_revoked'; end if;
 if p_google then c:=atum_private.training_confirmation_json(p_owner); end if;
 if p_google and (not (c->>'current')::boolean or (c->>'revision')::bigint is distinct from p_confirmation)
  then raise exception 'subscription_revoked'; end if;
 if not p_google and p_confirmation is not null then raise exception 'matrix_invalid'; end if;
 if p_action='admit' then
  if a.invocation is not null then raise exception 'idempotency_conflict'; end if;
  begin
   insert into atum_private.chatgpt_relay_admissions values(p_invocation,p_owner,p_agent,p_generation,p_computer,p_incarnation,p_connection,p_revision,
    p_confirmation,p_google,v_model,v_effort,clock_timestamp()+interval '75 seconds',false) returning * into a;
  exception when unique_violation then raise exception 'idempotency_conflict';
  end;
 else
  if a.invocation is not null and a.expires_at<=clock_timestamp() then raise exception 'subscription_relay_expired'; end if;
  if a.invocation is null or a.finished
   or (a.owner,a.agent,a.generation,a.connection_id,a.relay_revision,a.confirmation_revision,a.google_latched,a.model,a.effort)
    is distinct from (p_owner,p_agent,p_generation,p_connection,p_revision,p_confirmation,p_google,v_model,v_effort)
   then raise exception 'subscription_revoked'; end if;
 end if;
 if p_action='complete' then update atum_private.chatgpt_relay_admissions set finished=true where invocation=p_invocation; end if;
 return jsonb_build_object('owner',p_owner,'agent',p_agent,'generation',p_generation,'invocation_id',p_invocation,
  'device_service_id',r.device_service_id,'connection_id',r.connection_id,'relay_revision',r.revision,
  'chatgpt_google_revision',p_confirmation,'model',v_model,'effort',v_effort,
  'expires_at',floor(extract(epoch from a.expires_at)*1000)::bigint);
end $$;

commit;
