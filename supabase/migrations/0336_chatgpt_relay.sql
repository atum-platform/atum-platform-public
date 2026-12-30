-- 0336: ChatGPT-plan relay through one owner Mac (account-wide subscriptions R2).
--
-- OAuth access/refresh material never enters this database or any platform process. The row below
-- selects one already-enrolled owner device service and stores only safe model metadata. Cloud
-- dispatch binds a zero-Proton grant to that device and relay revision; the controller turns it
-- into a controller-signed, single-use <=60 second device capability. Offline/disabled/revoked is
-- unavailable and never falls back to an Atum-billed grant.
-- Contracts: atum.chatgpt-relay/1, atum.model-choice/1.5, atum.cloud-execution/1.14.
begin;

do $$ begin
  if to_regclass('atum_private.device_services') is null
    or to_regclass('atum_private.provider_connections') is null
    or to_regclass('atum_private.cloud_model_grants') is null then
    raise exception '0336 refused: device services and 0335 provider connections are required';
  end if;
  if to_regprocedure('atum_private.matrix_model_grant_resolve(uuid,uuid)') is null
    or to_regprocedure('atum_private.matrix_model_apply_grant(jsonb,uuid)') is null
    or to_regprocedure('atum_private.matrix_model_destination_snapshot(uuid,uuid)') is null
    or to_regprocedure('atum.matrix_model_destination_write(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)') is null then
    raise exception '0336 refused: predecessor functions are missing';
  end if;
end $$;

create table atum_private.chatgpt_relays (
  owner uuid primary key references atum.principals(id) on delete restrict,
  device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  revision bigint not null check(revision between 1 and 9007199254740991),
  state text not null check(state in ('enabled','disabled')),
  selected_at timestamptz,
  disabled_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  check((state='enabled')=(device_service_id is not null)),
  check((state='enabled')=(selected_at is not null)),
  check((state='disabled')=(disabled_at is not null))
);

create table atum_private.chatgpt_relay_models (
  owner uuid not null references atum.principals(id) on delete cascade,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  model text not null check(model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  display_name text not null check(length(display_name) between 1 and 120),
  efforts jsonb not null check(jsonb_typeof(efforts)='array' and jsonb_array_length(efforts) between 0 and 3
    and efforts <@ '["low","medium","high"]'::jsonb),
  default_effort text not null check(default_effort in ('low','medium','high')),
  context_tokens integer not null check(context_tokens between 1 and 2000000),
  output_tokens integer not null check(output_tokens between 1 and 200000),
  sort_order smallint not null check(sort_order between 0 and 32767),
  primary key(owner,model)
);

create table atum_private.chatgpt_relay_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request_id uuid not null,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner,request_id)
);
create index chatgpt_relay_requests_retention on atum_private.chatgpt_relay_requests(created_at);

create table atum_private.chatgpt_relay_audit (
  id bigint generated always as identity primary key,
  owner uuid not null references atum.principals(id) on delete cascade,
  action text not null check(action in ('enable','transfer','disable','erase')),
  request_id uuid,
  device_service_id uuid,
  revision bigint check(revision is null or revision between 1 and 9007199254740991),
  model_count integer check(model_count is null or model_count between 0 and 64),
  created_at timestamptz not null default clock_timestamp()
);
create index chatgpt_relay_audit_owner_created on atum_private.chatgpt_relay_audit(owner,created_at desc);

create table atum_private.matrix_chatgpt_model_choices (
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  model text not null check(model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  effort text not null check(effort in ('low','medium','high')),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner,agent)
);

alter table atum_private.chatgpt_relays enable row level security;
alter table atum_private.chatgpt_relay_models enable row level security;
alter table atum_private.chatgpt_relay_requests enable row level security;
alter table atum_private.chatgpt_relay_audit enable row level security;
alter table atum_private.matrix_chatgpt_model_choices enable row level security;
revoke all on atum_private.chatgpt_relays,atum_private.chatgpt_relay_models,
  atum_private.chatgpt_relay_requests,atum_private.chatgpt_relay_audit,
  atum_private.matrix_chatgpt_model_choices
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

