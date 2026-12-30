-- The owner pilot shares the subscription choice and credential lifecycle; native S2 owns inference.
begin;

-- Refuse to overwrite a predecessor that has changed since 0557 was prepared.
do $migration$
declare predecessor record;
begin
 for predecessor in select * from (values
   ('atum_private.google_data_allowed(uuid,text)', '5eb8c3698519959e619ea1bc9d91f91d'),
   ('atum_private.agent_runtime_google_refusal(uuid,uuid)', 'e44701a6e15c157f79eaee48753d8262'),
   ('atum_private.provider_connection_status_json(uuid)', 'c627885286e1b261c50f45dbc3af31d8'),
   ('atum.provider_connection_connect(uuid,jsonb)', '647c5ced5543ebddb34759a5aae52429'),
   ('atum.provider_connection_revoke(uuid,jsonb)', '7364ac4c2740287a2dc5d4863bf5a63b'),
   ('atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb)', '5174c5497f7fd7dcbdf0b116e41ba914'),
   ('atum_private.matrix_model_apply_grant(jsonb,uuid)', '4752701226b028ad473793cd808d53df'),
   ('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)', '841fbde4c5c7a439d08a9577824c89fe')
 ) expected(signature, body_hash) loop
  if (select md5(prosrc) from pg_proc where oid=to_regprocedure(predecessor.signature))
    is distinct from predecessor.body_hash then
   raise exception '0557 predecessor drift: %', predecessor.signature;
  end if;
 end loop;
end $migration$;

alter table atum_private.provider_connections
  drop constraint provider_connections_provider_check,
  add constraint provider_connections_provider_check check (provider in ('opencode_go','openai_codex','openrouter_free')),
  add column key_hash text check (key_hash is null or (provider='openrouter_free' and key_hash ~ '^[a-f0-9]{64}$'));
alter table atum_private.provider_connection_audit
  drop constraint provider_connection_audit_provider_check,
  add constraint provider_connection_audit_provider_check check (provider in ('opencode_go','openai_codex','openrouter_free'));
alter table atum_private.provider_connection_models
  drop constraint provider_connection_models_provider_check,
  drop constraint provider_connection_models_model_check,
  add constraint provider_connection_models_provider_check check (provider in ('opencode_go','openrouter_free')),
  add constraint provider_connection_models_model_check check (model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}(:free)?$');
alter table atum_private.matrix_subscription_model_choices
  drop constraint matrix_subscription_model_choices_provider_check,
  drop constraint matrix_subscription_model_choices_model_check,
  add constraint matrix_subscription_model_choices_provider_check check (provider in ('opencode_go','openrouter_free')),
  add constraint matrix_subscription_model_choices_model_check check (model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}(:free)?$');

insert into atum_private.provider_connection_models
  (provider,model,display_name,efforts,default_effort,context_tokens,output_tokens,sort_order)
values
  ('openrouter_free','nvidia/nemotron-3-ultra-550b-a55b:free','Nemotron Ultra','[]','medium',200000,16384,10),
  ('openrouter_free','nvidia/nemotron-3.5-super-vl:free','Nemotron Super VL','[]','medium',200000,16384,20),
  ('openrouter_free','google/gemma-4-31b-it:free','Gemma 4','[]','medium',200000,16384,30);

-- 0538 permits every eligible assistant on a Google-connected account to read
-- Google. With no per-agent read history in that contract, treat an existing
-- connection record as possible protected history for the pilot.
create function atum_private.atum_free_eligible(p_owner uuid,p_agent uuid) returns boolean
language sql stable set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent
    and e.kind='cloud' and e.state='active')
  and exists(select 1 from atum_private.agent_runtime r where r.owner=p_owner and r.agent=p_agent
    and r.runtime='hermes' and r.state='active' and r.desired='running')
  and not exists(select 1 from atum_private.google_agent_latches l where l.owner=p_owner and l.agent=p_agent)
  and not exists(select 1 from atum_private.google_connections g where g.owner=p_owner)
$$;

create or replace function atum_private.google_data_allowed(p_owner uuid,p_provider text) returns boolean
language sql stable set search_path=pg_catalog,pg_temp as $$
  select p_provider is distinct from 'openrouter_free'
