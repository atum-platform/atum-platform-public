-- 0249: model-choice/1.3 consumer. The server record of each agent's default model per destination
-- (cloud, and each of the owner's Macs), the per-agent daily Proton cap, and the derived daily spend
-- state (owner 2026-10-17 model choice design; 2026-10-20 "default model pickers on agent cards").
--
-- Contract: spec/model-choice/v1.3 (messages destination.choice.write, daily-cap.write,
-- destination.snapshot). No field is invented: the snapshot is exactly `recommended`, `choices`,
-- `dailyCap`, `spend` under one agent-wide `revision`.
--
-- One store per fact:
--   * the `cloud` destination IS the existing matrix_model_choices row (0226). It is what grant
--     resolution reads, so a cloud choice written here changes what dispatch mints, and one written
--     through the 1.1 route shows here. A trigger advances the agent-wide destination revision on
--     either path, so both routes fence each other.
--   * `mac:<device-service-id>` choices, and the daily cap, live in the new tables below. A Mac
--     destination is accepted only for one of the caller's active device services (0180), the same
--     identifiers 0224 uses for its execution order; a revoked device's choice stops being emitted.
--
-- A client can never pick an alias dispatch refuses. A cloud write runs the same
-- matrix_model_eligibility(alias, alias) the 1.1 write runs (dispatch aliases, enrolment, entitlement,
-- consent), so Nhật Thực becomes writable the moment `cloud_dispatch_policy.aliases` names it and not
-- before. Mac Atum-billed choices accept any active catalogue row and one of its efforts. ChatGPT-plan
-- and own-key choices are stored as opaque model/effort strings; no credential crosses this contract.
--
-- Daily spend is the agent's settled cloud model calls (atum.cloud_admission_model_calls) on the
-- Asia/Ho_Chi_Minh day, in whole Protons rounded up. Mac Atum-billed turns are not attributed to an
-- agent by any ledger today, so they are not counted yet (recorded in the session log). The cap is
-- stored here and reported; turn-time enforcement belongs to admission and is not part of this record.
--
-- Depends on 0159, 0180, 0226, 0242 (policy 2026-10-17.1). Sits in the main sequence below the 0290
-- reserve; the I1A lock migration_max stays 0290. Rollback: supabase/rollbacks/0249_model_destination_choice.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.device_services') is null then
    raise exception '0249 refused: 0180 (device services) must be applied first';
  end if;
  if to_regclass('atum.cloud_admission_model_calls') is null then
    raise exception '0249 refused: 0158 (cloud admission) must be applied first';
  end if;
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and policy_digest='489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0')
    or not exists(select 1 from atum_private.matrix_model_catalog where alias='nhat-thuc') then
    raise exception '0249 refused: 0242 (managed model line-up) must be applied first';
  end if;
end $$;

create table atum_private.matrix_model_destination_state (
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  revision bigint not null check(revision between 1 and 9007199254740991),
  daily_protons bigint check(daily_protons between 0 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner,agent)
);
create index matrix_model_destination_state_agent_idx on atum_private.matrix_model_destination_state(agent);

create table atum_private.matrix_model_destination_choices (
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  destination text not null check(destination ~ '^mac:[A-Za-z0-9_-]{1,128}$'),
  source text not null check(source in ('atum','chatgpt_plan') or source ~ '^own_key:[a-z0-9][a-z0-9_-]{0,71}$'),
  model text not null check(model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  effort text not null check(effort in ('low','medium','high','max')),
  policy_digest text not null references atum_private.matrix_model_policy(policy_digest)
    on update cascade on delete restrict,
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner,agent,destination),
  check(source<>'atum' or (model ~ '^[a-z0-9][a-z0-9-]{0,39}$' and effort<>'max'))
);
create index matrix_model_destination_choices_agent_idx on atum_private.matrix_model_destination_choices(agent);

create table atum_private.matrix_model_destination_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request_id uuid not null,
  agent uuid not null references atum.principals(id) on delete restrict,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner,request_id)
);
create index matrix_model_destination_requests_agent_idx on atum_private.matrix_model_destination_requests(agent);