alter table atum_private.cloud_model_grants
  drop constraint cloud_model_grants_model_source_check,
  drop constraint cloud_model_grants_subscription_shape,
  drop constraint cloud_model_grants_subscription_zero_protons,
  add column relay_device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  add column relay_revision bigint check(relay_revision is null or relay_revision between 1 and 9007199254740991),
  add constraint cloud_model_grants_model_source_check check(model_source in ('atum','opencode_go','chatgpt_plan')),
  add constraint cloud_model_grants_subscription_shape check(
    (model_source='opencode_go')=(subscription_model is not null and subscription_connection_revision is not null)
    and (model_source='chatgpt_plan')=(relay_device_service_id is not null and relay_revision is not null)
    and (model_source<>'chatgpt_plan' or subscription_model is not null)
    and (model_source<>'chatgpt_plan' or subscription_connection_revision is null)
    and (model_source<>'opencode_go' or relay_device_service_id is null and relay_revision is null)
    and (model_source<>'atum' or subscription_model is null and subscription_connection_revision is null
      and relay_device_service_id is null and relay_revision is null)),
  add constraint cloud_model_grants_subscription_zero_protons
    check((model_source in ('opencode_go','chatgpt_plan'))=(model_max_turn_micro_protons=0));

create function atum_private.chatgpt_relay_catalog_digest(p_owner uuid) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select encode(extensions.digest(convert_to(coalesce(string_agg(
    model||':'||context_tokens::text||':'||output_tokens::text,',' order by model),''),'utf8'),'sha256'),'hex')
  from atum_private.chatgpt_relay_models where owner=p_owner
$$;