$$;

create or replace function atum_private.agent_runtime_google_refusal(p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.google_main_agent(p_owner,p_agent) then return 'not_eligible'; end if;
 if coalesce((select s.gates from atum_private.agent_source_gates s where s.owner=p_owner),
     atum_private.agent_source_gate_default())->>'google' is distinct from 'true' then return 'not_eligible'; end if;
 perform 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent
   and runtime='hermes' and state='active' for share;
 if not found then return 'not_eligible'; end if;
 if not atum_private.google_data_allowed(p_owner,(select s.provider
   from atum_private.matrix_subscription_model_choices s where s.owner=p_owner and s.agent=p_agent))
 then return 'not_eligible'; end if;
 return null;
end $$;

create function atum_private.provider_connection_status_json(p_owner uuid,p_provider text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.provider_connections; models jsonb; v_revision bigint;
begin
  select * into c from atum_private.provider_connections
    where owner=p_owner and provider=p_provider;
  select coalesce(jsonb_agg(jsonb_build_object(
      'id',m.model,'displayName',m.display_name,'efforts',m.efforts,
      'defaultEffort',m.default_effort,'contextBudget',m.context_tokens,
      'outputBudget',m.output_tokens) order by m.sort_order,m.model),'[]'::jsonb)
    into models
    from atum_private.provider_connection_models m
    where m.provider=p_provider and m.active;
  v_revision:=coalesce(c.revision,0);
  return jsonb_build_object(
    'profile','atum.provider-connections/1',
    'revision',v_revision,
    'connections',jsonb_build_array(jsonb_build_object(
      'provider',p_provider,
      'state',case when c.state='connected' then 'connected' else 'disconnected' end,
      'revision',v_revision,
      'models',models,
      'modelPolicy',case when c.state='connected' then 'subscription' else 'none' end)
      || case when c.state='connected' then jsonb_build_object(
        'connectedAt',floor(extract(epoch from c.connected_at)*1000)::bigint,
        'keyVersion',c.key_version) else '{}'::jsonb end
      || case when c.key_hash is not null then jsonb_build_object('keyHash',c.key_hash) else '{}'::jsonb end
      || case when p_provider='openrouter_free' then jsonb_build_object('eligibleAgents',coalesce(
        (select jsonb_agg(e.agent order by e.agent) from atum_private.cloud_enrollments e
          where e.owner=p_owner and atum_private.atum_free_eligible(p_owner,e.agent)), '[]'::jsonb))
        else '{}'::jsonb end));
end $$;

create or replace function atum_private.provider_connection_status_json(p_owner uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.provider_connection_status_json(p_owner,'opencode_go')
$$;

create function atum.provider_connection_status(p_owner uuid,p_provider text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_provider is distinct from 'openrouter_free' then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  return atum_private.provider_connection_status_json(p_owner,p_provider);
end $$;

create or replace function atum.provider_connection_connect(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_provider text:=p_input->>'provider'; prior atum_private.provider_connection_requests; current_revision bigint;
  v_request uuid; v_hash text; v_now timestamptz:=clock_timestamp(); result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from (case when v_provider='openrouter_free'
        then array['keyHash','keyVersion','profile','provider','requestId','secretCiphertext']
        else array['keyVersion','profile','provider','requestId','secretCiphertext'] end)
    or (v_provider='openrouter_free' and coalesce(p_input->>'keyHash','') !~ '^[a-f0-9]{64}$')
    or p_input->>'profile'<>'atum.provider-connections/1'
    or coalesce(v_provider,'') not in ('opencode_go','openrouter_free')
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or coalesce(p_input->>'secretCiphertext','') !~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]+$'
    or length(p_input->>'secretCiphertext')>16384
    or jsonb_typeof(p_input->'keyVersion')<>'number'
    or coalesce(p_input->>'keyVersion','') !~ '^[1-9][0-9]{0,8}$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('atum.provider-connections:'||p_owner::text,335));
  select * into prior from atum_private.provider_connection_requests
    where owner=p_owner and request_id=v_request;
  if found then
    if atum_private.cloud_digest_equal(prior.request_hash,v_hash) then return prior.result; end if;
    raise exception 'request_conflict' using errcode='PT409';
  end if;
  select revision into current_revision from atum_private.provider_connections
    where owner=p_owner and provider=v_provider for update;
  insert into atum_private.provider_connections(
      owner,provider,revision,state,secret_ciphertext,key_version,connected_at,revoked_at,key_hash)
    values(p_owner,v_provider,coalesce(current_revision,0)+1,'connected',
      p_input->>'secretCiphertext',(p_input->>'keyVersion')::integer,v_now,null,p_input->>'keyHash')
    on conflict(owner,provider) do update set
      revision=atum_private.provider_connections.revision+1,state='connected',
      secret_ciphertext=excluded.secret_ciphertext,key_version=excluded.key_version,
      connected_at=excluded.connected_at,key_hash=excluded.key_hash,revoked_at=null,updated_at=v_now;
  insert into atum_private.provider_connection_audit(owner,provider,action,request_id,revision)
    select p_owner,v_provider,'connect',v_request,revision from atum_private.provider_connections
    where owner=p_owner and provider=v_provider;
  result:=atum_private.provider_connection_status_json(p_owner,v_provider);
  insert into atum_private.provider_connection_requests(owner,request_id,request_hash,result)
    values(p_owner,v_request,v_hash,result);
  return result;
end $$;

create or replace function atum.provider_connection_revoke(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_provider text:=p_input->>'provider'; prior atum_private.provider_connection_requests; c atum_private.provider_connections;
  v_request uuid; v_hash text; v_expected bigint; result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['expectedRevision','profile','provider','requestId']::text[]
    or p_input->>'profile'<>'atum.provider-connections/1'
    or coalesce(v_provider,'') not in ('opencode_go','openrouter_free')
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  v_expected:=(p_input->>'expectedRevision')::bigint;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('atum.provider-connections:'||p_owner::text,335));
  select * into prior from atum_private.provider_connection_requests
    where owner=p_owner and request_id=v_request;
  if found then
    if atum_private.cloud_digest_equal(prior.request_hash,v_hash) then return prior.result; end if;
    raise exception 'request_conflict' using errcode='PT409';
  end if;
  select * into c from atum_private.provider_connections
    where owner=p_owner and provider=v_provider for update;
  if not found or c.state<>'connected' then raise exception 'not_connected'; end if;
  if c.revision<>v_expected then
    return jsonb_build_object('_providerConnectionError',
      jsonb_build_object('reason','revision_conflict','revision',c.revision));
  end if;
  update atum_private.provider_connections set revision=revision+1,state='revoked',
    secret_ciphertext=null,key_version=null,connected_at=null,revoked_at=clock_timestamp(),
    updated_at=clock_timestamp()
    where owner=p_owner and provider=v_provider;
  insert into atum_private.provider_connection_audit(owner,provider,action,request_id,revision)
    values(p_owner,v_provider,'revoke',v_request,c.revision+1);
  result:=atum_private.provider_connection_status_json(p_owner,v_provider);
  insert into atum_private.provider_connection_requests(owner,request_id,request_hash,result)
    values(p_owner,v_request,v_hash,result);
  return result;
end $$;

create or replace function atum.matrix_model_destination_write_pre_0336(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; candidate atum_private.matrix_model_catalog;
  gate jsonb; v_request uuid; expected bigint; fingerprint text; ch jsonb; v_dest text; v_source text;
  v_model text; v_effort text; denial text; result jsonb; c atum_private.provider_connections;
  m atum_private.provider_connection_models;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
       is distinct from array['choice','expectedRevision','policyDigest','profile','requestId']
    or p_input->>'profile' not in ('atum.model-choice/1.3','atum.model-choice/1.4')
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or coalesce(p_input->>'policyDigest','') !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'choice')<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input->'choice') k)
       is distinct from array['destination','effort','model','source']
    or jsonb_typeof(p_input->'choice'->'destination') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'source') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'model') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'effort') is distinct from 'string'
  then raise exception 'matrix_invalid'; end if;
  ch:=p_input->'choice';
  v_dest:=ch->>'destination'; v_source:=ch->>'source'; v_model:=ch->>'model'; v_effort:=ch->>'effort';
  if not (v_dest='cloud' or v_dest ~ '^mac:[A-Za-z0-9_-]{1,128}$')
    or not (v_source in ('atum','chatgpt_plan','opencode_go','openrouter_free') or v_source ~ '^own_key:[a-z0-9][a-z0-9_-]{0,71}$')
    or v_effort not in ('low','medium','high','max')
    -- Cloud is Atum-billed or the owner's OpenCode Go subscription; ChatGPT-plan and own-key
    -- sources stay local to a Mac.
    or (v_dest='cloud' and v_source not in ('atum','opencode_go','openrouter_free'))
    or (v_source='opencode_go' and (v_dest<>'cloud' or v_model !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'
      or v_effort='max'))
    or (v_source='atum' and (v_model !~ '^[a-z0-9][a-z0-9-]{0,39}$' or v_effort='max'))
    or (v_source='openrouter_free' and (v_dest<>'cloud' or v_effort<>'medium' or v_model !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}:free$'))
    or (v_source not in ('atum','opencode_go','openrouter_free') and v_model !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$')
  then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  expected:=(p_input->>'expectedRevision')::bigint;
  fingerprint:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  gate:=atum_private.matrix_model_destination_gate(p_owner,p_agent,v_request,fingerprint,expected);
  if gate is not null then return coalesce(gate->'_replay',gate); end if;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if not found then raise exception 'unavailable'; end if;
  if not atum_private.cloud_digest_equal(mp.policy_digest,p_input->>'policyDigest') then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','policy_changed','policyDigest',mp.policy_digest));
  end if;

  if v_source='atum' then
    select * into candidate from atum_private.matrix_model_catalog where alias=v_model and active for share;
    if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','model_unavailable')); end if;
    if not candidate.efforts @> jsonb_build_array(v_effort) then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','effort_unavailable'));
    end if;
  elsif v_source in ('opencode_go','openrouter_free') then
    if v_source='openrouter_free' then
      perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
      if not atum_private.atum_free_eligible(p_owner,p_agent) then
        return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','data_restricted'));
      end if;
    end if;
    select * into c from atum_private.provider_connections
      where owner=p_owner and provider=v_source and state='connected' for share;
    if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','not_connected')); end if;
    select * into m from atum_private.provider_connection_models
      where provider=v_source and model=v_model and active for share;
    if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','model_unavailable')); end if;
    if not (m.efforts @> jsonb_build_array(v_effort) or (m.efforts='[]'::jsonb and v_effort='medium')) then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','effort_unavailable'));
    end if;
  end if;

  if v_source in ('opencode_go','openrouter_free') then
    insert into atum_private.matrix_subscription_model_choices(
        owner,agent,provider,model,effort,connection_revision)
      values(p_owner,p_agent,v_source,v_model,v_effort,c.revision)
      on conflict(owner,agent) do update set provider=excluded.provider,model=excluded.model,
        effort=excluded.effort,connection_revision=excluded.connection_revision,updated_at=clock_timestamp();
  elsif v_dest='cloud' then
    -- Exactly the 1.1 write's refusal: dispatch aliases, enrolment, entitlement and consent.
    denial:=atum_private.matrix_model_eligibility(p_owner,p_agent,candidate.alias,candidate.alias);
    if denial is not null then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason',case denial
        when 'entitlement_required' then denial when 'consent_required' then denial when 'cost_limit' then denial
        when 'data_restricted' then denial else 'model_unavailable' end));
    end if;
    -- The matrix_model_choices trigger advances the agent-wide revision and clears any
    -- subscription choice, so an Atum choice always wins once it is written explicitly.
    insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
      values(p_owner,p_agent,1,candidate.alias,v_effort,mp.policy_digest)
      on conflict(owner,agent) do update set revision=atum_private.matrix_model_choices.revision+1,
        model=excluded.model,effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
  else
    perform 1 from atum_private.device_services s
      where s.owner_principal=p_owner and s.state='active' and 'mac:'||s.device_service_id::text=v_dest;
    if not found then raise exception 'matrix_not_found'; end if;
    insert into atum_private.matrix_model_destination_choices(owner,agent,destination,source,model,effort,policy_digest)
      values(p_owner,p_agent,v_dest,v_source,v_model,v_effort,mp.policy_digest)
      on conflict(owner,agent,destination) do update set source=excluded.source,model=excluded.model,
        effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
    insert into atum_private.matrix_model_destination_state(owner,agent,revision) values(p_owner,p_agent,1)
      on conflict(owner,agent) do update
        set revision=atum_private.matrix_model_destination_state.revision+1,updated_at=clock_timestamp();
  end if;
  result:=atum_private.matrix_model_destination_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_model_destination_requests(owner,request_id,agent,request_hash,result)
    values(p_owner,v_request,p_agent,fingerprint,result);
  return result;
