-- H-M / CP-P3a: one server-owned per-agent managed-model choice, a curated
-- OpenRouter offer, and a bounded alias/effort grant for cloud turns.
-- Source-only until the coordinator assembles S-A/S-B/mobile consumers.
begin;

-- 0226 is intentionally stacked after canonical Team Space migration 0225.
-- That migration changes none of these entry points; refuse to wrap any body
-- other than the exact source revalidated on main@be4980472.
do $$ begin
  if to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)') is null
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)')))
      <> '8ef8946f720e47c9272c8374f0b09214'
    or to_regprocedure('atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)') is null
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)')))
      <> '239281e5d108422354d6aacee9a62085'
    or to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)') is null
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)')))
      <> '3c89ae8a14294f881d52d325d93a1b3e'
  then raise exception '0226: predecessor function body changed'; end if;
end $$;

create table atum_private.matrix_model_policy (
  singleton boolean primary key default true check(singleton),
  profile text not null check(profile='atum.managed-model-policy/1'),
  policy_version text not null check(policy_version='2026-10-13.1'),
  policy_digest text not null unique check(policy_digest ~ '^[a-f0-9]{64}$'),
  default_alias text not null check(default_alias='nguyet-thuc'),
  verified_on date not null,
  protons_per_usd integer not null check(protons_per_usd=40500),
  hold_safety_bps integer not null check(hold_safety_bps=12000),
  active boolean not null default true,
  created_at timestamptz not null default clock_timestamp()
);

create function atum_private.matrix_model_efforts_valid(p_efforts jsonb,p_default text) returns boolean
language sql immutable security invoker set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p_efforts)='array' and jsonb_array_length(p_efforts) between 1 and 3
    and p_default in ('low','medium','high') and p_efforts @> jsonb_build_array(p_default)
    and (select count(*)=jsonb_array_length(p_efforts)
      from (select distinct value from jsonb_array_elements_text(p_efforts)) distinct_efforts)
    and not exists(select 1 from jsonb_array_elements_text(p_efforts) value
      where value not in ('low','medium','high'));
$$;
create function atum_private.matrix_model_modalities_valid(p_modalities jsonb) returns boolean
language sql immutable security invoker set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p_modalities)='array' and jsonb_array_length(p_modalities) between 1 and 5
    and p_modalities @> '["text"]'::jsonb
    and (select count(*)=jsonb_array_length(p_modalities)
      from (select distinct value from jsonb_array_elements_text(p_modalities)) distinct_modalities)
    and not exists(select 1 from jsonb_array_elements_text(p_modalities) value
      where value not in ('text','image','video','file','audio'));
$$;