create function atum_private.chatgpt_relay_status_json(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.chatgpt_relays; models jsonb;
begin
  select * into r from atum_private.chatgpt_relays where owner=p_owner;
  select coalesce(jsonb_agg(jsonb_build_object('id',m.model,'displayName',m.display_name,
      'efforts',m.efforts,'defaultEffort',m.default_effort,'contextBudget',m.context_tokens,
      'outputBudget',m.output_tokens) order by m.sort_order,m.model),'[]'::jsonb)
    into models from atum_private.chatgpt_relay_models m where m.owner=p_owner;
  return jsonb_build_object('profile','atum.chatgpt-relay/1','revision',coalesce(r.revision,0),
    'state',case when r.state='enabled' then 'enabled' else 'disabled' end,'models',models)
    || case when r.state='enabled' then jsonb_build_object('deviceServiceId',r.device_service_id,
      'selectedAt',floor(extract(epoch from r.selected_at)*1000)::bigint) else '{}'::jsonb end;
end $$;

create function atum.chatgpt_relay_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  return atum_private.chatgpt_relay_status_json(p_owner);
end $$;

create function atum.chatgpt_relay_enable(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.chatgpt_relay_requests; current atum_private.chatgpt_relays;
  v_request uuid; v_device uuid; v_hash text; v_now timestamptz:=clock_timestamp(); result jsonb;
  item jsonb; ordinal integer:=0; ids text[]:='{}'; model_count integer;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['deviceServiceId','models','profile','requestId']::text[]
    or p_input->>'profile'<>'atum.chatgpt-relay/1'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F-]{36}$'
    or coalesce(p_input->>'deviceServiceId','') !~ '^[0-9a-fA-F-]{36}$'
    or jsonb_typeof(p_input->'models')<>'array'
    or jsonb_array_length(p_input->'models') not between 1 and 64
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  v_request:=(p_input->>'requestId')::uuid; v_device:=(p_input->>'deviceServiceId')::uuid;
  perform 1 from atum_private.device_services where owner_principal=p_owner
    and device_service_id=v_device and state='active' for share;
  if not found then raise exception 'matrix_not_found'; end if;
  for item in select value from jsonb_array_elements(p_input->'models') loop
    ordinal:=ordinal+1;
    if jsonb_typeof(item)<>'object'
      or (select array_agg(k order by k) from jsonb_object_keys(item) k)
        is distinct from array['contextBudget','defaultEffort','displayName','efforts','id','outputBudget']::text[]
      or coalesce(item->>'id','') !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'
      or length(item->>'displayName') not between 1 and 120
      or jsonb_typeof(item->'efforts')<>'array' or jsonb_array_length(item->'efforts')>3
      or exists(select 1 from jsonb_array_elements_text(item->'efforts') e where e not in ('low','medium','high'))
      or item->>'defaultEffort' not in ('low','medium','high')
      or coalesce(item->>'contextBudget','') !~ '^[1-9][0-9]{0,6}$'
      or (item->>'contextBudget')::integer>2000000
      or coalesce(item->>'outputBudget','') !~ '^[1-9][0-9]{0,5}$'
      or (item->>'outputBudget')::integer>200000
      or item->>'id'=any(ids)
    then raise exception 'matrix_invalid'; end if;
    ids:=array_append(ids,item->>'id');
  end loop;
  model_count:=cardinality(ids);
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('atum.chatgpt-relay:'||p_owner::text,336));
  select * into prior from atum_private.chatgpt_relay_requests where owner=p_owner and request_id=v_request;
  if found then
    if atum_private.cloud_digest_equal(prior.request_hash,v_hash) then return prior.result; end if;
    raise exception 'request_conflict' using errcode='PT409';
  end if;
  select * into current from atum_private.chatgpt_relays where owner=p_owner for update;
  update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,v_now)
    where owner=p_owner and model_source='chatgpt_plan' and stopped_at is null;
  insert into atum_private.chatgpt_relays(owner,device_service_id,revision,state,selected_at,disabled_at)
    values(p_owner,v_device,coalesce(current.revision,0)+1,'enabled',v_now,null)
    on conflict(owner) do update set device_service_id=excluded.device_service_id,
      revision=atum_private.chatgpt_relays.revision+1,state='enabled',selected_at=v_now,
      disabled_at=null,updated_at=v_now;
  delete from atum_private.chatgpt_relay_models where owner=p_owner;
  ordinal:=0;
  for item in select value from jsonb_array_elements(p_input->'models') loop
    ordinal:=ordinal+1;
    insert into atum_private.chatgpt_relay_models(owner,device_service_id,model,display_name,efforts,
      default_effort,context_tokens,output_tokens,sort_order)
    values(p_owner,v_device,item->>'id',item->>'displayName',item->'efforts',item->>'defaultEffort',
      (item->>'contextBudget')::integer,(item->>'outputBudget')::integer,ordinal);
  end loop;
  insert into atum_private.chatgpt_relay_audit(owner,action,request_id,device_service_id,revision,model_count)
    select p_owner,case when current.state='enabled' and current.device_service_id is distinct from v_device
      then 'transfer' else 'enable' end,v_request,v_device,revision,model_count
      from atum_private.chatgpt_relays where owner=p_owner;
  result:=atum_private.chatgpt_relay_status_json(p_owner);
  insert into atum_private.chatgpt_relay_requests(owner,request_id,request_hash,result)
    values(p_owner,v_request,v_hash,result);
  return result;
end $$;