end $$;

create or replace function atum_private.matrix_model_apply_grant(p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; unattended boolean; resolved jsonb;
begin
  select * into strict g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  if exists(select 1 from atum_private.matrix_subscription_model_choices
    where owner=g.owner and agent=g.agent and provider='openrouter_free') then
    raise exception 'matrix_denied' using detail='native_s2_required';
  end if;
  if exists(select 1 from atum_private.matrix_chatgpt_model_choices where owner=g.owner and agent=g.agent)
    or exists(select 1 from atum_private.matrix_subscription_model_choices where owner=g.owner and agent=g.agent) then
    unattended:=exists(select 1 from atum_private.cloud_occurrences where id=p_invocation)
      or exists(select 1 from atum_private.cloud_agent_queue q join atum.matrix_invocations i on i.fence=p_invocation
        where q.agent_principal=g.agent and q.room_id=i.room and q.event_id=i.event and q.origin_kind='schedule');
    if unattended then return atum_private.matrix_model_apply_managed_fallback(p_result,p_invocation,'unattended'); end if;
    resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
    if resolved->>'state' is distinct from 'active' then
      return atum_private.matrix_model_apply_managed_fallback(p_result,p_invocation,'subscription_unavailable');
    end if;
  end if;
  return atum_private.matrix_model_apply_grant_pre_0433(p_result,p_invocation);
end $$;

create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare choice atum_private.matrix_subscription_model_choices;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into choice from atum_private.matrix_subscription_model_choices
  where owner=p_owner and agent=p_agent and provider='openrouter_free' for share;
 if found then
   perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
   if not atum_private.atum_free_eligible(p_owner,p_agent) then
     raise exception 'runtime_ineligible' using errcode='42501';
   end if;
   if not exists(select 1 from atum_private.provider_connections c
      where c.owner=p_owner and c.provider='openrouter_free' and c.state='connected') then
     raise exception 'runtime_ineligible' using errcode='42501';
   end if;
   return jsonb_build_object('provider','openrouter_free','model',choice.model,'effort',choice.effort);
 end if;
 return atum.host_model_selection_pre_0503(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
end $$;

-- Shell calls this only after the existing supervisor binding admission. A
-- disconnected connection leaves the selected agent paused until reconnect or switch.
create function atum.provider_openrouter_free_borrow(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.provider_connections;
begin
  if not atum_private.atum_free_eligible(p_owner,p_agent) or not exists(
    select 1 from atum_private.matrix_subscription_model_choices
      where owner=p_owner and agent=p_agent and provider='openrouter_free'
  ) then return jsonb_build_object('state','disconnected'); end if;

  select * into c from atum_private.provider_connections
    where owner=p_owner and provider='openrouter_free' and state='connected' for share;
  if not found then return jsonb_build_object('state','disconnected'); end if;
  return jsonb_build_object('sealed',c.secret_ciphertext,'revision',c.revision);
end $$;

revoke all on function atum_private.atum_free_eligible(uuid,uuid),
  atum_private.provider_connection_status_json(uuid,text),atum.provider_connection_status(uuid,text),
  atum.provider_openrouter_free_borrow(uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.provider_connection_status(uuid,text),
  atum.provider_openrouter_free_borrow(uuid,uuid) to service_role;
commit;