create table atum_private.matrix_model_catalog (
  alias text primary key check(alias ~ '^[a-z0-9][a-z0-9-]{0,39}$'),
  display_name text not null check(char_length(display_name) between 1 and 120),
  provider_model text not null unique check(provider_model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  provider_canonical text not null unique check(provider_canonical ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  provider_context_tokens integer not null check(provider_context_tokens between 1 and 2000000),
  provider_max_output_tokens integer not null check(provider_max_output_tokens between 1 and 2000000),
  context_tokens integer not null check(context_tokens between 1 and 2000000),
  max_output_tokens integer not null check(max_output_tokens between 1 and 2000000),
  efforts jsonb not null,
  default_effort text not null check(default_effort in ('low','medium','high')),
  input_modalities jsonb not null,
  input_usd_per_mtok text not null check(input_usd_per_mtok ~ '^(0|[1-9][0-9]*)([.][0-9]{1,8})?$'),
  output_usd_per_mtok text not null check(output_usd_per_mtok ~ '^(0|[1-9][0-9]*)([.][0-9]{1,8})?$'),
  max_turn_micro_protons bigint not null check(max_turn_micro_protons between 1 and 9007199254740991),
  sort_order integer not null unique check(sort_order between 1 and 16),
  active boolean not null default true,
  check(context_tokens+max_output_tokens<=provider_context_tokens),
  check(max_output_tokens<=provider_max_output_tokens),
  check(atum_private.matrix_model_efforts_valid(efforts,default_effort)),
  check(atum_private.matrix_model_modalities_valid(input_modalities))
);

insert into atum_private.matrix_model_policy(
  singleton,profile,policy_version,policy_digest,default_alias,verified_on,protons_per_usd,hold_safety_bps
) values (
  true,'atum.managed-model-policy/1','2026-10-13.1',
  '53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03',
  'nguyet-thuc','2026-10-13',40500,12000
);

insert into atum_private.matrix_model_catalog(
  alias,display_name,provider_model,provider_canonical,provider_context_tokens,provider_max_output_tokens,
  context_tokens,max_output_tokens,efforts,default_effort,input_modalities,input_usd_per_mtok,output_usd_per_mtok,
  max_turn_micro_protons,sort_order
) values
  ('nguyet-thuc','OpenAI GPT-6 Luna','openai/gpt-6-luna','openai/gpt-6-luna-20260922',1050000,128000,
    1000000,16384,'["low","medium","high"]','medium','["file","image","text"]','0.20','0.75',10317213000,1),
  ('gemini','Google Gemini 3.8 Flash','google/gemini-3.8-flash','google/gemini-3.8-flash-20260902',1048576,65536,
    450000,16384,'["low","medium","high"]','medium','["text","image","video","file","audio"]','0.75','3.75',19388484000,2),
  ('glm','Z.ai GLM 5.3 Flash','z-ai/glm-5.3-flash','z-ai/glm-5.3-flash-20260826',1048576,943718,
    1000000,16384,'["low","high"]','high','["text","image","video"]','0.0261','0.90',1985107500,3),
  ('muse','Meta Muse Spark 1.3','meta/muse-spark-1.3','meta/muse-spark-1.3-20260902',1048576,943718,
    256000,16384,'["low","medium","high"]','medium','["text","image","video","file"]','1.25','4.25',18936139500,4),
  ('sonnet','Anthropic Claude Sonnet 5.5','anthropic/claude-sonnet-5.5','anthropic/claude-sonnet-5.5-20260928',1000000,128000,
    120000,16384,'["low","medium","high"]','high','["text","image","file"]','2.00','10.00',19626624000,5);

-- The digest names the complete immutable map. Runtime may mark a row or the
-- whole policy unavailable, but changing identity, capabilities, price or
-- budgets requires a reviewed successor migration and digest.
create function atum_private.matrix_model_catalog_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='DELETE' or (new.alias,new.display_name,new.provider_model,new.provider_canonical,
      new.provider_context_tokens,new.provider_max_output_tokens,new.context_tokens,new.max_output_tokens,
      new.efforts,new.default_effort,new.input_modalities,new.input_usd_per_mtok,new.output_usd_per_mtok,
      new.max_turn_micro_protons,new.sort_order) is distinct from
    (old.alias,old.display_name,old.provider_model,old.provider_canonical,
      old.provider_context_tokens,old.provider_max_output_tokens,old.context_tokens,old.max_output_tokens,
      old.efforts,old.default_effort,old.input_modalities,old.input_usd_per_mtok,old.output_usd_per_mtok,
      old.max_turn_micro_protons,old.sort_order) then
    raise exception 'model_policy_is_immutable' using errcode='22023';
  end if;
  return new;
end $$;
create trigger matrix_model_catalog_guard before update or delete on atum_private.matrix_model_catalog
  for each row execute function atum_private.matrix_model_catalog_guard();

create function atum_private.matrix_model_policy_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='DELETE' or (new.singleton,new.profile,new.policy_version,new.policy_digest,new.default_alias,
      new.verified_on,new.protons_per_usd,new.hold_safety_bps,new.created_at) is distinct from
    (old.singleton,old.profile,old.policy_version,old.policy_digest,old.default_alias,
      old.verified_on,old.protons_per_usd,old.hold_safety_bps,old.created_at) then
    raise exception 'model_policy_is_immutable' using errcode='22023';
  end if;
  return new;
end $$;
create trigger matrix_model_policy_guard before update or delete on atum_private.matrix_model_policy
  for each row execute function atum_private.matrix_model_policy_guard();

create table atum_private.matrix_model_choices (
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  revision bigint not null check(revision between 1 and 9007199254740991),
  model text not null references atum_private.matrix_model_catalog(alias) on delete restrict,
  effort text not null check(effort in ('low','medium','high')),
  policy_digest text not null references atum_private.matrix_model_policy(policy_digest)
    on update cascade on delete restrict,
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner,agent)
);
create index matrix_model_choices_agent_idx on atum_private.matrix_model_choices(agent);

create table atum_private.matrix_model_choice_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request_id uuid not null,
  agent uuid not null references atum.principals(id) on delete restrict,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner,request_id)
);
create index matrix_model_choice_requests_agent_idx on atum_private.matrix_model_choice_requests(agent);