create function atum.chatgpt_relay_disable(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.chatgpt_relay_requests; current atum_private.chatgpt_relays;
  v_request uuid; v_expected bigint; v_hash text; result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['expectedRevision','profile','requestId']::text[]
    or p_input->>'profile'<>'atum.chatgpt-relay/1'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F-]{36}$'
    or coalesce(p_input->>'expectedRevision','') !~ '^[1-9][0-9]{0,15}$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  v_request:=(p_input->>'requestId')::uuid; v_expected:=(p_input->>'expectedRevision')::bigint;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('atum.chatgpt-relay:'||p_owner::text,336));
  select * into prior from atum_private.chatgpt_relay_requests where owner=p_owner and request_id=v_request;
  if found then
    if atum_private.cloud_digest_equal(prior.request_hash,v_hash) then return prior.result; end if;
    raise exception 'request_conflict' using errcode='PT409';
  end if;
  select * into current from atum_private.chatgpt_relays where owner=p_owner for update;
  if not found or current.state<>'enabled' then raise exception 'not_connected'; end if;
  if current.revision<>v_expected then return jsonb_build_object('_chatgptRelayError',
    jsonb_build_object('reason','revision_conflict','revision',current.revision)); end if;
  update atum_private.chatgpt_relays set device_service_id=null,revision=revision+1,state='disabled',
    selected_at=null,disabled_at=clock_timestamp(),updated_at=clock_timestamp() where owner=p_owner;
  delete from atum_private.chatgpt_relay_models where owner=p_owner;
  update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
    where owner=p_owner and model_source='chatgpt_plan' and stopped_at is null;
  insert into atum_private.chatgpt_relay_audit(owner,action,request_id,device_service_id,revision,model_count)
    values(p_owner,'disable',v_request,current.device_service_id,current.revision+1,0);
  result:=atum_private.chatgpt_relay_status_json(p_owner);
  insert into atum_private.chatgpt_relay_requests(owner,request_id,request_hash,result)
    values(p_owner,v_request,v_hash,result);
  return result;
end $$;