alter table atum_private.matrix_model_destination_state enable row level security;
alter table atum_private.matrix_model_destination_choices enable row level security;
alter table atum_private.matrix_model_destination_requests enable row level security;
revoke all on atum_private.matrix_model_destination_state,atum_private.matrix_model_destination_choices,
  atum_private.matrix_model_destination_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- The agent-wide revision moves on every accepted change, including a cloud choice written through
-- the 1.1 route, so a client holding a stale destination snapshot is fenced either way.
create function atum_private.matrix_model_destination_bump() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.matrix_model_destination_state(owner,agent,revision) values(new.owner,new.agent,1)
    on conflict(owner,agent) do update
      set revision=atum_private.matrix_model_destination_state.revision+1,updated_at=clock_timestamp();
  return new;
end $$;
create trigger matrix_model_destination_bump after insert or update on atum_private.matrix_model_choices
  for each row execute function atum_private.matrix_model_destination_bump();

create function atum_private.matrix_model_destination_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; st atum_private.matrix_model_destination_state;
  rec atum_private.matrix_model_catalog; choices jsonb; cap bigint; today date; day_start timestamptz;
  used_micro numeric; used bigint; spend_state text;
begin
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select * into mp from atum_private.matrix_model_policy where singleton for share;
  if not found then raise exception 'unavailable'; end if;
  select * into rec from atum_private.matrix_model_catalog where alias=mp.default_alias and active for share;
  if not found then raise exception 'unavailable'; end if;
  select * into st from atum_private.matrix_model_destination_state where owner=p_owner and agent=p_agent;

  select coalesce(jsonb_agg(item order by ord,dest),'[]'::jsonb) into choices from (
    select 0 ord,'cloud' dest,jsonb_build_object('destination','cloud','source','atum',
      'model',c.model,'effort',c.effort) item
    from atum_private.matrix_model_choices c
    join atum_private.matrix_model_catalog k on k.alias=c.model and k.active
    where c.owner=p_owner and c.agent=p_agent
    union all
    select 1,d.destination,jsonb_build_object('destination',d.destination,'source',d.source,
      'model',d.model,'effort',d.effort)
    from atum_private.matrix_model_destination_choices d
    join atum_private.device_services s on s.owner_principal=d.owner and s.state='active'
      and 'mac:'||s.device_service_id::text=d.destination
    left join atum_private.matrix_model_catalog k on d.source='atum' and k.alias=d.model and k.active
    where d.owner=p_owner and d.agent=p_agent
      and (d.source<>'atum' or (k.alias is not null and k.efforts @> jsonb_build_array(d.effort)))
  ) rows;

  cap:=coalesce(st.daily_protons,200000);
  today:=(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  day_start:=today::timestamp at time zone 'Asia/Ho_Chi_Minh';
  -- A reservation lives at most 24 h, so one created before the previous day cannot hold a call today.
  select coalesce(sum(m.charged_micro_protons),0) into used_micro
  from atum.cloud_admission_reservations r
  join atum.cloud_admission_model_calls m on m.reservation=r.id
  where r.owner=p_owner and r.agent=p_agent and r.created_at>=day_start-interval '1 day'
    and m.created_at>=day_start and m.created_at<day_start+interval '1 day';
  used:=ceil(used_micro/1000000)::bigint;
  spend_state:=case when cap=0 then 'normal' when used>=cap then 'exhausted'
    when used*100>=cap*80 then 'warning' else 'normal' end;

  return jsonb_build_object(
    'profile','atum.model-choice/1.3','agentPrincipal',p_agent,
    'revision',coalesce(st.revision,0),'policyDigest',mp.policy_digest,
    'recommended',jsonb_build_object('source','atum','model',rec.alias,'effort',rec.default_effort),
    'choices',choices,
    'dailyCap',jsonb_build_object('dailyProtons',cap,'timeZone','Asia/Ho_Chi_Minh',
      'warningPercent',80,'counts','atum_billed_only'),
    'spend',jsonb_build_object('day',to_char(today,'YYYY-MM-DD'),'usedProtons',used,'state',spend_state,
      'notice',case spend_state when 'normal' then 'none' when 'warning' then 'eighty_percent' else 'exhausted' end));
end $$;

create function atum.matrix_model_destination_read(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||p_agent::text,0));
  return atum_private.matrix_model_destination_snapshot(p_owner,p_agent);
end $$;