alter table atum_private.matrix_model_policy enable row level security;
alter table atum_private.matrix_model_catalog enable row level security;
alter table atum_private.matrix_model_choices enable row level security;
alter table atum_private.matrix_model_choice_requests enable row level security;
revoke all on atum_private.matrix_model_policy,atum_private.matrix_model_catalog,
  atum_private.matrix_model_choices,atum_private.matrix_model_choice_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.matrix_model_owned_agent(p_owner uuid,p_agent uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals p where p.id=p_owner and p.kind='human' and p.state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.assistants a join atum.principals p on p.id=a.principal
    where a.owner_principal=p_owner and a.principal=p_agent and a.status='active'
      and p.kind='agent' and p.state='active' for share of a,p;
  if not found then raise exception 'matrix_not_found'; end if;
end $$;

create function atum_private.matrix_model_eligibility(
  p_owner uuid,p_agent uuid,p_model text,p_grant_alias text
) returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.matrix_model_catalog; mp atum_private.matrix_model_policy;
  dispatch atum_private.cloud_dispatch_policy; enrollment atum_private.cloud_enrollments; access jsonb;
begin
  select * into c from atum_private.matrix_model_catalog where alias=p_model;
  select * into mp from atum_private.matrix_model_policy where singleton;
  if c.alias is null then return 'provider_unavailable'; end if;
  if mp.singleton is null or not mp.active then return 'policy_disabled'; end if;
  if not c.active then return 'provider_unavailable'; end if;
  select * into dispatch from atum_private.cloud_dispatch_policy where singleton and active;
  if dispatch.singleton is null then return 'policy_disabled'; end if;
  if not exists(select 1 from jsonb_array_elements_text(dispatch.aliases) value where value=p_grant_alias) then
    return 'model_not_allowed';
  end if;
  select * into enrollment from atum_private.cloud_enrollments
    where owner=p_owner and agent=p_agent and kind='cloud' and state='active' and trust='trusted'
    order by created_at desc limit 1;
  if enrollment.id is null then return 'cloud_unavailable'; end if;
  access:=atum.cloud_entitlement(p_owner);
  if access->>'effective'='none' then return 'entitlement_required'; end if;
  if not atum_private.cloud_consent_current(p_owner,'cloud',enrollment.disclosure_version) then return 'consent_required'; end if;
  return null;
end $$;

create function atum_private.matrix_model_choice_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; saved atum_private.matrix_model_choices;
  selected atum_private.matrix_model_catalog; resolved_effort text; grant_alias text; denial text; models jsonb;
begin
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select * into mp from atum_private.matrix_model_policy where singleton for share;
  if not found then raise exception 'unavailable'; end if;
  select * into saved from atum_private.matrix_model_choices where owner=p_owner and agent=p_agent for share;
  select * into selected from atum_private.matrix_model_catalog
    where alias=coalesce(saved.model,mp.default_alias) for share;
  if not found then raise exception 'unavailable'; end if;
  resolved_effort:=coalesce(saved.effort,selected.default_effort);
  grant_alias:=case when saved.owner is null then 'default' else selected.alias end;
  denial:=atum_private.matrix_model_eligibility(p_owner,p_agent,selected.alias,grant_alias);
  select jsonb_agg(jsonb_build_object(
      'alias',c.alias,'displayName',c.display_name,'providerModel',c.provider_model,
      'contextBudget',c.context_tokens,'outputBudget',c.max_output_tokens,
      'efforts',c.efforts,'defaultEffort',c.default_effort,'inputModalities',c.input_modalities,'supportsTools',true,
      'cost',jsonb_build_object('currency','USD','inputPerMtok',c.input_usd_per_mtok,
        'outputPerMtok',c.output_usd_per_mtok,'maxTurnMicroProtons',c.max_turn_micro_protons),
      'eligibility',case when e.reason is null then jsonb_build_object('state','ready')
        else jsonb_build_object('state','unavailable','reason',e.reason) end
    ) order by c.sort_order) into models
  from atum_private.matrix_model_catalog c
  cross join lateral (select atum_private.matrix_model_eligibility(p_owner,p_agent,c.alias,c.alias) reason) e
  ;
  if models is null or jsonb_array_length(models)=0 then raise exception 'unavailable'; end if;
  return jsonb_build_object(
    'profile','atum.model-choice/1.1','agentPrincipal',p_agent,
    'revision',coalesce(saved.revision,0),'source',case when saved.owner is null then 'default' else 'saved' end,
    'policyVersion',mp.policy_version,'policyDigest',mp.policy_digest,
    'choice',jsonb_build_object('v',2,'source','atum','model',selected.alias,'effort',resolved_effort),
    'models',models,'runtimes',jsonb_build_array(jsonb_build_object('runtime','cloud')),
    'grant',case when denial is null then jsonb_build_object(
      'profile','atum.model-grant/1','state','active','alias',grant_alias,'model',selected.alias,
      'effort',resolved_effort,'policyDigest',mp.policy_digest,'contextBudget',selected.context_tokens,
      'outputBudget',selected.max_output_tokens,'maxTurnMicroProtons',least(selected.max_turn_micro_protons,
        (select d.model_ceiling_micro_protons from atum_private.cloud_dispatch_policy d where d.singleton and d.active)))
    else jsonb_build_object('profile','atum.model-grant/1','state','unavailable','reason',denial,'policyDigest',mp.policy_digest) end
  );
end $$;

create function atum.matrix_model_choice_read(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||p_agent::text,0));
  return atum_private.matrix_model_choice_snapshot(p_owner,p_agent);