create function atum.chatgpt_relay_erase(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare removed integer;
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  delete from atum_private.matrix_chatgpt_model_choices where owner=p_owner;
  delete from atum_private.chatgpt_relay_requests where owner=p_owner;
  delete from atum_private.chatgpt_relay_models where owner=p_owner;
  delete from atum_private.chatgpt_relays where owner=p_owner;
  get diagnostics removed=row_count;
  insert into atum_private.chatgpt_relay_audit(owner,action) values(p_owner,'erase');
  return jsonb_build_object('erased',removed>0);
end $$;

create function atum_private.matrix_chatgpt_choice_bump() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid; v_agent uuid;
begin
  if tg_op='DELETE' then v_owner:=old.owner;v_agent:=old.agent;else v_owner:=new.owner;v_agent:=new.agent;end if;
  insert into atum_private.matrix_model_destination_state(owner,agent,revision) values(v_owner,v_agent,1)
    on conflict(owner,agent) do update set revision=atum_private.matrix_model_destination_state.revision+1,
      updated_at=clock_timestamp();
  return null;
end $$;
create trigger matrix_chatgpt_choice_bump after insert or update or delete
  on atum_private.matrix_chatgpt_model_choices for each row execute function atum_private.matrix_chatgpt_choice_bump();

create function atum_private.matrix_chatgpt_choice_clear_others() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  delete from atum_private.matrix_subscription_model_choices where owner=new.owner and agent=new.agent;
  return new;
end $$;
create trigger matrix_chatgpt_choice_clear_others after insert or update
  on atum_private.matrix_chatgpt_model_choices for each row execute function atum_private.matrix_chatgpt_choice_clear_others();

create function atum_private.matrix_subscription_choice_clear_chatgpt() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin delete from atum_private.matrix_chatgpt_model_choices where owner=new.owner and agent=new.agent;return new;end $$;
create trigger matrix_subscription_choice_clear_chatgpt after insert or update
  on atum_private.matrix_subscription_model_choices for each row execute function atum_private.matrix_subscription_choice_clear_chatgpt();

create function atum_private.matrix_atum_choice_clear_chatgpt() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin delete from atum_private.matrix_chatgpt_model_choices where owner=new.owner and agent=new.agent;return new;end $$;
create trigger matrix_atum_choice_clear_chatgpt after insert or update
  on atum_private.matrix_model_choices for each row execute function atum_private.matrix_atum_choice_clear_chatgpt();

alter function atum_private.matrix_model_grant_resolve(uuid,uuid) rename to matrix_model_grant_resolve_pre_0336;
alter function atum_private.matrix_model_apply_grant(jsonb,uuid) rename to matrix_model_apply_grant_pre_0336;
alter function atum_private.matrix_model_destination_snapshot(uuid,uuid) rename to matrix_model_destination_snapshot_pre_0336;
alter function atum.matrix_model_destination_write(uuid,uuid,jsonb) rename to matrix_model_destination_write_pre_0336;
alter function atum.cloud_model_grant_check(text,uuid,text) rename to cloud_model_grant_check_pre_0336;

create function atum_private.matrix_model_grant_resolve(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.matrix_chatgpt_model_choices; r atum_private.chatgpt_relays;
  rm atum_private.chatgpt_relay_models; s atum_private.matrix_subscription_model_choices;
  pc atum_private.provider_connections; pm atum_private.provider_connection_models; digest text;
begin
  select * into c from atum_private.matrix_chatgpt_model_choices where owner=p_owner and agent=p_agent for share;
  if found then
    select * into r from atum_private.chatgpt_relays where owner=p_owner and state='enabled' for share;
    select * into rm from atum_private.chatgpt_relay_models where owner=p_owner and model=c.model;
    digest:=atum_private.chatgpt_relay_catalog_digest(p_owner);
    if r.owner is null or rm.model is null or rm.device_service_id<>r.device_service_id
      or not exists(select 1 from atum_private.device_services d where d.device_service_id=r.device_service_id
        and d.owner_principal=p_owner and d.state='active') then
      return jsonb_build_object('profile','atum.model-grant/1','state','unavailable',
        'reason','provider_unavailable','source','chatgpt_plan','policyDigest',digest);
    end if;
    return jsonb_build_object('profile','atum.model-grant/1','state','active','source','chatgpt_plan',
      'alias',c.model,'model',c.model,'effort',c.effort,'policyDigest',digest,
      'contextBudget',rm.context_tokens,'outputBudget',rm.output_tokens,'maxTurnMicroProtons',0,
      'relayRevision',r.revision,'relayDeviceServiceId',r.device_service_id);
  end if;
  select * into s from atum_private.matrix_subscription_model_choices where owner=p_owner and agent=p_agent for share;
  if found then
    digest:=atum_private.provider_connection_catalog_digest(s.provider);
    select * into pc from atum_private.provider_connections where owner=p_owner and provider=s.provider for share;
    select * into pm from atum_private.provider_connection_models where provider=s.provider and model=s.model and active;
    if pc.state is distinct from 'connected' or pc.revision<>s.connection_revision or pm.model is null then
      return jsonb_build_object('profile','atum.model-grant/1','state','unavailable',
        'reason','provider_unavailable','source',s.provider,'policyDigest',digest);
    end if;
    return jsonb_build_object('profile','atum.model-grant/1','state','active','source',s.provider,
      'connectionId',s.provider,'alias',s.model,'model',s.model,'effort',s.effort,'policyDigest',digest,
      'contextBudget',pm.context_tokens,'outputBudget',pm.output_tokens,'maxTurnMicroProtons',0,
      'connectionRevision',pc.revision);
  end if;
  return atum_private.matrix_model_grant_resolve_pre_0336(p_owner,p_agent);
end $$;

create function atum_private.matrix_model_apply_grant(p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; changed integer;
begin
  if p_result is null or jsonb_typeof(p_result)<>'object' or p_result#>'{grants,model}' is null then raise exception 'unavailable'; end if;
  select * into g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  if not found then raise exception 'unavailable'; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
  if resolved->>'source' is distinct from 'chatgpt_plan' then
    return atum_private.matrix_model_apply_grant_pre_0336(p_result,p_invocation);
  end if;
  if resolved->>'state'<>'active' then raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','provider_unavailable'); end if;
  update atum_private.cloud_model_grants set aliases=jsonb_build_array(resolved->>'model'),
    model_alias='chatgpt-plan',model_choice='chatgpt-plan',model_effort=resolved->>'effort',
    model_policy_digest=resolved->>'policyDigest',model_context_tokens=(resolved->>'contextBudget')::integer,
    model_output_tokens=(resolved->>'outputBudget')::integer,model_max_turn_micro_protons=0,
    model_source='chatgpt_plan',subscription_model=resolved->>'model',subscription_connection_revision=null,
    relay_device_service_id=(resolved->>'relayDeviceServiceId')::uuid,
    relay_revision=(resolved->>'relayRevision')::bigint where invocation=p_invocation;
  get diagnostics changed=row_count;if changed<>1 then raise exception 'unavailable';end if;
  model:=(p_result#>'{grants,model}') || jsonb_build_object('aliases',jsonb_build_array(resolved->>'model'),
    'alias',resolved->>'model','model',resolved->>'model','source','chatgpt_plan','provider','openai-codex',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',0,'funding','subscription','relayRevision',(resolved->>'relayRevision')::bigint,
    'relayDeviceServiceId',resolved->>'relayDeviceServiceId');
  return jsonb_set(p_result,'{grants,model}',model,false);
end $$;

create function atum.cloud_model_grant_check(p_token_digest text,p_controller uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants;
begin
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest and controller=p_controller;
  if found and g.model_source='chatgpt_plan' then return jsonb_build_object('state','revoked'); end if;
  return atum.cloud_model_grant_check_pre_0336(p_token_digest,p_controller,p_credential_digest);
end $$;

create function atum_private.matrix_model_destination_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare base jsonb; c atum_private.matrix_chatgpt_model_choices; s atum_private.matrix_subscription_model_choices;
  choices jsonb;
begin
  base:=atum_private.matrix_model_destination_snapshot_pre_0336(p_owner,p_agent);
  select * into c from atum_private.matrix_chatgpt_model_choices where owner=p_owner and agent=p_agent;
  if not found then return base; end if;
  select coalesce(jsonb_agg(item order by ord,dest),'[]'::jsonb) into choices from (
    select 0 ord,'cloud' dest,jsonb_build_object('destination','cloud','source','chatgpt_plan',
      'model',c.model,'effort',c.effort) item
    union all
    select 1,d->>'destination',d from jsonb_array_elements(base->'choices') d
      where d->>'destination'<>'cloud'
  ) rows;
  return jsonb_set(jsonb_set(base,'{profile}','"atum.model-choice/1.5"'::jsonb),'{choices}',choices);
end $$;

create function atum.matrix_model_destination_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare ch jsonb; v_source text; v_dest text; v_model text; v_effort text; r atum_private.chatgpt_relays;
  m atum_private.chatgpt_relay_models; gate jsonb; v_request uuid; expected bigint; fingerprint text;
  mp atum_private.matrix_model_policy; result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'profile'<>'atum.model-choice/1.5'
    or jsonb_typeof(p_input->'choice')<>'object' then
    return atum.matrix_model_destination_write_pre_0336(p_owner,p_agent,p_input);
  end if;
  if (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
       is distinct from array['choice','expectedRevision','policyDigest','profile','requestId']
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F-]{36}$'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or coalesce(p_input->>'policyDigest','') !~ '^[a-f0-9]{64}$'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input->'choice') k)
       is distinct from array['destination','effort','model','source'] then raise exception 'matrix_invalid'; end if;
  ch:=p_input->'choice';v_source:=ch->>'source';v_dest:=ch->>'destination';v_model:=ch->>'model';v_effort:=ch->>'effort';
  if v_source<>'chatgpt_plan' then return atum.matrix_model_destination_write_pre_0336(
    p_owner,p_agent,jsonb_set(p_input,'{profile}','"atum.model-choice/1.4"'::jsonb)); end if;
  if v_dest<>'cloud' or v_model !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'
    or v_effort not in ('low','medium','high') then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;expected:=(p_input->>'expectedRevision')::bigint;
  fingerprint:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  gate:=atum_private.matrix_model_destination_gate(p_owner,p_agent,v_request,fingerprint,expected);
  if gate is not null then return coalesce(gate->'_replay',gate); end if;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if not found then raise exception 'unavailable';end if;
  if not atum_private.cloud_digest_equal(mp.policy_digest,p_input->>'policyDigest') then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','policy_changed','policyDigest',mp.policy_digest));end if;
  select * into r from atum_private.chatgpt_relays where owner=p_owner and state='enabled' for share;
  if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','not_connected'));end if;
  select * into m from atum_private.chatgpt_relay_models where owner=p_owner and device_service_id=r.device_service_id and model=v_model;
  if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','model_unavailable'));end if;
  if not (m.efforts @> jsonb_build_array(v_effort) or (m.efforts='[]'::jsonb and v_effort=m.default_effort)) then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','effort_unavailable'));end if;
  insert into atum_private.matrix_chatgpt_model_choices(owner,agent,model,effort)
    values(p_owner,p_agent,v_model,v_effort) on conflict(owner,agent) do update set model=excluded.model,
      effort=excluded.effort,updated_at=clock_timestamp();
  result:=atum_private.matrix_model_destination_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_model_destination_requests(owner,request_id,agent,request_hash,result)
    values(p_owner,v_request,p_agent,fingerprint,result);
  return result;
end $$;

-- Keep relay replays for 30 days beside provider-connection replays. The function wrapper preserves
-- 0335's bounded cleanup and adds one bounded delete.
alter function atum_private.cloud_health_retention(integer) rename to cloud_health_retention_pre_0336;
create function atum_private.cloud_health_retention(p_batch integer default 10000) returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior integer; removed integer;
begin
  prior:=atum_private.cloud_health_retention_pre_0336(p_batch);
  with old_rows as (select owner,request_id from atum_private.chatgpt_relay_requests
    where created_at<clock_timestamp()-interval '30 days' order by created_at limit p_batch for update skip locked)
  delete from atum_private.chatgpt_relay_requests r using old_rows o
    where r.owner=o.owner and r.request_id=o.request_id;
  get diagnostics removed=row_count;
  return prior+removed;
end $$;

revoke all on function atum_private.chatgpt_relay_catalog_digest(uuid),
  atum_private.chatgpt_relay_status_json(uuid),atum_private.matrix_chatgpt_choice_bump(),
  atum_private.matrix_chatgpt_choice_clear_others(),atum_private.matrix_subscription_choice_clear_chatgpt(),
  atum_private.matrix_atum_choice_clear_chatgpt(),atum_private.matrix_model_grant_resolve(uuid,uuid),
  atum_private.matrix_model_apply_grant(jsonb,uuid),
  atum_private.matrix_model_destination_snapshot(uuid,uuid),
  atum_private.cloud_health_retention(integer),
  atum_private.matrix_model_grant_resolve_pre_0336(uuid,uuid),
  atum_private.matrix_model_apply_grant_pre_0336(jsonb,uuid),
  atum_private.matrix_model_destination_snapshot_pre_0336(uuid,uuid),
  atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb),
  atum.cloud_model_grant_check_pre_0336(text,uuid,text),
  atum_private.cloud_health_retention_pre_0336(integer)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.chatgpt_relay_status(uuid),atum.chatgpt_relay_enable(uuid,jsonb),
  atum.chatgpt_relay_disable(uuid,jsonb),atum.chatgpt_relay_erase(uuid),
  atum.matrix_model_destination_write(uuid,uuid,jsonb),
  atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.chatgpt_relay_status(uuid),atum.chatgpt_relay_enable(uuid,jsonb),
  atum.chatgpt_relay_disable(uuid,jsonb),atum.chatgpt_relay_erase(uuid) to service_role;
grant execute on function atum.matrix_model_destination_write(uuid,uuid,jsonb) to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

commit;