-- Shared front half of both writes: shape is checked by the caller, this takes the locks, replays an
-- exact repeat, and fences the agent-wide revision. Returns an error object, a replay, or null to go on.
create function atum_private.matrix_model_destination_gate(
  p_owner uuid,p_agent uuid,p_request uuid,p_fingerprint text,p_expected bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.matrix_model_destination_requests; current_revision bigint;
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.model-choice:'||p_agent::text,0));
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select * into prior from atum_private.matrix_model_destination_requests
    where owner=p_owner and request_id=p_request;
  if found then
    if prior.agent=p_agent and atum_private.cloud_digest_equal(prior.request_hash,p_fingerprint) then
      return jsonb_build_object('_replay',prior.result);
    end if;
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','request_conflict'));
  end if;
  select revision into current_revision from atum_private.matrix_model_destination_state
    where owner=p_owner and agent=p_agent for update;
  if coalesce(current_revision,0)<>p_expected then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object(
      'reason','revision_conflict','revision',coalesce(current_revision,0)));
  end if;
  return null;
end $$;

create function atum.matrix_model_destination_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; candidate atum_private.matrix_model_catalog;
  gate jsonb; v_request uuid; expected bigint; fingerprint text; ch jsonb; v_dest text; v_source text;
  v_model text; v_effort text; denial text; result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
       is distinct from array['choice','expectedRevision','policyDigest','profile','requestId']
    or p_input->>'profile'<>'atum.model-choice/1.3'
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
    or not (v_source in ('atum','chatgpt_plan') or v_source ~ '^own_key:[a-z0-9][a-z0-9_-]{0,71}$')
    or v_effort not in ('low','medium','high','max')
    -- Cloud is Atum-billed only; ChatGPT-plan and own-key sources are local to a Mac.
    or (v_dest='cloud' and v_source<>'atum')
    or (v_source='atum' and (v_model !~ '^[a-z0-9][a-z0-9-]{0,39}$' or v_effort='max'))
    or (v_source<>'atum' and v_model !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$')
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
  end if;

  if v_dest='cloud' then
    -- Exactly the 1.1 write's refusal: dispatch aliases, enrolment, entitlement and consent.
    denial:=atum_private.matrix_model_eligibility(p_owner,p_agent,candidate.alias,candidate.alias);
    if denial is not null then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason',case denial
        when 'entitlement_required' then denial when 'consent_required' then denial when 'cost_limit' then denial
        when 'data_restricted' then denial else 'model_unavailable' end));
    end if;
    -- The matrix_model_choices trigger advances the agent-wide revision.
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

create function atum.matrix_model_daily_cap_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare gate jsonb; v_request uuid; expected bigint; fingerprint text; result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
       is distinct from array['dailyProtons','expectedRevision','profile','requestId']
    or p_input->>'profile'<>'atum.model-choice/1.3'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or jsonb_typeof(p_input->'dailyProtons')<>'number'
    or coalesce(p_input->>'dailyProtons','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'dailyProtons')::numeric>9007199254740991
  then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  expected:=(p_input->>'expectedRevision')::bigint;
  fingerprint:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  gate:=atum_private.matrix_model_destination_gate(p_owner,p_agent,v_request,fingerprint,expected);
  if gate is not null then return coalesce(gate->'_replay',gate); end if;
  insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
    values(p_owner,p_agent,1,(p_input->>'dailyProtons')::bigint)
    on conflict(owner,agent) do update
      set revision=atum_private.matrix_model_destination_state.revision+1,
          daily_protons=excluded.daily_protons,updated_at=clock_timestamp();
  result:=atum_private.matrix_model_destination_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_model_destination_requests(owner,request_id,agent,request_hash,result)
    values(p_owner,v_request,p_agent,fingerprint,result);
  return result;
end $$;

revoke all on function atum_private.matrix_model_destination_bump(),
  atum_private.matrix_model_destination_snapshot(uuid,uuid),
  atum_private.matrix_model_destination_gate(uuid,uuid,uuid,text,bigint)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.matrix_model_destination_read(uuid,uuid),
  atum.matrix_model_destination_write(uuid,uuid,jsonb),atum.matrix_model_daily_cap_write(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_model_destination_read(uuid,uuid),
  atum.matrix_model_destination_write(uuid,uuid,jsonb),atum.matrix_model_daily_cap_write(uuid,uuid,jsonb)
  to service_role;

commit;