end $$;

create function atum.matrix_model_choice_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; current_row atum_private.matrix_model_choices;
  candidate atum_private.matrix_model_catalog; prior atum_private.matrix_model_choice_requests;
  v_request_id uuid; expected bigint; fingerprint text; denial text; result jsonb; requested_effort text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
       is distinct from array['choice','expectedRevision','policyDigest','profile','requestId']
    or p_input->>'profile'<>'atum.model-choice/1.1'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or coalesce(p_input->>'policyDigest','') !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'choice')<>'object'
    or exists(select 1 from jsonb_object_keys(p_input->'choice') k where k not in ('v','source','model','effort'))
    or (select count(*) from jsonb_object_keys(p_input->'choice')) not in (3,4)
    or p_input->'choice'->'v'<>'2'::jsonb or p_input->'choice'->>'source'<>'atum'
    or coalesce(p_input->'choice'->>'model','') !~ '^[a-z0-9][a-z0-9-]{0,39}$'
    or (p_input->'choice' ? 'effort' and (jsonb_typeof(p_input->'choice'->'effort') is distinct from 'string'
      or p_input->'choice'->>'effort' not in ('low','medium','high')))
  then raise exception 'matrix_invalid'; end if;
  v_request_id:=(p_input->>'requestId')::uuid;
  expected:=(p_input->>'expectedRevision')::bigint;
  fingerprint:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.model-choice:'||p_agent::text,0));
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select * into prior from atum_private.matrix_model_choice_requests where owner=p_owner and request_id=v_request_id;
  if found then
    if prior.agent=p_agent and atum_private.cloud_digest_equal(prior.request_hash,fingerprint) then return prior.result; end if;
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','request_conflict'));
  end if;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if not found then raise exception 'unavailable'; end if;
  if not atum_private.cloud_digest_equal(mp.policy_digest,p_input->>'policyDigest') then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','policy_changed','policyDigest',mp.policy_digest));
  end if;
  select * into current_row from atum_private.matrix_model_choices where owner=p_owner and agent=p_agent for update;
  if coalesce(current_row.revision,0)<>expected then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','revision_conflict','revision',coalesce(current_row.revision,0)));
  end if;
  select * into candidate from atum_private.matrix_model_catalog where alias=p_input->'choice'->>'model' and active for share;
  if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','model_unavailable')); end if;
  requested_effort:=coalesce(p_input->'choice'->>'effort',candidate.default_effort);
  if not candidate.efforts @> jsonb_build_array(requested_effort) then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','effort_unavailable'));
  end if;
  denial:=atum_private.matrix_model_eligibility(p_owner,p_agent,candidate.alias,candidate.alias);
  if denial is not null then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason',case denial
      when 'entitlement_required' then denial when 'consent_required' then denial when 'cost_limit' then denial
      when 'data_restricted' then denial else 'model_unavailable' end));
  end if;
  insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
    values(p_owner,p_agent,expected+1,candidate.alias,requested_effort,mp.policy_digest)
    on conflict(owner,agent) do update set revision=excluded.revision,model=excluded.model,
      effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
  result:=atum_private.matrix_model_choice_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_model_choice_requests(owner,request_id,agent,request_hash,result)
    values(p_owner,v_request_id,p_agent,fingerprint,result);
  return result;
end $$;

create function atum_private.matrix_model_grant_resolve(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare snapshot jsonb;
begin
  snapshot:=atum_private.matrix_model_choice_snapshot(p_owner,p_agent);
  return snapshot->'grant';
end $$;

revoke all on function atum_private.matrix_model_efforts_valid(jsonb,text),
  atum_private.matrix_model_modalities_valid(jsonb),
  atum_private.matrix_model_catalog_guard(),atum_private.matrix_model_policy_guard(),
  atum_private.matrix_model_owned_agent(uuid,uuid),
  atum_private.matrix_model_eligibility(uuid,uuid,text,text),
  atum_private.matrix_model_choice_snapshot(uuid,uuid),
  atum_private.matrix_model_grant_resolve(uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.matrix_model_choice_read(uuid,uuid),atum.matrix_model_choice_write(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_model_choice_read(uuid,uuid),atum.matrix_model_choice_write(uuid,uuid,jsonb)
  to service_role;

-- Existing grants stay valid as Default. New dispatches are rewritten inside
-- the same transaction to one selected alias/effort and its exact budgets.
alter table atum_private.cloud_model_grants
  add column model_alias text not null default 'default'
    check(model_alias ~ '^[a-z0-9][a-z0-9-]{0,39}$'),
  add column model_choice text not null default 'nguyet-thuc'
    check(model_choice ~ '^[a-z0-9][a-z0-9-]{0,39}$'),
  add column model_effort text not null default 'medium'
    check(model_effort in ('low','medium','high')),
  add column model_policy_digest text not null default '53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03'
    check(model_policy_digest ~ '^[a-f0-9]{64}$'),
  add column model_context_tokens integer not null default 1000000
    check(model_context_tokens between 1 and 2000000),
  add column model_output_tokens integer not null default 16384
    check(model_output_tokens between 1 and 2000000),
  add column model_max_turn_micro_protons bigint not null default 10317213000
    check(model_max_turn_micro_protons between 1 and 9007199254740991);
update atum_private.cloud_model_grants
  set aliases='["default"]'::jsonb,
      model_max_turn_micro_protons=greatest(1,least(10317213000,ceiling_micro_protons));
create unique index cloud_model_grants_invocation_once on atum_private.cloud_model_grants(invocation);

create function atum_private.matrix_model_rollback_guard() returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if exists(select 1 from atum_private.matrix_model_choices)
      or exists(select 1 from atum_private.matrix_model_choice_requests) then
    raise exception '0226 rollback refused: accepted model choice state exists';
  end if;
  if exists(select 1 from atum_private.cloud_dispatch_policy
      where singleton and aliases<>jsonb_build_array('default')) then
    raise exception '0226 rollback refused: dispatch aliases are not Default';
  end if;
  if exists(select 1 from atum_private.cloud_model_grants
      where stopped_at is null and expires_at>clock_timestamp() and model_alias<>'default') then
    raise exception '0226 rollback refused: non-default model grant is active';
  end if;
end $$;
revoke all on function atum_private.matrix_model_rollback_guard()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.matrix_model_apply_grant(p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; changed integer;
begin
  if p_result is null or jsonb_typeof(p_result)<>'object' or p_result#>'{grants,model}' is null then
    raise exception 'unavailable';
  end if;
  select * into g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  if not found then raise exception 'unavailable'; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
  if resolved->>'state'<>'active' then
    raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','provider_unavailable');
  end if;
  update atum_private.cloud_model_grants set
    aliases=jsonb_build_array(resolved->>'alias'),model_alias=resolved->>'alias',model_choice=resolved->>'model',
    model_effort=resolved->>'effort',model_policy_digest=resolved->>'policyDigest',
    model_context_tokens=(resolved->>'contextBudget')::integer,
    model_output_tokens=(resolved->>'outputBudget')::integer,
    model_max_turn_micro_protons=(resolved->>'maxTurnMicroProtons')::bigint
    where invocation=p_invocation;
  get diagnostics changed=row_count;
  if changed<>1 then raise exception 'unavailable'; end if;
  model:=(p_result#>'{grants,model}') || jsonb_build_object(
    'aliases',jsonb_build_array(resolved->>'alias'),'alias',resolved->>'alias','model',resolved->>'model',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,
    'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',(resolved->>'maxTurnMicroProtons')::bigint);
  return jsonb_set(p_result,'{grants,model}',model,false);
end $$;
revoke all on function atum_private.matrix_model_apply_grant(jsonb,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Retain exact predecessor behavior and patch only a successfully minted grant.
-- Any model denial raises in the same transaction, rolling back the invocation,
-- admission reservation and token insert together.
alter function atum.cloud_controller_invocation(uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_invocation(uuid,jsonb) rename to cloud_controller_invocation_pre_0226;
alter function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_occurrence(uuid,text,uuid,jsonb) rename to cloud_controller_occurrence_pre_0226;
alter function atum.cloud_model_grant_check(text,uuid,text) set schema atum_private;
alter function atum_private.cloud_model_grant_check(text,uuid,text) rename to cloud_model_grant_check_pre_0226;

create function atum.cloud_controller_invocation(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; invocation uuid;
begin
  result:=atum_private.cloud_controller_invocation_pre_0226(p_controller,p_input);
  if p_input is not null and jsonb_typeof(p_input)='object' and p_input->>'operation'='dispatch'
      and result#>'{grants,model}' is not null
      and coalesce(result->>'invocationId','') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    invocation:=(result->>'invocationId')::uuid;
    result:=atum_private.matrix_model_apply_grant(result,invocation);
  end if;
  return result;
end $$;

create function atum.cloud_controller_occurrence(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; invocation uuid;
begin
  result:=atum_private.cloud_controller_occurrence_pre_0226(p_controller,p_credential_digest,p_executor,p_input);
  if p_input is not null and jsonb_typeof(p_input)='object' and p_input->>'operation'='dispatch'
      and result#>'{grants,model}' is not null
      and coalesce(result->>'occurrenceId','') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    invocation:=(result->>'occurrenceId')::uuid;
    result:=atum_private.matrix_model_apply_grant(result,invocation);
  end if;
  return result;
end $$;

create function atum.cloud_model_grant_check(
  p_token_digest text,p_controller uuid,p_credential_digest text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; g atum_private.cloud_model_grants; mp atum_private.matrix_model_policy;
begin
  result:=atum_private.cloud_model_grant_check_pre_0226(p_token_digest,p_controller,p_credential_digest);
  if result->>'state'<>'active' then return result; end if;
  select * into g from atum_private.cloud_model_grants
    where token_digest=p_token_digest and controller=p_controller for share;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if g.token_digest is null or mp.singleton is null
      or not atum_private.cloud_digest_equal(g.model_policy_digest,mp.policy_digest)
      or g.aliases<>jsonb_build_array(g.model_alias)
      or not exists(select 1 from atum_private.matrix_model_catalog c
        where c.alias=g.model_choice and c.active and c.context_tokens=g.model_context_tokens
          and c.max_output_tokens=g.model_output_tokens and g.model_max_turn_micro_protons<=c.max_turn_micro_protons
          and c.efforts @> jsonb_build_array(g.model_effort)) then
    return jsonb_build_object('state','revoked');
  end if;
  return (result-'aliases') || jsonb_build_object(
    'aliases',jsonb_build_array(g.model_alias),'alias',g.model_alias,'model',g.model_choice,
    'effort',g.model_effort,'policyDigest',g.model_policy_digest,
    'contextBudget',g.model_context_tokens,'outputBudget',g.model_output_tokens,
    'maxTurnMicroProtons',g.model_max_turn_micro_protons);
end $$;

revoke all on function atum_private.cloud_controller_invocation_pre_0226(uuid,jsonb),
  atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb),
  atum_private.cloud_model_grant_check_pre_0226(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_invocation(uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_invocation(uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

commit;
