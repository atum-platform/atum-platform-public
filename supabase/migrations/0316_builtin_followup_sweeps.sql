-- 0316: system-owned, default-enabled background follow-up sweeps.
--
-- This is one built-in occurrence, not an agent routine or Hermes cron job. The platform owns
-- cadence, caps, funding, dedupe and final publication admission. Cloud and Mac homes use the
-- same state machine and differ only at the execution/funding adapters.
--
-- Lock order added here:
--   cloud dispatch: model-day advisory -> admission-key advisory -> owner admission advisory ->
--     sweep-state advisory/row -> occurrence -> existing trial/wallet rows;
--   native dispatch/settings: owner serial -> sweep-state advisory/row -> occurrence;
--   settlement/publication: owner serial -> sweep-state advisory/row -> occurrence ->
--     owner finding advisory/rows -> outbox admission.
-- No path holds a finding/outbox lock while acquiring an owner or sweep-state lock. Disable takes
-- the same owner/state/occurrence order as settlement, so an acknowledged disable cannot race a
-- not-yet-admitted offer into publication.
--
-- 0315 is held by the independent Bot API lane. This migration starts from origin/main and does
-- not depend on that lane. Frozen wire: spec/agent-sweep/v1, @atum/protocol 0.7.47.
-- Rollback: supabase/rollbacks/0316_builtin_followup_sweeps.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.cloud_occurrences') is null
    or to_regclass('atum_private.cloud_agent_queue') is null
    or to_regclass('atum_private.cloud_agent_outbox') is null
    or to_regclass('atum_private.agent_home_placements') is null
    or to_regclass('atum_private.agent_home_publication_outbox') is null
    or to_regclass('atum_private.owner_time_zones') is null
    or to_regclass('atum_private.canonical_rooms') is null
    or to_regclass('atum_private.matrix_model_catalog') is null
    or to_regprocedure('atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)') is null
    or to_regprocedure('atum.cloud_admission_settle(uuid,text,jsonb,integer)') is null
    or to_regprocedure('atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)') is null
    or to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)') is null
    or to_regprocedure('atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)') is null
    or to_regprocedure('atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb)') is null
  then raise exception '0316 refused: apply occurrence, home, model, time-zone and canonical-room predecessors first'; end if;
  if to_regclass('atum_private.agent_sweep_state') is not null
    or exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='cloud_occurrences' and column_name='kind')
  then raise exception '0316 refused: already applied or partial 0316 state'; end if;
end
$guard$;

-- A state row references one exact Matrix-owned personal assistant, never merely three existing
-- UUIDs that happen not to belong together.
alter table atum.assistants
  add constraint assistants_sweep_identity_key unique(id,owner_principal,principal);

alter table atum_private.cloud_occurrences
  add column kind text not null default 'scheduled',
  add column execution_home text,
  add column sweep_settings_revision bigint,
  add column sweep_policy_version integer,
  add column sweep_claim_request uuid,
  add column sweep_claim_fingerprint text,
  add column sweep_claim_owner_event text,
  add column sweep_claim_owner_event_at_ms bigint,
  add column sweep_funding_lane text,
  add column sweep_model_hold_micro_protons bigint,
  add column sweep_authority jsonb,
  add column sweep_result_fingerprint text,
  add column sweep_settlement_request_hash text,
  add column sweep_requested_disposition text,
  add column sweep_terminal_disposition text,
  add column sweep_source_digest text,
  add column sweep_source_status jsonb,
  add column sweep_finding_hashes jsonb,
  add column sweep_outbox_id uuid,
  add column sweep_body_sha256 text,
  add column sweep_receipt_id uuid,
  add column sweep_settlement_result jsonb,
  add constraint cloud_occurrences_kind_check check(kind in ('scheduled','followup_sweep')),
  add constraint cloud_occurrences_execution_home_check check(execution_home in ('cloud','mac')),
  add constraint cloud_occurrences_sweep_identity_check check(
    (kind='followup_sweep')=(schedule_id='sys_followup_sweep_v1' and execution_home is not null)),
  add constraint cloud_occurrences_scheduled_namespace_check check(
    kind='followup_sweep' or schedule_id not like 'sys\_%' escape '\'),
  add constraint cloud_occurrences_sweep_settings_revision_check check(sweep_settings_revision>=1),
  add constraint cloud_occurrences_sweep_policy_version_check check(sweep_policy_version=1),
  add constraint cloud_occurrences_sweep_claim_fingerprint_check check(sweep_claim_fingerprint ~ '^[a-f0-9]{64}$'),
  add constraint cloud_occurrences_sweep_claim_owner_event_check check(
    sweep_claim_owner_event is null or sweep_claim_owner_event ~ '^\$[!-~]+$' and length(sweep_claim_owner_event)<=1024),
  add constraint cloud_occurrences_sweep_claim_owner_event_at_check check(
    sweep_claim_owner_event_at_ms between 0 and 9007199254740991),
  add constraint cloud_occurrences_sweep_funding_lane_check check(
    sweep_funding_lane in ('cloud_trial','cloud_wallet','native_atum','native_connected')),
  add constraint cloud_occurrences_sweep_model_hold_check check(
    sweep_model_hold_micro_protons between 0 and 9007199254740991),
  add constraint cloud_occurrences_sweep_result_fingerprint_check check(sweep_result_fingerprint ~ '^[a-f0-9]{64}$'),
  add constraint cloud_occurrences_sweep_settlement_hash_check check(sweep_settlement_request_hash ~ '^[a-f0-9]{64}$'),
  add constraint cloud_occurrences_sweep_requested_disposition_check check(
    sweep_requested_disposition in ('silent','offer','none')),
  add constraint cloud_occurrences_sweep_terminal_disposition_check check(
    sweep_terminal_disposition in ('silent','offer','none')),
  add constraint cloud_occurrences_sweep_source_digest_check check(sweep_source_digest ~ '^[a-f0-9]{64}$'),
  add constraint cloud_occurrences_sweep_source_status_check check(
    sweep_source_status is null or jsonb_typeof(sweep_source_status)='array'),
  add constraint cloud_occurrences_sweep_finding_hashes_check check(
    sweep_finding_hashes is null or jsonb_typeof(sweep_finding_hashes)='array'),
  add constraint cloud_occurrences_sweep_body_sha256_check check(sweep_body_sha256 ~ '^[a-f0-9]{64}$'),
  add constraint cloud_occurrences_sweep_result_check check(
    kind<>'followup_sweep' or
    (sweep_settings_revision is not null and sweep_policy_version=1
      and sweep_claim_request is not null and sweep_claim_fingerprint is not null
      and (state not in ('completed','skipped') or state='skipped' or
        sweep_result_fingerprint is not null and sweep_settlement_request_hash is not null
        and sweep_terminal_disposition is not null and sweep_receipt_id is not null
        and sweep_settlement_result is not null))),
  add constraint cloud_occurrences_owner_agent_id_key unique(owner,agent,id);

create unique index cloud_occurrences_live_sweep_per_agent
  on atum_private.cloud_occurrences(agent)
  where kind='followup_sweep' and state in ('claimed','dispatched');
create unique index cloud_occurrences_sweep_claim_request
  on atum_private.cloud_occurrences(agent,sweep_claim_request)
  where kind='followup_sweep';

-- 0275 required queue/home receipts for every delivery disposition. A native silent sweep has no
-- cloud queue or generation, and only that row is exempt; every scheduled/legacy row is unchanged.
alter table atum_private.cloud_occurrences drop constraint cloud_occurrences_delivery_record_check;
alter table atum_private.cloud_occurrences add constraint cloud_occurrences_delivery_record_check check (
  (delivery_disposition is null and delivery_queue_seq is null and delivery_home_generation is null)
  or (delivery_disposition is not null
    and kind='followup_sweep' and execution_home='mac' and delivery_disposition='silent'
    and delivery_queue_seq is null and delivery_home_generation is null
    and state='completed' and outcome='answered' and published_event is null)
  or (delivery_disposition is not null and delivery_queue_seq is not null and delivery_home_generation is not null
    and state='completed' and transaction_id is not null
    and (delivery_disposition<>'silent' or (outcome='answered' and published_event is null)))
);

alter table atum_private.cloud_model_grants
  add column task_kind text not null default 'chat'
    check(task_kind in ('chat','followup_sweep'));

create table atum_private.agent_sweep_policy (
  singleton boolean primary key default true check(singleton),
  mode text not null check(mode in ('off','owner_canary','all')),
  canary_owner uuid references atum.principals(id) on delete restrict,
  canary_expires_at timestamptz,
  version integer not null check(version=1),
  definition_digest text not null check(definition_digest ~ '^[a-f0-9]{64}$'),
  policy_digest text not null check(policy_digest ~ '^[a-f0-9]{64}$'),
  normal_start_hour integer not null check(normal_start_hour=8),
  normal_end_hour integer not null check(normal_end_hour=21),
  source_interval_ms integer not null check(source_interval_ms=7200000),
  quiet_ms integer not null check(quiet_ms=600000),
  claim_lease_ms integer not null check(claim_lease_ms=120000),
  active_compute_seconds integer not null check(active_compute_seconds=120),
  input_tokens integer not null check(input_tokens=8000),
  output_tokens integer not null check(output_tokens=1000),
  result_characters integer not null check(result_characters=500),
  source_checks_per_day integer not null check(source_checks_per_day=12),
  model_attempts_per_day integer not null check(model_attempts_per_day=8),
  nonurgent_offers_per_day integer not null check(nonurgent_offers_per_day=2),
  everyday_model text not null check(everyday_model='nguyet-thuc'),
  everyday_effort text not null check(everyday_effort='medium'),
  managed_call_ceiling_micro_protons bigint not null check(managed_call_ceiling_micro_protons>0),
  google_call_ceiling_micro_protons bigint not null check(google_call_ceiling_micro_protons>0),
  updated_at timestamptz not null default clock_timestamp(),
  check((mode='owner_canary')=(canary_owner is not null and canary_expires_at is not null))
);

insert into atum_private.agent_sweep_policy(
  singleton,mode,version,definition_digest,policy_digest,normal_start_hour,normal_end_hour,
  source_interval_ms,quiet_ms,claim_lease_ms,active_compute_seconds,input_tokens,output_tokens,
  result_characters,source_checks_per_day,model_attempts_per_day,nonurgent_offers_per_day,
  everyday_model,everyday_effort,managed_call_ceiling_micro_protons,google_call_ceiling_micro_protons)
select true,'off',1,'54cc890372a044d51000e37a30b66f2fc3a6bd7b18900268bcfea36749be67aa',
  encode(extensions.digest(convert_to(
    'atum.agent-sweep/1|08-21|7200000|600000|120|8000|1000|12|8|2|nguyet-thuc|medium','utf8'),'sha256'),'hex'),
  8,21,7200000,600000,120000,120,8000,1000,500,12,8,2,'nguyet-thuc','medium',
  ceil((8000*c.input_usd_per_mtok::numeric+1000*c.output_usd_per_mtok::numeric)
    * p.protons_per_usd * p.hold_safety_bps / 10000)::bigint,
  300000000
from atum_private.matrix_model_catalog c cross join atum_private.matrix_model_policy p
where c.alias='nguyet-thuc' and c.active and p.singleton and p.active;

do $$ begin
  if (select count(*) from atum_private.agent_sweep_policy)<>1 then
    raise exception '0316 refused: active everyday model tariff is unavailable';
  end if;
end $$;

create table atum_private.agent_sweep_state (
  agent uuid primary key references atum.principals(id) on delete restrict,
  owner uuid not null references atum.principals(id) on delete restrict,
  assistant uuid not null unique references atum.assistants(id) on delete cascade,
  enabled boolean not null default true,
  settings_revision bigint not null default 1 check(settings_revision between 1 and 9007199254740991),
  next_due_at timestamptz not null,
  last_claimed_at timestamptz,
  active_occurrence uuid,
  silent_streak integer not null default 0 check(silent_streak between 0 and 2147483647),
  next_judgment_at timestamptz,
  source_watermarks jsonb not null default
    '{"googleMail":null,"googleCalendar":null,"atumChats":null,"conversation":null,"memory":null}'::jsonb
    check(jsonb_typeof(source_watermarks)='object'),
  source_digest text check(source_digest ~ '^[a-f0-9]{64}$'),
  budget_day date,
  budget_zone text check(length(budget_zone) between 1 and 64),
  daily_call_ceiling_micro_protons bigint check(daily_call_ceiling_micro_protons>0),
  checks_held integer not null default 0 check(checks_held between 0 and 12),
  checks_used integer not null default 0 check(checks_used between 0 and 12),
  models_held integer not null default 0 check(models_held between 0 and 8),
  models_used integer not null default 0 check(models_used between 0 and 8),
  offers_held integer not null default 0 check(offers_held between 0 and 2),
  offers_used integer not null default 0 check(offers_used between 0 and 2),
  model_micro_protons_held bigint not null default 0 check(model_micro_protons_held between 0 and 9007199254740991),
  model_micro_protons_used bigint not null default 0 check(model_micro_protons_used between 0 and 9007199254740991),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  foreign key(assistant,owner,agent)
    references atum.assistants(id,owner_principal,principal) on delete cascade,
  foreign key(agent,active_occurrence)
    references atum_private.cloud_occurrences(agent,id) on delete restrict,
  check((budget_day is null)=(budget_zone is null and daily_call_ceiling_micro_protons is null)),
  check(checks_held+checks_used<=12),
  check(models_held+models_used<=8),
  check(offers_held+offers_used<=2)
);

create table atum_private.agent_sweep_findings (
  owner uuid not null references atum.principals(id) on delete restrict,
  finding_hash text not null check(finding_hash ~ '^[a-f0-9]{64}$'),
  agent uuid not null references atum.principals(id) on delete restrict,
  occurrence uuid not null,
  -- `uncertain` is bounded dedupe protection for an effect the publisher cannot prove absent
  -- (accepted send with a lost receipt). It is never a publication lease.
  state text not null check(state in ('pending','uncertain','sent')),
  published_event text check(published_event ~ '^\$[!-~]+$' and length(published_event)<=1024),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  primary key(owner,finding_hash),
  foreign key(owner,agent,occurrence)
    references atum_private.cloud_occurrences(owner,agent,id) on delete cascade,
  check((state='sent')=(published_event is not null))
);
create index agent_sweep_findings_expiry on atum_private.agent_sweep_findings(expires_at);
create index agent_sweep_findings_occurrence on atum_private.agent_sweep_findings(occurrence);

create table atum_private.agent_sweep_setting_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request_id uuid not null,
  assistant uuid not null references atum.assistants(id) on delete cascade,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner,request_id)
);

create table atum_private.agent_sweep_native_requests (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  command_id uuid not null,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(device_service_id,command_id)
);

create table atum_private.agent_sweep_native_authorizations (
  authorization_id uuid primary key,
  occurrence uuid not null unique references atum_private.cloud_occurrences(id) on delete cascade,
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  attribution_id uuid not null unique,
  lane text not null check(lane in ('atum_managed','connected_provider')),
  destination jsonb not null check(jsonb_typeof(destination)='object'),
  protection jsonb not null check(jsonb_typeof(protection)='object'),
  max_model_micro_protons bigint check(max_model_micro_protons>0),
  expires_at timestamptz not null,
  created_at timestamptz not null default clock_timestamp(),
  foreign key(owner,agent,occurrence)
    references atum_private.cloud_occurrences(owner,agent,id) on delete cascade,
  check((lane='atum_managed')=(max_model_micro_protons is not null))
);

alter table atum_private.agent_sweep_policy enable row level security;
alter table atum_private.agent_sweep_state enable row level security;
alter table atum_private.agent_sweep_findings enable row level security;
alter table atum_private.agent_sweep_setting_requests enable row level security;
alter table atum_private.agent_sweep_native_requests enable row level security;
alter table atum_private.agent_sweep_native_authorizations enable row level security;
revoke all on atum_private.agent_sweep_policy,atum_private.agent_sweep_state,
  atum_private.agent_sweep_findings,atum_private.agent_sweep_setting_requests,
  atum_private.agent_sweep_native_requests,atum_private.agent_sweep_native_authorizations
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_sweep_next_boundary(p_agent uuid,p_now timestamptz)
returns timestamptz language sql immutable set search_path=pg_catalog,pg_temp as $$
  select to_timestamp((floor(extract(epoch from p_now)/7200)+1)*7200)
    + make_interval(secs=>(((hashtextextended(p_agent::text,316)%601)+601)%601)::integer)
$$;

create function atum_private.agent_sweep_setting_json(p_state atum_private.agent_sweep_state)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('profile','atum.agent-sweep-setting/1','assistantId',p_state.assistant,
    'enabled',p_state.enabled,'revision',p_state.settings_revision,'activeForOwner',exists(
      select 1 from atum_private.agent_sweep_policy policy where policy.singleton and (
        policy.mode='all' or policy.mode='owner_canary' and policy.canary_owner=p_state.owner
          and policy.canary_expires_at>statement_timestamp())))
$$;

create function atum_private.agent_sweep_policy_json(p_policy atum_private.agent_sweep_policy)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('version',1,'definitionDigest',p_policy.definition_digest,
    'policyDigest',p_policy.policy_digest,
    'normalWindow',jsonb_build_object('startHour',8,'endHour',21),
    'sourceIntervalMs',p_policy.source_interval_ms,'quietMs',p_policy.quiet_ms,
    'claimLeaseMs',p_policy.claim_lease_ms,'activeComputeSeconds',p_policy.active_compute_seconds,
    'inputTokens',p_policy.input_tokens,'outputTokens',p_policy.output_tokens,
    'resultCharacters',p_policy.result_characters,
    'sourceChecksPerLocalDay',p_policy.source_checks_per_day,
    'modelAttemptsPerLocalDay',p_policy.model_attempts_per_day,
    'nonurgentOffersPerLocalDay',p_policy.nonurgent_offers_per_day,
    'everydayModel',p_policy.everyday_model)
$$;

create function atum_private.agent_sweep_ensure(p_owner uuid,p_assistant uuid)
returns atum_private.agent_sweep_state
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; s atum_private.agent_sweep_state;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select assistant.* into a from atum.assistants assistant
    join atum.matrix_agents m on m.owner=assistant.owner_principal and m.principal=assistant.principal and m.app_id is null
    join atum.principals agent on agent.id=assistant.principal and agent.kind='agent' and agent.state='active'
    where assistant.id=p_assistant and assistant.owner_principal=p_owner and assistant.status='active'
    for share of assistant;
  if not found then raise exception 'matrix_not_found'; end if;
  insert into atum_private.agent_sweep_state(agent,owner,assistant,next_due_at)
    values(a.principal,a.owner_principal,a.id,atum_private.agent_sweep_next_boundary(a.principal,clock_timestamp()))
    on conflict(agent) do nothing;
  select * into s from atum_private.agent_sweep_state where agent=a.principal;
  if s.owner<>a.owner_principal or s.assistant<>a.id then raise exception 'matrix_denied'; end if;
  return s;
end $$;

-- Backfill active personal assistants. ON CONFLICT DO NOTHING is load-bearing: a false setting is
-- never rewritten by a replay, home move, activation reconciliation or later ensure.
insert into atum_private.agent_sweep_state(agent,owner,assistant,next_due_at)
select a.principal,a.owner_principal,a.id,atum_private.agent_sweep_next_boundary(a.principal,clock_timestamp())
from atum.assistants a join atum.matrix_agents m
  on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
join atum.principals o on o.id=a.owner_principal and o.kind='human' and o.state='active'
join atum.principals p on p.id=a.principal and p.kind='agent' and p.state='active'
where a.status='active'
on conflict(agent) do nothing;

create function atum.matrix_agent_sweep_setting_read(p_owner uuid,p_assistant uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state;
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  s:=atum_private.agent_sweep_ensure(p_owner,p_assistant);
  return atum_private.agent_sweep_setting_json(s);
end $$;

create function atum_private.agent_sweep_suppress_offer(p_occurrence uuid,p_reason text)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences;
begin
  select * into o from atum_private.cloud_occurrences where id=p_occurrence and kind='followup_sweep' for update;
  if not found or o.sweep_terminal_disposition<>'offer' or o.published_event is not null then return; end if;
  delete from atum_private.cloud_agent_outbox where outbox_id=o.sweep_outbox_id and state='committed';
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
      lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
    where outbox_id=o.sweep_outbox_id and state in ('queued','admitted');
  delete from atum_private.agent_home_publication_payloads where outbox_id=o.sweep_outbox_id
    and exists(select 1 from atum_private.agent_home_publication_outbox publication
      where publication.outbox_id=o.sweep_outbox_id and publication.state='refused');
  delete from atum_private.agent_sweep_findings where occurrence=o.id and state='pending';
  update atum_private.cloud_occurrences set sweep_terminal_disposition='silent',sweep_outbox_id=null,
      sweep_body_sha256=null,delivery_disposition=case when execution_home='cloud' then 'silent' else delivery_disposition end,
      updated_at=clock_timestamp(),sweep_settlement_result=jsonb_set(
        jsonb_set(sweep_settlement_result,'{disposition}','"silent"'::jsonb,false),
        '{publication}',jsonb_build_object('state','none'),false)
    where id=o.id;
end $$;

-- Pending finding reservations are publication leases, not permanent dedupe entries. Before either
-- publisher recovers work, expire them. A delivery that may have been accepted (`sending`,
-- `uncertain`, `partial`) keeps bounded dedupe protection instead of being released as if absent;
-- only queued/admitted/refused work, which cannot have been sent, releases the finding.
create function atum_private.agent_sweep_expire_pending()
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare candidate record; v_count integer:=0; v_delivery text;
begin
  for candidate in
    select occurrence from atum_private.agent_sweep_findings
      where state='pending' and expires_at<=clock_timestamp()
      group by occurrence order by occurrence
  loop
    select publication.state into v_delivery from atum_private.agent_home_publication_outbox publication
      where publication.operation_kind='job' and publication.operation_id=candidate.occurrence
      order by publication.created_at desc,publication.outbox_id desc limit 1;
    if v_delivery in ('sending','uncertain','partial') then
      update atum_private.agent_sweep_findings set state='uncertain',
        expires_at=greatest(expires_at,clock_timestamp()+interval '30 days'),updated_at=clock_timestamp()
        where occurrence=candidate.occurrence and state='pending';
    else
      perform atum_private.agent_sweep_suppress_offer(candidate.occurrence,'stale');
      v_count:=v_count+1;
    end if;
  end loop;
  delete from atum_private.agent_sweep_findings
    where state='pending' and expires_at<=clock_timestamp();
  delete from atum_private.agent_sweep_findings
    where state='uncertain' and expires_at<=clock_timestamp();
  return v_count;
end $$;

-- Durable sweep-only publication recovery. The general agent-home rollout flag may stay off while
-- a settled sweep offer still has a claimable native row; this lists exactly those rows.
create function atum.agent_sweep_pending_publications(p_limit integer default 8)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_rows jsonb;
begin
  if p_limit is null or p_limit not between 1 and 32 then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  select coalesce(jsonb_agg(candidate.outbox_id order by candidate.next_attempt_at,candidate.outbox_id),
      '[]'::jsonb) into v_rows
  from (
    select publication.outbox_id,publication.next_attempt_at
    from atum_private.agent_home_publication_outbox publication
    join atum_private.cloud_occurrences occurrence on occurrence.id=publication.operation_id
    where publication.operation_kind='job'
      and occurrence.kind='followup_sweep' and occurrence.execution_home='mac'
      and occurrence.state='completed' and occurrence.sweep_terminal_disposition='offer'
      and occurrence.published_event is null
      and publication.owner_principal=occurrence.owner
      and publication.agent_principal=occurrence.agent
      and publication.state in ('queued','admitted','sending')
      and publication.attempt_count<12
      and (publication.lease_expires_at is null or publication.lease_expires_at<=clock_timestamp())
      and (publication.next_attempt_at<=clock_timestamp()
        or publication.state in ('queued','admitted')
          and publication.created_at<=clock_timestamp()-interval '24 hours')
      and exists(select 1 from atum_private.agent_sweep_findings finding
        where finding.occurrence=occurrence.id and finding.state='pending'
          and finding.expires_at>clock_timestamp())
    order by publication.next_attempt_at,publication.outbox_id
    limit p_limit
  ) candidate;
  return v_rows;
end $$;

-- A native publication is staged through the existing signed endpoint even when the general
-- agent-home publisher rollout is disabled. This read authorizes only the exact dispatched Mac
-- sweep; enqueue still performs every signer/home/lease check itself.
create function atum.agent_sweep_native_publication_stage_allowed(
  p_owner uuid,p_agent uuid,p_occurrence uuid)
returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.cloud_occurrences occurrence
    where occurrence.id=p_occurrence and occurrence.owner=p_owner and occurrence.agent=p_agent
      and occurrence.kind='followup_sweep' and occurrence.execution_home='mac'
      and occurrence.state='dispatched')
$$;

-- The generic outbox state stays `queued` on the wire. Its existing retry timestamp is the private
-- settlement gate, so both the targeted inline worker and the cron worker see no claimable row
-- until settlement commits an offer.
create function atum_private.agent_sweep_hold_native_publication()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.operation_kind='job' and exists(select 1 from atum_private.cloud_occurrences occurrence
      where occurrence.id=new.operation_id and occurrence.owner=new.owner_principal
        and occurrence.agent=new.agent_principal and occurrence.kind='followup_sweep'
        and occurrence.execution_home='mac' and occurrence.state='dispatched') then
    new.next_attempt_at:='infinity'::timestamptz;
  end if;
  return new;
end $$;
create trigger hold_native_sweep_publication before insert on atum_private.agent_home_publication_outbox
  for each row execute function atum_private.agent_sweep_hold_native_publication();

create function atum.matrix_agent_sweep_setting_mutate(p_owner uuid,p_assistant uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; prior atum_private.agent_sweep_setting_requests;
  v_request uuid; v_expected bigint; v_enabled boolean; v_hash text; result jsonb; o record;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['profile','requestId','expectedRevision','enabled'])
    or p_input->>'profile'<>'atum.agent-sweep-setting/1' or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',1,9007199254740991) is null
    or jsonb_typeof(p_input->'enabled')<>'boolean' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  s:=atum_private.agent_sweep_ensure(p_owner,p_assistant);
  v_request:=(p_input->>'requestId')::uuid; v_expected:=(p_input->>'expectedRevision')::bigint;
  v_enabled:=(p_input->>'enabled')::boolean;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-setting:'||p_owner::text||':'||v_request::text,316));
  select * into prior from atum_private.agent_sweep_setting_requests where owner=p_owner and request_id=v_request;
  if found then
    if prior.assistant<>p_assistant or prior.request_hash<>v_hash then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict';
    end if;
    return prior.result;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||s.agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=s.agent for update;
  if s.settings_revision<>v_expected then
    result:=jsonb_build_object('_conflict','revision','current',atum_private.agent_sweep_setting_json(s));
  else
    if s.enabled is distinct from v_enabled then
      update atum_private.agent_sweep_state set enabled=v_enabled,settings_revision=settings_revision+1,
        next_due_at=case when v_enabled then clock_timestamp()+interval '10 minutes' else next_due_at end,
        updated_at=clock_timestamp() where agent=s.agent returning * into s;
    end if;
    if not v_enabled then
      for o in select id,state from atum_private.cloud_occurrences
        where agent=s.agent and kind='followup_sweep' and state in ('claimed','dispatched') for update
      loop
        if o.state='claimed' then
          update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
            updated_at=clock_timestamp() where id=o.id;
          update atum_private.cloud_agent_queue set state='dropped',terminal_reason='disabled'
            where occurrence_id=o.id and state in ('queued','waiting_device','taken');
          update atum_private.agent_sweep_state set active_occurrence=null,checks_held=0,models_held=0,
            model_micro_protons_held=0,updated_at=clock_timestamp() where agent=s.agent;
        else
          update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
            where invocation=o.id and task_kind='followup_sweep';
          update atum.matrix_invocations set expires_at=least(expires_at,clock_timestamp()) where fence=o.id;
        end if;
      end loop;
      for o in select id from atum_private.cloud_occurrences
        where agent=s.agent and kind='followup_sweep' and state='completed'
          and sweep_terminal_disposition='offer' and published_event is null for update
      loop perform atum_private.agent_sweep_suppress_offer(o.id,'disabled'); end loop;
    end if;
    select * into s from atum_private.agent_sweep_state where agent=s.agent;
    result:=atum_private.agent_sweep_setting_json(s);
  end if;
  insert into atum_private.agent_sweep_setting_requests(owner,request_id,assistant,request_hash,result)
    values(p_owner,v_request,p_assistant,v_hash,result);
  return result;
end $$;

create function atum.agent_sweep_policy_set(p_mode text,p_canary_owner uuid,p_canary_expires_at timestamptz)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.agent_sweep_policy;
begin
  if p_mode not in ('off','owner_canary','all')
    or (p_mode='owner_canary')<>(p_canary_owner is not null and p_canary_expires_at is not null
      and p_canary_expires_at>clock_timestamp() and p_canary_expires_at<=clock_timestamp()+interval '24 hours')
    or p_mode<>'owner_canary' and (p_canary_owner is not null or p_canary_expires_at is not null)
  then raise exception 'matrix_invalid'; end if;
  if p_canary_owner is not null and not exists(select 1 from atum.principals where id=p_canary_owner and kind='human' and state='active')
    then raise exception 'matrix_denied'; end if;
  update atum_private.agent_sweep_policy set mode=p_mode,canary_owner=p_canary_owner,
    canary_expires_at=p_canary_expires_at,updated_at=clock_timestamp() where singleton returning * into p;
  return jsonb_build_object('mode',p.mode,'canaryOwner',p.canary_owner,
    'canaryExpiresAt',case when p.canary_expires_at is null then null else floor(extract(epoch from p.canary_expires_at)*1000)::bigint end,
    'version',p.version,'policyDigest',p.policy_digest);
end $$;

create function atum_private.agent_sweep_assistant_lifecycle() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent uuid:=case when tg_op='DELETE' then old.principal else new.principal end;
begin
  if tg_op='DELETE' or new.status<>'active' then
    update atum_private.cloud_occurrences set expires_at=least(expires_at,clock_timestamp())
      where agent=v_agent and kind='followup_sweep' and state='dispatched';
    perform atum_private.agent_sweep_recover_expired(v_agent);
    update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
      updated_at=clock_timestamp() where agent=v_agent and kind='followup_sweep' and state='claimed';
    delete from atum_private.agent_sweep_findings where agent=v_agent;
    delete from atum_private.agent_sweep_native_authorizations where agent=v_agent;
    delete from atum_private.agent_sweep_setting_requests where assistant=old.id;
    delete from atum_private.agent_sweep_state where agent=v_agent;
    if tg_op='DELETE' then return old; end if;
    return new;
  end if;
  if new.owner_principal is not null and new.principal is not null
    and exists(select 1 from atum.matrix_agents m where m.owner=new.owner_principal and m.principal=new.principal and m.app_id is null)
  then
    insert into atum_private.agent_sweep_state(agent,owner,assistant,next_due_at)
      values(new.principal,new.owner_principal,new.id,
        atum_private.agent_sweep_next_boundary(new.principal,clock_timestamp()))
      on conflict(agent) do nothing;
  end if;
  return new;
end $$;
create trigger assistant_sweep_lifecycle after insert or update of status or delete on atum.assistants
  for each row execute function atum_private.agent_sweep_assistant_lifecycle();

create function atum_private.agent_sweep_zone_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='INSERT' or new.zone is distinct from old.zone then
    update atum_private.agent_sweep_state set
      next_due_at=atum_private.agent_sweep_next_boundary(agent,clock_timestamp()),
      updated_at=clock_timestamp() where owner=new.owner;
  end if;
  return new;
end $$;
create trigger owner_time_zone_sweep_reschedule after insert or update of zone on atum_private.owner_time_zones
  for each row execute function atum_private.agent_sweep_zone_changed();

create function atum_private.agent_sweep_activity_valid(p_activity jsonb)
returns boolean language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_activity is not null
    and atum_private.json_keys_exact(p_activity,
      array['lastOwnerEvent','lastDialogueAt','busy','pendingWork','pendingApproval','typing'])
    and jsonb_typeof(p_activity->'busy')='boolean'
    and jsonb_typeof(p_activity->'pendingWork')='boolean'
    and jsonb_typeof(p_activity->'pendingApproval')='boolean'
    and jsonb_typeof(p_activity->'typing')='boolean'
    and (p_activity->'lastDialogueAt'='null'::jsonb
      or atum_private.json_int(p_activity->'lastDialogueAt',0,9007199254740991) is not null)
    and (p_activity->'lastOwnerEvent'='null'::jsonb or (
      atum_private.json_keys_exact(p_activity->'lastOwnerEvent',array['eventId','at'])
      and coalesce(p_activity->'lastOwnerEvent'->>'eventId','') ~ '^\$[!-~]+$'
      and length(p_activity->'lastOwnerEvent'->>'eventId')<=1024
      and atum_private.json_int(p_activity->'lastOwnerEvent'->'at',0,9007199254740991) is not null))
$$;

create function atum_private.agent_sweep_defer(p_reason text,p_not_before timestamptz)
returns jsonb language sql stable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('profile','atum.agent-sweep/1','decision','defer','reason',p_reason,
    'notBefore',greatest(0,floor(extract(epoch from p_not_before)*1000)::bigint))
$$;

create function atum_private.agent_sweep_roll_budget_day(
  p_state atum_private.agent_sweep_state,p_zone text,p_now timestamptz)
returns atum_private.agent_sweep_state
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_day date:=(p_now at time zone p_zone)::date; s atum_private.agent_sweep_state;
begin
  if p_state.budget_day is null then
    update atum_private.agent_sweep_state set budget_day=v_day,budget_zone=p_zone,
      updated_at=p_now where agent=p_state.agent returning * into s;
    return s;
  end if;
  if p_state.budget_day<>v_day or p_state.budget_zone<>p_zone then
    -- Travel cannot create a second day while an old-day hold is unresolved. Once no work is held,
    -- roll at the later of the old-zone and new-zone day boundaries.
    if p_state.checks_held>0 or p_state.models_held>0 or p_state.offers_held>0 then return p_state; end if;
    if (p_now at time zone p_state.budget_zone)::date<=p_state.budget_day
      or (p_now at time zone p_zone)::date<=p_state.budget_day then return p_state; end if;
    update atum_private.agent_sweep_state set budget_day=v_day,budget_zone=p_zone,
      daily_call_ceiling_micro_protons=null,checks_held=0,checks_used=0,models_held=0,models_used=0,
      offers_held=0,offers_used=0,model_micro_protons_held=0,model_micro_protons_used=0,
      updated_at=p_now where agent=p_state.agent returning * into s;
    return s;
  end if;
  return p_state;
end $$;

create function atum_private.agent_sweep_recover_expired(p_agent uuid)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; o atum_private.cloud_occurrences; receipts jsonb:='[]'::jsonb;
  v_tx uuid:=gen_random_uuid(); v_result jsonb; v_reservation_state text;
begin
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  if not found or s.active_occurrence is null then return false; end if;
  select * into o from atum_private.cloud_occurrences where id=s.active_occurrence and agent=p_agent for update;
  if not found or o.state not in ('claimed','dispatched') or o.expires_at>clock_timestamp() then return false; end if;
  if o.state='claimed' then
    update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',lease_token=null,
      updated_at=clock_timestamp() where id=o.id;
    update atum_private.cloud_agent_queue set state='dropped',terminal_reason='expired'
      where occurrence_id=o.id and state in ('queued','waiting_device','taken');
    update atum_private.agent_sweep_state set active_occurrence=null,
      next_due_at=atum_private.agent_sweep_next_boundary(agent,clock_timestamp()),updated_at=clock_timestamp()
      where agent=p_agent;
    return true;
  end if;
  update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
    where invocation=o.id and task_kind='followup_sweep';
  if o.execution_home='cloud' and o.reservation is not null then
    -- 0217 may already have closed the admission under `expiry:<reservation>` (or a concurrent
    -- expiry may win this row). Recovery still has to finish the occurrence/queue/state cleanup;
    -- only an admission that is still open is settled here.
    select state into v_reservation_state from atum.cloud_admission_reservations
      where id=o.reservation for update;
    if found and v_reservation_state<>'settled' then
      select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,
        'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
        into receipts from atum.cloud_admission_model_calls where reservation=o.reservation;
      perform atum.cloud_admission_settle(o.reservation,'sweep-recover:'||o.id::text,receipts,120);
    end if;
  end if;
  if o.execution_home='cloud' then
    insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
      values(o.id,'uncertain',120) on conflict(invocation) do nothing;
    update atum.matrix_invocations set state='completed',expires_at=least(expires_at,clock_timestamp()),
        transaction_id=coalesce(transaction_id,v_tx) where fence=o.id returning transaction_id into v_tx;
  end if;
  v_result:=jsonb_build_object('profile','atum.agent-sweep/1','state','settled','occurrenceId',o.id,
    'outcome','uncertain','disposition','none','receiptId',v_tx,
    'settingsRevision',o.sweep_settings_revision,
    'nextDueAt',floor(extract(epoch from atum_private.agent_sweep_next_boundary(o.agent,clock_timestamp()))*1000)::bigint,
    'publication',jsonb_build_object('state','none'));
  update atum_private.cloud_occurrences set state='completed',outcome='uncertain',transaction_id=coalesce(transaction_id,v_tx),
    sweep_result_fingerprint=coalesce(sweep_result_fingerprint,repeat('0',64)),
    sweep_settlement_request_hash=coalesce(sweep_settlement_request_hash,repeat('0',64)),
    sweep_requested_disposition='none',sweep_terminal_disposition='none',
    sweep_source_digest=coalesce(sweep_source_digest,repeat('0',64)),sweep_source_status='[]'::jsonb,
    sweep_finding_hashes='[]'::jsonb,sweep_receipt_id=v_tx,sweep_settlement_result=v_result,
    updated_at=clock_timestamp() where id=o.id;
  if o.execution_home='cloud' then
    update atum_private.cloud_agent_queue set state='done',terminal_reason='uncertain'
      where occurrence_id=o.id and state in ('queued','waiting_device','taken');
  end if;
  delete from atum_private.cloud_agent_outbox where occurrence_id=o.id and state='committed';
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
      lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
    where operation_kind='job' and operation_id=o.id and state in ('queued','admitted');
  delete from atum_private.agent_home_publication_payloads payload
    where exists(select 1 from atum_private.agent_home_publication_outbox publication
      where publication.outbox_id=payload.outbox_id and publication.operation_kind='job'
        and publication.operation_id=o.id and publication.state='refused');
  delete from atum_private.agent_sweep_findings where occurrence=o.id and state='pending';
  update atum_private.agent_sweep_state set active_occurrence=null,
    checks_held=greatest(0,checks_held-1),checks_used=least(12,checks_used+1),
    models_held=greatest(0,models_held-1),models_used=least(8,models_used+1),
    model_micro_protons_held=greatest(0,model_micro_protons_held-coalesce(o.sweep_model_hold_micro_protons,0)),
    model_micro_protons_used=least(9007199254740991,
      model_micro_protons_used+coalesce(o.sweep_model_hold_micro_protons,0)),
    next_due_at=atum_private.agent_sweep_next_boundary(agent,clock_timestamp()),updated_at=clock_timestamp()
    where agent=p_agent;
  return true;
end $$;

create function atum_private.agent_sweep_claim(
  p_owner uuid,p_agent uuid,p_assistant uuid,p_executor uuid,p_execution_home text,
  p_lease_token uuid,p_lease_expires timestamptz,p_authority jsonb,p_input jsonb,p_queue boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy;
  o atum_private.cloud_occurrences; prior atum_private.cloud_occurrences;
  v_now timestamptz:=clock_timestamp(); v_zone text; v_room text;
  v_hash text; v_request uuid; v_at bigint; v_expiry timestamptz;
  v_owner_event text; v_owner_event_at bigint;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','operation','requestId','leaseToken','activity'])
    or p_input->>'profile'<>'atum.agent-sweep/1' or p_input->>'operation'<>'claim'
    or not atum_private.json_uuid(p_input->'requestId') or not atum_private.json_uuid(p_input->'leaseToken')
    or (p_input->>'leaseToken')::uuid<>p_lease_token
    or not atum_private.agent_sweep_activity_valid(p_input->'activity')
    or p_execution_home not in ('cloud','mac') or p_authority is null
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into prior from atum_private.cloud_occurrences
    where agent=p_agent and kind='followup_sweep' and sweep_claim_request=v_request;
  if found then
    if prior.sweep_claim_fingerprint<>v_hash then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    if prior.state in ('claimed','dispatched') then
      select * into p from atum_private.agent_sweep_policy where singleton;
      return jsonb_build_object('profile','atum.agent-sweep/1','decision','claimed',
        'occurrenceId',prior.id,'occurrenceAt',prior.occurrence_at_ms,
        'expiresAt',floor(extract(epoch from prior.expires_at)*1000)::bigint,
        'settingsRevision',prior.sweep_settings_revision,'ownerTimeZone',
          (select zone from atum_private.owner_time_zones where owner=p_owner),
        'policy',atum_private.agent_sweep_policy_json(p),
        'sourceWatermarks',(select source_watermarks from atum_private.agent_sweep_state where agent=p_agent));
    end if;
    return atum_private.agent_sweep_defer('not_due',
      (select next_due_at from atum_private.agent_sweep_state where agent=p_agent));
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  perform atum_private.agent_sweep_recover_expired(p_agent);
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  if not found or s.owner<>p_owner or s.assistant<>p_assistant then raise exception 'matrix_denied'; end if;
  select * into p from atum_private.agent_sweep_policy where singleton for share;
  if p.mode='off' or p.mode='owner_canary' and (p.canary_owner<>p_owner or p.canary_expires_at<=v_now) then
    return atum_private.agent_sweep_defer('policy_off',v_now+interval '30 seconds'); end if;
  if not s.enabled then return atum_private.agent_sweep_defer('disabled',v_now+interval '10 minutes'); end if;
  if s.active_occurrence is not null then
    return atum_private.agent_sweep_defer('active_occurrence',v_now+interval '30 seconds'); end if;
  select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
  if v_zone is null then return atum_private.agent_sweep_defer('missing_time_zone',v_now+interval '5 minutes'); end if;
  -- Source polling continues outside the normal delivery window so new evidence can be classified.
  -- The settle path below admits quiet-hour publication only for harm_before_morning.
  if s.next_due_at>v_now then return atum_private.agent_sweep_defer('not_due',s.next_due_at); end if;
  if s.next_judgment_at is not null and s.next_judgment_at>v_now then
    return atum_private.agent_sweep_defer('judgment_backoff',s.next_judgment_at); end if;
  if (p_input->'activity'->>'busy')::boolean or (p_input->'activity'->>'typing')::boolean then
    return atum_private.agent_sweep_defer('busy',v_now+interval '30 seconds'); end if;
  if (p_input->'activity'->>'pendingWork')::boolean or (p_input->'activity'->>'pendingApproval')::boolean then
    return atum_private.agent_sweep_defer('pending_work',v_now+interval '1 minute'); end if;
  if p_input->'activity'->'lastDialogueAt'='null'::jsonb
    or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now)*1000)::bigint
    or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint
  then return atum_private.agent_sweep_defer('owner_active',v_now+interval '10 minutes'); end if;
  select room_id into v_room from atum_private.canonical_rooms where owner=p_owner and agent=p_agent;
  if v_room is null then return atum_private.agent_sweep_defer('home_unavailable',v_now+interval '5 minutes'); end if;
  if exists(select 1 from atum.matrix_invocations where owner=p_owner and agent=p_agent
      and state in ('claimed','dispatched') and expires_at>v_now)
    or exists(select 1 from atum_private.cloud_agent_queue where agent_principal=p_agent
      and state in ('queued','waiting_device','taken')) then
    return atum_private.agent_sweep_defer('pending_work',v_now+interval '30 seconds');
  end if;
  if p_input->'activity'->'lastOwnerEvent'<>'null'::jsonb then
    v_owner_event:=p_input->'activity'->'lastOwnerEvent'->>'eventId';
    v_owner_event_at:=(p_input->'activity'->'lastOwnerEvent'->>'at')::bigint;
  end if;
  v_at:=floor(extract(epoch from s.next_due_at)*1000)::bigint;
  v_expiry:=least(p_lease_expires,v_now+interval '120 seconds');
  if v_expiry<=v_now then return atum_private.agent_sweep_defer('stale_lease',v_now+interval '30 seconds'); end if;
  insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,
      definition_digest,catchup_window_ms,room,state,lease_token,expires_at,kind,execution_home,
      sweep_settings_revision,sweep_policy_version,sweep_claim_request,sweep_claim_fingerprint,
      sweep_claim_owner_event,sweep_claim_owner_event_at_ms,sweep_authority)
    values(p_owner,p_agent,p_executor,'sys_followup_sweep_v1',v_at,p.definition_digest,120000,v_room,
      'claimed',p_lease_token,v_expiry,'followup_sweep',p_execution_home,s.settings_revision,1,
      v_request,v_hash,v_owner_event,v_owner_event_at,p_authority)
    returning * into o;
  update atum_private.agent_sweep_state set active_occurrence=o.id,last_claimed_at=v_now,updated_at=v_now
    where agent=p_agent returning * into s;
  if p_queue then
    insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,
      occurrence_id,origin_kind,state)
    values(p_owner,p_agent,'occurrence',v_room,o.id,'schedule','queued');
  end if;
  return jsonb_build_object('profile','atum.agent-sweep/1','decision','claimed','occurrenceId',o.id,
    'occurrenceAt',o.occurrence_at_ms,'expiresAt',floor(extract(epoch from o.expires_at)*1000)::bigint,
    'settingsRevision',s.settings_revision,'ownerTimeZone',v_zone,
    'policy',atum_private.agent_sweep_policy_json(p),'sourceWatermarks',s.source_watermarks);
end $$;

create function atum_private.agent_sweep_cancel_claim(
  p_occurrence uuid,p_reason text,p_next timestamptz)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences;
begin
  select * into o from atum_private.cloud_occurrences where id=p_occurrence and kind='followup_sweep' for update;
  if not found or o.state<>'claimed' then return; end if;
  update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
    updated_at=clock_timestamp() where id=o.id;
  update atum_private.cloud_agent_queue set state='dropped',terminal_reason=left(p_reason,32)
    where occurrence_id=o.id and state in ('queued','waiting_device','taken');
  update atum_private.agent_sweep_state set active_occurrence=null,next_due_at=p_next,
    updated_at=clock_timestamp() where agent=o.agent and active_occurrence=o.id;
end $$;

create function atum_private.agent_sweep_cloud_dispatch(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; l atum_private.matrix_executor_leases;
  o atum_private.cloud_occurrences; s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy;
  q atum_private.cloud_agent_queue; g bigint; b jsonb; v_now timestamptz:=clock_timestamp();
  v_zone text; v_day date; v_call bigint; v_daily bigint; v_google text; v_alias text;
  v_token text; v_raw bytea; v_expiry timestamptz; v_funding_lane text; v_grant jsonb;
  v_owner_event text; v_owner_event_at bigint; v_hash text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','operation','occurrenceId','leaseToken','activity'])
    or p_input->>'profile'<>'atum.agent-sweep/1' or p_input->>'operation'<>'dispatch'
    or not atum_private.json_uuid(p_input->'occurrenceId') or not atum_private.json_uuid(p_input->'leaseToken')
    or not atum_private.agent_sweep_activity_valid(p_input->'activity')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud';
  if not found or not atum_private.cloud_owner_serial(e.owner) then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and state='active' for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent and executor=e.executor for share;
  if e.state<>'active' or e.trust<>'trusted' or x.id is null or x.expires_at<=v_now
    or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now
  then raise exception 'matrix_denied' using detail='stale_lease'; end if;
  select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid
    and owner=e.owner and agent=e.agent and executor=e.executor and kind='followup_sweep';
  if not found then raise exception 'matrix_not_found'; end if;
  if o.state='dispatched' then return atum_private.agent_sweep_defer('active_occurrence',o.expires_at); end if;
  if o.state<>'claimed' then return atum_private.agent_sweep_defer('not_due',v_now+interval '2 hours'); end if;
  select zone into v_zone from atum_private.owner_time_zones where owner=e.owner;
  if v_zone is null then
    perform atum_private.agent_sweep_cancel_claim(o.id,'missing_time_zone',v_now+interval '5 minutes');
    return atum_private.agent_sweep_defer('missing_time_zone',v_now+interval '5 minutes');
  end if;
  select * into p from atum_private.agent_sweep_policy where singleton;
  v_google:=atum_private.google_route_state(e.owner,e.agent);
  v_call:=case when v_google='none' then p.managed_call_ceiling_micro_protons
    else p.google_call_ceiling_micro_protons end;
  v_alias:=case when v_google='none' then 'nguyet-thuc' else 'google-protected' end;
  v_day:=(v_now at time zone v_zone)::date;
  -- Preserve the existing model/admission/owner order before taking the sweep state row.
  perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:'||e.agent::text||':'||to_char(
    (v_now at time zone 'Asia/Ho_Chi_Minh')::date,'YYYY-MM-DD'),0));
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission:sweep:'||o.id::text,0));
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission_owner:'||e.owner::text,0));
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||e.agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=e.agent for update;
  select * into o from atum_private.cloud_occurrences where id=o.id for update;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then
    perform atum_private.agent_sweep_cancel_claim(o.id,'disabled',v_now+interval '10 minutes');
    return atum_private.agent_sweep_defer('disabled',v_now+interval '10 minutes');
  end if;
  if p.mode='off' or p.mode='owner_canary' and (p.canary_owner<>e.owner or p.canary_expires_at<=v_now) then
    perform atum_private.agent_sweep_cancel_claim(o.id,'policy_off',v_now+interval '30 seconds');
    return atum_private.agent_sweep_defer('policy_off',v_now+interval '30 seconds');
  end if;
  if o.state<>'claimed' or o.lease_token<>l.token or o.expires_at<=v_now then
    return atum_private.agent_sweep_defer('stale_lease',v_now+interval '30 seconds'); end if;
  if (p_input->'activity'->>'busy')::boolean or (p_input->'activity'->>'typing')::boolean then
    perform atum_private.agent_sweep_cancel_claim(o.id,'busy',v_now+interval '10 minutes');
    return atum_private.agent_sweep_defer('busy',v_now+interval '10 minutes'); end if;
  if (p_input->'activity'->>'pendingWork')::boolean or (p_input->'activity'->>'pendingApproval')::boolean then
    perform atum_private.agent_sweep_cancel_claim(o.id,'pending_work',v_now+interval '10 minutes');
    return atum_private.agent_sweep_defer('pending_work',v_now+interval '10 minutes'); end if;
  if p_input->'activity'->'lastOwnerEvent'<>'null'::jsonb then
    v_owner_event:=p_input->'activity'->'lastOwnerEvent'->>'eventId';
    v_owner_event_at:=(p_input->'activity'->'lastOwnerEvent'->>'at')::bigint;
  end if;
  if v_owner_event is distinct from o.sweep_claim_owner_event
    or v_owner_event_at is distinct from o.sweep_claim_owner_event_at_ms
    or p_input->'activity'->'lastDialogueAt'='null'::jsonb
    or (p_input->'activity'->>'lastDialogueAt')::bigint>
      floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then
    perform atum_private.agent_sweep_cancel_claim(o.id,'owner_active',v_now+interval '10 minutes');
    return atum_private.agent_sweep_defer('owner_active',v_now+interval '10 minutes');
  end if;
  select generation into g from atum_private.cloud_lease_generations where agent=e.agent;
  select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and occurrence_id=o.id for update;
  v_hash:=atum_private.lease_token_hash(l.token::text);
  if not found or q.state<>'taken' or q.taken_lease_generation is distinct from g
    or q.taken_lease_token_hash is distinct from v_hash or q.dispatched then
    return atum_private.agent_sweep_defer('pending_work',v_now+interval '30 seconds'); end if;
  s:=atum_private.agent_sweep_roll_budget_day(s,v_zone,v_now);
  if s.budget_day<>v_day or s.checks_held+s.checks_used>=p.source_checks_per_day
    or s.models_held+s.models_used>=p.model_attempts_per_day then
    perform atum_private.agent_sweep_cancel_claim(o.id,'cap_exhausted',atum_private.agent_sweep_next_boundary(e.agent,v_now));
    return atum_private.agent_sweep_defer('cap_exhausted',atum_private.agent_sweep_next_boundary(e.agent,v_now));
  end if;
  if s.daily_call_ceiling_micro_protons is null then
    update atum_private.agent_sweep_state set daily_call_ceiling_micro_protons=v_call where agent=e.agent returning * into s;
  elsif v_call>s.daily_call_ceiling_micro_protons then
    perform atum_private.agent_sweep_cancel_claim(o.id,'cap_exhausted',atum_private.agent_sweep_next_boundary(e.agent,v_now));
    return atum_private.agent_sweep_defer('cap_exhausted',atum_private.agent_sweep_next_boundary(e.agent,v_now));
  end if;
  v_daily:=s.daily_call_ceiling_micro_protons*p.model_attempts_per_day;
  if s.model_micro_protons_held+s.model_micro_protons_used+v_call>v_daily then
    perform atum_private.agent_sweep_cancel_claim(o.id,'cap_exhausted',atum_private.agent_sweep_next_boundary(e.agent,v_now));
    return atum_private.agent_sweep_defer('cap_exhausted',atum_private.agent_sweep_next_boundary(e.agent,v_now));
  end if;
  b:=atum.cloud_admission_reserve(e.owner,e.agent,
    jsonb_build_object('kind','followup_sweep','occurrenceId',o.id,'scheduleId','sys_followup_sweep_v1'),
    'sweep:'||o.id::text,v_call,120);
  if b->>'state'<>'reserved' then
    perform atum_private.agent_sweep_cancel_claim(o.id,coalesce(b->>'reason','unfunded'),
      atum_private.agent_sweep_next_boundary(e.agent,v_now));
    return atum_private.agent_sweep_defer(
      case coalesce(b->>'reason','') when 'busy' then 'busy' when 'daily_cap_exhausted' then 'cap_exhausted'
        when 'entitlement_required' then 'entitlement_required' when 'hire_paused' then 'hire_paused' else 'unfunded' end,
      atum_private.agent_sweep_next_boundary(e.agent,v_now));
  end if;
  v_expiry:=least(x.expires_at,l.expires_at,v_now+interval '120 seconds');
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,
      agent_device,fence,state,expires_at,admission,lease_token)
    values(o.room,'$atum-occurrence-'||o.id::text,e.agent,e.owner,e.executor,o.definition_digest,
      'ATUM_SWEEP',x.device,o.id,'dispatched',v_expiry,'automatic',l.token);
  v_raw:=extensions.gen_random_bytes(32);
  v_token:=replace(translate(encode(v_raw,'base64'),'+/','-_'),'=','');
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,
      invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at,
      model_alias,model_choice,model_effort,model_policy_digest,model_context_tokens,
      model_output_tokens,model_max_turn_micro_protons,task_kind)
  select encode(extensions.digest(v_token,'sha256'),'hex'),e.owner,e.agent,e.id,e.executor,e.controller,
      o.id,(b->>'reservationId')::uuid,l.token,jsonb_build_array(v_alias),v_call,b->>'funding',v_expiry,
      v_alias,v_alias,'medium',case when v_google='none' then mp.policy_digest
        else 'ec29ded74774b309aebda8ab979bb2c77a827965d9be34eec92612f8a9af520c' end,
      case when v_google='none' then c.context_tokens else 1032192 end,
      case when v_google='none' then c.max_output_tokens else 16384 end,v_call,'followup_sweep'
    from atum_private.matrix_model_policy mp
    left join atum_private.matrix_model_catalog c on c.alias='nguyet-thuc' and c.active
    where mp.singleton and mp.active;
  if not found then raise exception 'unavailable'; end if;
  v_funding_lane:=case b->>'funding' when 'trial' then 'cloud_trial' else 'cloud_wallet' end;
  update atum_private.cloud_occurrences set state='dispatched',reservation=(b->>'reservationId')::uuid,
    expires_at=v_expiry,sweep_funding_lane=v_funding_lane,sweep_model_hold_micro_protons=v_call,
    updated_at=v_now where id=o.id;
  update atum_private.cloud_agent_queue set dispatched=true,invocation_id=o.id
    where agent_principal=e.agent and seq=q.seq;
  update atum_private.agent_sweep_state set checks_held=checks_held+1,models_held=models_held+1,
    model_micro_protons_held=model_micro_protons_held+v_call,updated_at=v_now where agent=e.agent;
  v_grant:=case when v_google='none' then jsonb_build_object(
      'kind','managed','token',v_token,'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,
      'contextBudget',8000,'outputBudget',1000,'maxTurnMicroProtons',v_call,
      'ceilingMicroProtons',v_call,'funding',b->>'funding','alias','nguyet-thuc','model','nguyet-thuc',
      'effort','medium','policyDigest',(select policy_digest from atum_private.matrix_model_policy where singleton))
    else jsonb_build_object('kind','google_protected','token',v_token,
      'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,'contextBudget',8000,'outputBudget',1000,
      'maxTurnMicroProtons',v_call,'ceilingMicroProtons',v_call,'funding',b->>'funding',
      'alias','google-protected','model','google-protected','googlePolicy','limited_use_v1','latchState',v_google) end;
  return jsonb_build_object('profile','atum.agent-sweep/1','decision','dispatched','occurrenceId',o.id,
    'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,'settingsRevision',o.sweep_settings_revision,
    'authorization',jsonb_build_object('kind','cloud','budget',jsonb_build_object(
      'reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',v_call,
      'computeSeconds',120,'firstAdmission',(b->>'firstAdmission')::boolean),'grant',v_grant));
end $$;

create function atum_private.agent_sweep_native_home_admit(
  p_owner uuid,p_agent uuid,p_meta jsonb,p_home jsonb,p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.agent_home_placements; e record; k atum_private.agent_home_mac_executor_keys;
begin
  if p_meta is null or p_home is null or not coalesce(p_signature_valid,false)
    or p_meta->>'signer'<>'mac_executor' or p_meta->>'signerKeyId' is distinct from p_signer_key_id
    or not atum_private.json_uuid(p_meta->'deviceServiceId')
    or not atum_private.json_keys_exact(p_home,array[
      'ownerUserId','agentPrincipal','homeId','homeEpoch','executorTerm','leaseId','leaseExpiresAtPlatform'])
    or not atum_private.json_uuid(p_home->'agentPrincipal') or not atum_private.json_uuid(p_home->'homeId')
    or not atum_private.json_uuid(p_home->'leaseId') then
    return jsonb_build_object('outcome','refused','reason','stale_authority');
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for share;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  select * into k from atum_private.agent_home_mac_executor_keys
    where device_service_id=(p_meta->>'deviceServiceId')::uuid and key_id=p_signer_key_id and status='active' for share;
  if p.home_id is null or p.state<>'active' or p.location_kind<>'mac' or p.active_move_id is not null
    or p.location_device_service_id is distinct from (p_meta->>'deviceServiceId')::uuid
    or k.device_service_id is null or e.executor is null or e.location_kind<>'mac'
    or e.device_service is distinct from p.location_device_service_id
    or p_home->>'ownerUserId' is distinct from
      (select matrix_user from atum_private.human_matrix_users where principal=p_owner)
    or (p_home->>'agentPrincipal')::uuid<>p_agent or (p_home->>'homeId')::uuid<>p.home_id
    or atum_private.json_int(p_home->'homeEpoch',1,9007199254740991) is distinct from p.home_epoch
    or atum_private.json_int(p_home->'executorTerm',1,9007199254740991) is distinct from e.executor_term
    or (p_home->>'leaseId')::uuid<>e.lease_id
    or atum_private.json_int(p_home->'leaseExpiresAtPlatform',0,9007199254740991)
      is distinct from floor(extract(epoch from e.lease_expires)*1000)::bigint
    or e.lease_expires<=clock_timestamp()
  then return jsonb_build_object('outcome','refused','reason','stale_authority'); end if;
  return jsonb_build_object('outcome','accepted','executor',e.executor,'leaseId',e.lease_id,
    'leaseExpiresAt',floor(extract(epoch from e.lease_expires)*1000)::bigint,
    'deviceServiceId',e.device_service,'homeId',p.home_id,'homeEpoch',p.home_epoch,
    'executorTerm',e.executor_term);
end $$;

create function atum_private.agent_sweep_native_dispatch(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare req jsonb:=p_input->'request'; fence jsonb:=p_input->'fence'; meta jsonb:=p_input->'meta';
  admitted jsonb; o atum_private.cloud_occurrences; s atum_private.agent_sweep_state;
  p atum_private.agent_sweep_policy; placement atum_private.agent_home_placements; e record;
  choice atum_private.matrix_model_destination_choices; v_now timestamptz:=clock_timestamp();
  v_zone text; v_day date; v_google text; v_call bigint:=0; v_daily bigint; v_lane text;
  v_destination jsonb; v_protection jsonb; v_auth uuid:=gen_random_uuid(); v_attribution uuid:=gen_random_uuid();
  v_owner_event text; v_owner_event_at bigint; v_expiry timestamptz;
begin
  if req is null or not atum_private.json_keys_exact(req,
      array['profile','operation','occurrenceId','leaseToken','activity'])
    or req->>'profile'<>'atum.agent-sweep/1' or req->>'operation'<>'dispatch'
    or not atum_private.json_uuid(req->'occurrenceId') or not atum_private.json_uuid(req->'leaseToken')
    or not atum_private.agent_sweep_activity_valid(req->'activity')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'work_admission',fence,
    p_signer_key_id,p_signature_valid);
  if admitted->>'outcome'<>'accepted' then
    return atum_private.agent_sweep_defer('stale_lease',v_now+interval '30 seconds'); end if;
  select * into placement from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for share;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  if placement.location_kind<>'mac' or placement.location_device_service_id is null
    or e.location_kind<>'mac' or e.device_service is distinct from placement.location_device_service_id
    or e.lease_id::text is distinct from req->>'leaseToken' then
    return atum_private.agent_sweep_defer('stale_lease',v_now+interval '30 seconds'); end if;
  select * into o from atum_private.cloud_occurrences where id=(req->>'occurrenceId')::uuid
    and owner=p_owner and agent=p_agent and executor=e.executor and kind='followup_sweep';
  if not found then raise exception 'matrix_not_found'; end if;
  if o.state='dispatched' then return atum_private.agent_sweep_defer('active_occurrence',o.expires_at); end if;
  if o.state<>'claimed' then return atum_private.agent_sweep_defer('not_due',v_now+interval '2 hours'); end if;
  select * into p from atum_private.agent_sweep_policy where singleton;
  select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
  if v_zone is null then
    perform atum_private.agent_sweep_cancel_claim(o.id,'missing_time_zone',v_now+interval '5 minutes');
    return atum_private.agent_sweep_defer('missing_time_zone',v_now+interval '5 minutes'); end if;
  v_day:=(v_now at time zone v_zone)::date;
  v_google:=atum_private.google_route_state(p_owner,p_agent);
  select * into choice from atum_private.matrix_model_destination_choices
    where owner=p_owner and agent=p_agent and destination='mac:'||placement.location_device_service_id::text;
  if choice.owner is null or choice.source='atum' then
    v_destination:=jsonb_build_object('destination','mac:'||placement.location_device_service_id::text,
      'source','atum','model','nguyet-thuc','effort','medium');
    v_lane:='atum_managed'; v_call:=p.managed_call_ceiling_micro_protons;
  else
    v_destination:=jsonb_build_object('destination',choice.destination,'source',choice.source,
      'model',choice.model,'effort',choice.effort);
    v_lane:='connected_provider'; v_call:=0;
  end if;
  if v_google<>'none' then
    v_lane:='atum_managed'; v_call:=p.google_call_ceiling_micro_protons;
    v_protection:=jsonb_build_object('kind','google_protected','googlePolicy','limited_use_v1','latchState',v_google);
  else v_protection:=jsonb_build_object('kind','standard'); end if;
  if v_lane='atum_managed' then
    perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:'||p_agent::text||':'||to_char(
      (v_now at time zone 'Asia/Ho_Chi_Minh')::date,'YYYY-MM-DD'),0));
    if atum_private.matrix_model_daily_cap_refusal(p_owner,p_agent,
        (v_now at time zone 'Asia/Ho_Chi_Minh')::date) is not null then
      perform atum_private.agent_sweep_cancel_claim(o.id,'cap_exhausted',atum_private.agent_sweep_next_boundary(p_agent,v_now));
      return atum_private.agent_sweep_defer('cap_exhausted',atum_private.agent_sweep_next_boundary(p_agent,v_now));
    end if;
  end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  select * into o from atum_private.cloud_occurrences where id=o.id for update;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then
    perform atum_private.agent_sweep_cancel_claim(o.id,'disabled',v_now+interval '10 minutes');
    return atum_private.agent_sweep_defer('disabled',v_now+interval '10 minutes'); end if;
  if p.mode='off' or p.mode='owner_canary' and (p.canary_owner<>p_owner or p.canary_expires_at<=v_now) then
    perform atum_private.agent_sweep_cancel_claim(o.id,'policy_off',v_now+interval '30 seconds');
    return atum_private.agent_sweep_defer('policy_off',v_now+interval '30 seconds'); end if;
  if o.state<>'claimed' or o.lease_token<>e.lease_id or o.expires_at<=v_now then
    return atum_private.agent_sweep_defer('stale_lease',v_now+interval '30 seconds'); end if;
  if (req->'activity'->>'busy')::boolean or (req->'activity'->>'typing')::boolean then
    perform atum_private.agent_sweep_cancel_claim(o.id,'busy',v_now+interval '10 minutes');
    return atum_private.agent_sweep_defer('busy',v_now+interval '10 minutes'); end if;
  if (req->'activity'->>'pendingWork')::boolean or (req->'activity'->>'pendingApproval')::boolean then
    perform atum_private.agent_sweep_cancel_claim(o.id,'pending_work',v_now+interval '10 minutes');
    return atum_private.agent_sweep_defer('pending_work',v_now+interval '10 minutes'); end if;
  if req->'activity'->'lastOwnerEvent'<>'null'::jsonb then
    v_owner_event:=req->'activity'->'lastOwnerEvent'->>'eventId';
    v_owner_event_at:=(req->'activity'->'lastOwnerEvent'->>'at')::bigint;
  end if;
  if v_owner_event is distinct from o.sweep_claim_owner_event
    or v_owner_event_at is distinct from o.sweep_claim_owner_event_at_ms
    or req->'activity'->'lastDialogueAt'='null'::jsonb
    or (req->'activity'->>'lastDialogueAt')::bigint>
      floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then
    perform atum_private.agent_sweep_cancel_claim(o.id,'owner_active',v_now+interval '10 minutes');
    return atum_private.agent_sweep_defer('owner_active',v_now+interval '10 minutes');
  end if;
  s:=atum_private.agent_sweep_roll_budget_day(s,v_zone,v_now);
  if s.budget_day<>v_day or s.checks_held+s.checks_used>=p.source_checks_per_day
    or s.models_held+s.models_used>=p.model_attempts_per_day then
    perform atum_private.agent_sweep_cancel_claim(o.id,'cap_exhausted',atum_private.agent_sweep_next_boundary(p_agent,v_now));
    return atum_private.agent_sweep_defer('cap_exhausted',atum_private.agent_sweep_next_boundary(p_agent,v_now)); end if;
  if v_call>0 then
    if s.daily_call_ceiling_micro_protons is null then
      update atum_private.agent_sweep_state set daily_call_ceiling_micro_protons=v_call where agent=p_agent returning * into s;
    elsif v_call>s.daily_call_ceiling_micro_protons then
      perform atum_private.agent_sweep_cancel_claim(o.id,'cap_exhausted',atum_private.agent_sweep_next_boundary(p_agent,v_now));
      return atum_private.agent_sweep_defer('cap_exhausted',atum_private.agent_sweep_next_boundary(p_agent,v_now));
    end if;
    v_daily:=s.daily_call_ceiling_micro_protons*p.model_attempts_per_day;
    if s.model_micro_protons_held+s.model_micro_protons_used+v_call>v_daily then
      perform atum_private.agent_sweep_cancel_claim(o.id,'cap_exhausted',atum_private.agent_sweep_next_boundary(p_agent,v_now));
      return atum_private.agent_sweep_defer('cap_exhausted',atum_private.agent_sweep_next_boundary(p_agent,v_now));
    end if;
  end if;
  v_expiry:=least(e.lease_expires,v_now+interval '120 seconds');
  insert into atum_private.agent_sweep_native_authorizations(
    authorization_id,occurrence,owner,agent,device_service_id,attribution_id,lane,destination,
    protection,max_model_micro_protons,expires_at)
  values(v_auth,o.id,p_owner,p_agent,placement.location_device_service_id,v_attribution,v_lane,
    v_destination,v_protection,case when v_call>0 then v_call end,v_expiry);
  update atum_private.cloud_occurrences set state='dispatched',expires_at=v_expiry,
    sweep_funding_lane=case v_lane when 'atum_managed' then 'native_atum' else 'native_connected' end,
    sweep_model_hold_micro_protons=v_call,sweep_authority=fence,updated_at=v_now where id=o.id;
  update atum_private.agent_sweep_state set checks_held=checks_held+1,models_held=models_held+1,
    model_micro_protons_held=model_micro_protons_held+v_call,updated_at=v_now where agent=p_agent;
  return jsonb_build_object('profile','atum.agent-sweep/1','decision','dispatched','occurrenceId',o.id,
    'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,'settingsRevision',o.sweep_settings_revision,
    'authorization',jsonb_build_object('kind','native','authorizationId',v_auth,
      'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,'destination',v_destination,
      'protection',v_protection,'attribution',jsonb_build_object('id',v_attribution,'lane',v_lane),
      'limits',jsonb_build_object('activeComputeSeconds',120,'calls',1,'inputTokens',8000,
        'outputTokens',1000,'maxModelMicroProtons',case when v_call>0 then to_jsonb(v_call) else 'null'::jsonb end)));
end $$;

create function atum_private.agent_sweep_settle_valid(p_input jsonb)
returns boolean language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare item jsonb; v_disposition text; v_outcome text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array[
      'profile','operation','occurrenceId','leaseToken','resultFingerprint','usage','scan',
      'ownerEventWatermark','commit','outcome','disposition','findingHashes','outbox'],array['urgency'])
    or p_input->>'profile'<>'atum.agent-sweep/1' or p_input->>'operation'<>'settle'
    or not atum_private.json_uuid(p_input->'occurrenceId') or not atum_private.json_uuid(p_input->'leaseToken')
    or coalesce(p_input->>'resultFingerprint','') !~ '^[a-f0-9]{64}$'
    or not atum_private.json_keys_exact(p_input->'usage',array[
      'computeSeconds','modelAttempts','inputTokens','outputTokens','modelMicroProtons'])
    or atum_private.json_int(p_input->'usage'->'computeSeconds',0,120) is null
    or atum_private.json_int(p_input->'usage'->'modelAttempts',0,1) is null
    or atum_private.json_int(p_input->'usage'->'inputTokens',0,8000) is null
    or atum_private.json_int(p_input->'usage'->'outputTokens',0,1000) is null
    or atum_private.json_int(p_input->'usage'->'modelMicroProtons',0,9007199254740991) is null
    or ((p_input->'usage'->>'modelAttempts')::integer=0 and (
      (p_input->'usage'->>'inputTokens')::integer<>0 or (p_input->'usage'->>'outputTokens')::integer<>0
      or (p_input->'usage'->>'modelMicroProtons')::bigint<>0))
    or not atum_private.json_keys_exact(p_input->'scan',array['digest','watermarks','sources'])
    or coalesce(p_input->'scan'->>'digest','') !~ '^[a-f0-9]{64}$'
    or not atum_private.json_keys_exact(p_input->'scan'->'watermarks',array[
      'googleMail','googleCalendar','atumChats','conversation','memory'])
    or jsonb_typeof(p_input->'scan'->'sources')<>'array'
    or jsonb_array_length(p_input->'scan'->'sources')>5
    or jsonb_typeof(p_input->'findingHashes')<>'array' or jsonb_array_length(p_input->'findingHashes')>3
  then return false; end if;
  foreach item in array array[
    p_input->'scan'->'watermarks'->'googleMail',p_input->'scan'->'watermarks'->'googleCalendar',
    p_input->'scan'->'watermarks'->'atumChats',p_input->'scan'->'watermarks'->'conversation',
    p_input->'scan'->'watermarks'->'memory'] loop
    if item<>'null'::jsonb and (jsonb_typeof(item)<>'string' or length(item#>>'{}') not between 1 and 512
      or item#>>'{}' !~ '^[!-~]+$') then return false; end if;
  end loop;
  for item in select * from jsonb_array_elements(p_input->'scan'->'sources') loop
    if not atum_private.json_keys_exact(item,array['source','status'])
      or item->>'source' not in ('google_mail','google_calendar','atum_chats','conversation','memory')
      or item->>'status' not in ('ok','not_configured','not_authorized','unavailable','failed') then return false; end if;
  end loop;
  if (select count(*) from jsonb_array_elements(p_input->'scan'->'sources'))<>
    (select count(distinct x->>'source') from jsonb_array_elements(p_input->'scan'->'sources') x) then return false; end if;
  for item in select * from jsonb_array_elements(p_input->'findingHashes') loop
    if jsonb_typeof(item)<>'string' or item#>>'{}' !~ '^[a-f0-9]{64}$' then return false; end if;
  end loop;
  if (select count(*) from jsonb_array_elements(p_input->'findingHashes'))<>
    (select count(distinct x#>>'{}') from jsonb_array_elements(p_input->'findingHashes') x) then return false; end if;
  if p_input->'ownerEventWatermark'<>'null'::jsonb and (
      not atum_private.json_keys_exact(p_input->'ownerEventWatermark',array['eventId','at'])
      or coalesce(p_input->'ownerEventWatermark'->>'eventId','') !~ '^\$[!-~]+$'
      or length(p_input->'ownerEventWatermark'->>'eventId')>1024
      or atum_private.json_int(p_input->'ownerEventWatermark'->'at',0,9007199254740991) is null)
    then return false; end if;
  if jsonb_typeof(p_input->'commit')<>'object' or p_input->'commit'->>'kind' not in ('cloud','native') then return false; end if;
  if p_input->'commit'->>'kind'='cloud' and (
      not atum_private.json_keys_exact(p_input->'commit',array['kind','queueSeq','expectedHomeGeneration'])
      or atum_private.json_int(p_input->'commit'->'queueSeq',1,9007199254740991) is null
      or atum_private.json_int(p_input->'commit'->'expectedHomeGeneration',0,9007199254740991) is null)
    then return false; end if;
  if p_input->'commit'->>'kind'='native' and (
      not atum_private.json_keys_exact(p_input->'commit',array['kind','homeId','homeEpoch','executorTerm','leaseId'])
      or not atum_private.json_uuid(p_input->'commit'->'homeId') or not atum_private.json_uuid(p_input->'commit'->'leaseId')
      or atum_private.json_int(p_input->'commit'->'homeEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'commit'->'executorTerm',1,9007199254740991) is null)
    then return false; end if;
  v_disposition:=p_input->>'disposition'; v_outcome:=p_input->>'outcome';
  if v_disposition='silent' then
    return not p_input ? 'urgency' and v_outcome='answered'
      and jsonb_array_length(p_input->'findingHashes')=0 and p_input->'outbox'='null'::jsonb;
  elsif v_disposition='offer' then
    return p_input->>'urgency' in ('normal','harm_before_morning') and v_outcome='answered'
      and jsonb_array_length(p_input->'findingHashes') between 1 and 3
      and atum_private.json_keys_exact(p_input->'outbox',array['outboxId','bodySha256'])
      and atum_private.json_uuid(p_input->'outbox'->'outboxId')
      and coalesce(p_input->'outbox'->>'bodySha256','') ~ '^[a-f0-9]{64}$';
  elsif v_disposition='none' then
    return not p_input ? 'urgency' and v_outcome in ('failed','stopped','uncertain')
      and jsonb_array_length(p_input->'findingHashes')=0
      and p_input->'outbox'='null'::jsonb;
  end if;
  return false;
end $$;

create function atum_private.agent_sweep_settle(
  p_owner uuid,p_agent uuid,p_execution_home text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy;
  q atum_private.cloud_agent_queue; h atum_private.cloud_agent_home; native_out atum_private.agent_home_publication_outbox;
  cloud_out atum_private.cloud_agent_outbox; v_now timestamptz:=clock_timestamp(); v_hash text;
  v_requested text; v_actual text; v_suppress text; v_receipt uuid:=gen_random_uuid(); v_tx uuid:=gen_random_uuid();
  v_find text; v_inserted integer:=0; v_expected integer; v_usage jsonb; v_scan jsonb;
  v_owner_event text; v_owner_event_at bigint; v_watermarks jsonb; source_row jsonb;
  receipts jsonb:='[]'::jsonb; v_next timestamptz; v_result jsonb; v_new_streak integer;
  v_zone text; v_local timestamp; v_model_charge bigint; v_model_attempts_charge integer;
begin
  if not atum_private.agent_sweep_settle_valid(p_input) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if p_execution_home not in ('cloud','mac') or p_input->'commit'->>'kind' is distinct from
      (case p_execution_home when 'cloud' then 'cloud' else 'native' end) then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_hash:=encode(extensions.digest(convert_to((p_input-'resultFingerprint')::text,'utf8'),'sha256'),'hex');
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid
    and owner=p_owner and agent=p_agent and kind='followup_sweep' and execution_home=p_execution_home for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if o.state='completed' then
    if o.sweep_settlement_request_hash<>v_hash
      or o.sweep_result_fingerprint is distinct from p_input->>'resultFingerprint' then
      raise exception 'matrix_conflict' using errcode='PT409',detail='settlement_conflict'; end if;
    return o.sweep_settlement_result;
  end if;
  if o.state<>'dispatched' or o.lease_token::text is distinct from p_input->>'leaseToken' then
    raise exception 'matrix_denied' using detail='stale_authority'; end if;
  if s.active_occurrence is distinct from o.id then raise exception 'matrix_denied' using detail='stale_authority'; end if;
  v_requested:=p_input->>'disposition'; v_actual:=v_requested; v_usage:=p_input->'usage'; v_scan:=p_input->'scan';
  if (v_usage->>'modelMicroProtons')::bigint>coalesce(o.sweep_model_hold_micro_protons,0) then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  -- A Mac cannot self-report its way around the managed spend envelope. Until the managed gateway
  -- consumes the authorization ledger directly, settlement conservatively charges the complete
  -- server-minted hold and one attempt. Connected-provider runs remain outside Proton accounting.
  v_model_charge:=case when p_execution_home='mac' and o.sweep_funding_lane='native_atum'
      then coalesce(o.sweep_model_hold_micro_protons,0)
    else (v_usage->>'modelMicroProtons')::bigint end;
  v_model_attempts_charge:=case when p_execution_home='mac' and o.sweep_funding_lane='native_atum'
      then 1 else (v_usage->>'modelAttempts')::integer end;
  if p_execution_home='cloud' then
    select * into q from atum_private.cloud_agent_queue where agent_principal=p_agent
      and seq=(p_input->'commit'->>'queueSeq')::bigint and occurrence_id=o.id for update;
    select * into h from atum_private.cloud_agent_home where agent_principal=p_agent for share;
    if q.seq is null or q.state<>'taken' or not q.dispatched
      or coalesce(h.generation,0)<>(p_input->'commit'->>'expectedHomeGeneration')::bigint then
      raise exception 'matrix_conflict' using errcode='PT409',detail='stale_authority'; end if;
  else
    if (p_input->'commit'->>'homeId')::uuid<>(o.sweep_authority->>'homeId')::uuid
      or (p_input->'commit'->>'homeEpoch')::bigint<>(o.sweep_authority->>'homeEpoch')::bigint
      or (p_input->'commit'->>'executorTerm')::bigint<>(o.sweep_authority->>'executorTerm')::bigint
      or (p_input->'commit'->>'leaseId')::uuid<>(o.sweep_authority->>'leaseId')::uuid then
      raise exception 'matrix_denied' using detail='stale_authority'; end if;
  end if;
  if p_input->'ownerEventWatermark'<>'null'::jsonb then
    v_owner_event:=p_input->'ownerEventWatermark'->>'eventId';
    v_owner_event_at:=(p_input->'ownerEventWatermark'->>'at')::bigint;
  end if;
  select * into p from atum_private.agent_sweep_policy where singleton for share;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision
    or p.mode='off' or p.mode='owner_canary' and (p.canary_owner<>p_owner or p.canary_expires_at<=v_now)
  then v_suppress:='disabled';
  elsif v_owner_event is distinct from o.sweep_claim_owner_event
    or v_owner_event_at is distinct from o.sweep_claim_owner_event_at_ms then v_suppress:='owner_active';
  end if;
  if v_requested='offer' then
    select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
    if v_zone is null then v_suppress:=coalesce(v_suppress,'stale_authority');
    else
      v_local:=v_now at time zone v_zone;
      if (extract(hour from v_local)::integer<8 or extract(hour from v_local)::integer>=21)
        and p_input->>'urgency'<>'harm_before_morning' then v_suppress:=coalesce(v_suppress,'duplicate'); end if;
    end if;
    if p_execution_home='cloud' then
      select * into cloud_out from atum_private.cloud_agent_outbox
        where outbox_id=(p_input->'outbox'->>'outboxId')::uuid and owner_principal=p_owner
          and agent_principal=p_agent and occurrence_id=o.id and queue_seq=q.seq and kind='answer'
          and body_sha256=p_input->'outbox'->>'bodySha256' and state='committed' for update;
      if not found then raise exception 'matrix_invalid' using detail='invalid'; end if;
    else
      select * into native_out from atum_private.agent_home_publication_outbox
        where outbox_id=(p_input->'outbox'->>'outboxId')::uuid and owner_principal=p_owner
          and agent_principal=p_agent and operation_kind='job' and operation_id=o.id
          and payload_sha256=p_input->'outbox'->>'bodySha256'
          and state='queued' and next_attempt_at='infinity'::timestamptz for update;
      if not found then raise exception 'matrix_invalid' using detail='invalid'; end if;
    end if;
    if v_suppress is null and p_input->>'urgency'='normal'
      and s.offers_held+s.offers_used>=2 then v_suppress:='duplicate'; end if;
    if v_suppress is null then
      perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-findings:'||p_owner::text,316));
      delete from atum_private.agent_sweep_findings
        where owner=p_owner and state in ('sent','uncertain') and expires_at<=v_now;
      for v_find in select value#>>'{}' from jsonb_array_elements(p_input->'findingHashes') loop
        insert into atum_private.agent_sweep_findings(owner,finding_hash,agent,occurrence,state,expires_at)
          values(p_owner,v_find,p_agent,o.id,'pending',v_now+interval '6 hours')
          on conflict(owner,finding_hash) do nothing;
        get diagnostics v_expected=row_count; v_inserted:=v_inserted+v_expected;
      end loop;
      if v_inserted<>jsonb_array_length(p_input->'findingHashes') then
        delete from atum_private.agent_sweep_findings where occurrence=o.id and state='pending';
        v_suppress:='duplicate';
      end if;
    end if;
    if v_suppress is not null then
      v_actual:='silent';
      if p_execution_home='cloud' then
        delete from atum_private.cloud_agent_outbox where outbox_id=cloud_out.outbox_id and state='committed';
      else
        update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
          lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=v_now
          where outbox_id=native_out.outbox_id and state in ('queued','admitted');
        delete from atum_private.agent_home_publication_payloads where outbox_id=native_out.outbox_id;
      end if;
      delete from atum_private.agent_sweep_findings where occurrence=o.id and state='pending';
    end if;
  end if;
  if v_actual<>'offer' then
    delete from atum_private.cloud_agent_outbox where occurrence_id=o.id and state='committed';
    update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
        lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=v_now
      where operation_kind='job' and operation_id=o.id and state in ('queued','admitted');
    delete from atum_private.agent_home_publication_payloads payload
      where exists(select 1 from atum_private.agent_home_publication_outbox publication
        where publication.outbox_id=payload.outbox_id and publication.operation_kind='job'
          and publication.operation_id=o.id and publication.state='refused');
    delete from atum_private.agent_sweep_findings where occurrence=o.id and state='pending';
  elsif p_execution_home='mac' then
    update atum_private.agent_home_publication_outbox set next_attempt_at=v_now,updated_at=v_now
      where outbox_id=native_out.outbox_id and state='queued' and next_attempt_at='infinity'::timestamptz;
    if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_authority'; end if;
  end if;
  if p_execution_home='cloud' then
    select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,
      'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
      into receipts from atum.cloud_admission_model_calls where reservation=o.reservation;
    perform atum.cloud_admission_settle(o.reservation,'sweep-settle:'||o.id::text,receipts,
      (v_usage->>'computeSeconds')::integer);
    insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
      values(o.id,p_input->>'outcome',(v_usage->>'computeSeconds')::integer) on conflict(invocation) do nothing;
    update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,v_tx),
      expires_at=case when v_actual='silent' then least(expires_at,v_now) else expires_at end
      where fence=o.id returning transaction_id into v_tx;
    update atum_private.cloud_agent_queue set state='done',terminal_reason=p_input->>'outcome'
      where agent_principal=p_agent and seq=q.seq;
  end if;
  v_watermarks:=s.source_watermarks;
  for source_row in select * from jsonb_array_elements(v_scan->'sources') loop
    if source_row->>'status'='ok' then
      v_watermarks:=case source_row->>'source'
        when 'google_mail' then jsonb_set(v_watermarks,'{googleMail}',v_scan->'watermarks'->'googleMail',false)
        when 'google_calendar' then jsonb_set(v_watermarks,'{googleCalendar}',v_scan->'watermarks'->'googleCalendar',false)
        when 'atum_chats' then jsonb_set(v_watermarks,'{atumChats}',v_scan->'watermarks'->'atumChats',false)
        when 'conversation' then jsonb_set(v_watermarks,'{conversation}',v_scan->'watermarks'->'conversation',false)
        when 'memory' then jsonb_set(v_watermarks,'{memory}',v_scan->'watermarks'->'memory',false)
        else v_watermarks end;
    end if;
  end loop;
  v_next:=atum_private.agent_sweep_next_boundary(p_agent,v_now);
  v_new_streak:=case when p_input->>'outcome'='answered' and v_actual='silent'
      and (v_usage->>'modelAttempts')::integer=1 then s.silent_streak+1
    when v_actual='offer' then 0 else s.silent_streak end;
  update atum_private.agent_sweep_state set active_occurrence=null,
    checks_held=greatest(0,checks_held-1),checks_used=least(12,checks_used+1),
    models_held=greatest(0,models_held-1),models_used=least(8,models_used+v_model_attempts_charge),
    offers_used=least(2,offers_used+case when v_actual='offer' and p_input->>'urgency'='normal' then 1 else 0 end),
    model_micro_protons_held=greatest(0,model_micro_protons_held-coalesce(o.sweep_model_hold_micro_protons,0)),
    model_micro_protons_used=least(9007199254740991,
      model_micro_protons_used+v_model_charge),
    silent_streak=v_new_streak,next_judgment_at=case when v_new_streak>=6 then v_now+interval '6 hours'
      when v_new_streak>=3 then v_now+interval '4 hours' else null end,
    source_watermarks=v_watermarks,source_digest=v_scan->>'digest',next_due_at=v_next,updated_at=v_now
    where agent=p_agent returning * into s;
  v_result:=jsonb_build_object('profile','atum.agent-sweep/1','state','settled','occurrenceId',o.id,
    'outcome',p_input->>'outcome','disposition',v_actual,'receiptId',v_receipt,
    'settingsRevision',s.settings_revision,'nextDueAt',floor(extract(epoch from v_next)*1000)::bigint,
    'publication',case when v_actual='offer' then jsonb_build_object('state','admitted','outboxId',p_input->'outbox'->>'outboxId')
      else jsonb_build_object('state','none') end);
  update atum_private.cloud_occurrences set state='completed',outcome=p_input->>'outcome',
    transaction_id=coalesce(transaction_id,v_tx),sweep_result_fingerprint=p_input->>'resultFingerprint',
    sweep_settlement_request_hash=v_hash,sweep_requested_disposition=v_requested,sweep_terminal_disposition=v_actual,
    sweep_source_digest=v_scan->>'digest',sweep_source_status=v_scan->'sources',
    sweep_finding_hashes=case when v_actual='offer' then p_input->'findingHashes' else '[]'::jsonb end,
    sweep_outbox_id=case when v_actual='offer' then (p_input->'outbox'->>'outboxId')::uuid end,
    sweep_body_sha256=case when v_actual='offer' then p_input->'outbox'->>'bodySha256' end,
    sweep_receipt_id=v_receipt,sweep_settlement_result=v_result,
    delivery_disposition=case when p_execution_home='cloud' and v_actual='offer' then 'delivered'
      when v_actual='silent' then 'silent' else null end,
    delivery_queue_seq=case when p_execution_home='cloud' and v_actual in ('offer','silent') then q.seq end,
    delivery_home_generation=case when p_execution_home='cloud' and v_actual in ('offer','silent')
      then (p_input->'commit'->>'expectedHomeGeneration')::bigint end,
    updated_at=v_now where id=o.id;
  return v_result;
end $$;

-- A sweep offer may stage one sealed cloud outbox through the unchanged agent-home 1.8 commit
-- envelope. This stages bytes/receipt only; sweep settlement remains the one funding/queue terminal
-- transaction and therefore cannot strand a queue item by calling legacy completion alone.
create function atum_private.agent_sweep_cloud_outbox_stage(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; l atum_private.matrix_executor_leases;
  q atum_private.cloud_agent_queue; o atum_private.cloud_occurrences; h atum_private.cloud_agent_home;
  ob atum_private.cloud_agent_outbox; v_gen bigint; v_hash text; v_tx uuid:=gen_random_uuid();
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array[
      'executorId','operation','seq','leaseToken','leaseGeneration','occurrenceId','outcome','usage',
      'expectedGeneration','outbox'])
    or p_input->>'operation'<>'commit' or p_input->>'executorId' is distinct from p_executor::text
    or not atum_private.json_uuid(p_input->'leaseToken') or not atum_private.json_uuid(p_input->'occurrenceId')
    or p_input->>'outcome'<>'answered'
    or atum_private.json_int(p_input->'seq',1,9007199254740991) is null
    or atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is null
    or atum_private.json_int(p_input->'expectedGeneration',0,9007199254740991) is null
    or not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',
      (select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller),
      (select agent from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
    or p_input->'outbox'->>'kind'<>'answer' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller
    and kind='cloud' and state='active' and trust='trusted' for share;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  v_hash:=atum_private.lease_token_hash(p_input->>'leaseToken');
  select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid
    and owner=e.owner and agent=e.agent and executor=e.executor and kind='followup_sweep' for update;
  if not found or o.state not in ('dispatched','completed') then
    raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
  select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent
    and seq=(p_input->>'seq')::bigint and occurrence_id=o.id for update;
  if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
  select * into ob from atum_private.cloud_agent_outbox
    where outbox_id=(p_input->'outbox'->>'outboxId')::uuid for update;
  if found then
    -- Exactly replaying the staged envelope is the recovery path after a lost settlement response.
    -- The durable queue/outbox identity, not a live executor lease, proves the replay.
    if ob.agent_principal<>e.agent or ob.queue_seq<>q.seq or ob.occurrence_id<>o.id
      or ob.body_sha256<>p_input->'outbox'->>'bodySha256' or ob.body_key<>p_input->'outbox'->>'bodyKey'
      or ob.lease_generation<>q.taken_lease_generation
      or ob.home_generation<>coalesce((p_input->'expectedGeneration')::bigint,-1)
      or q.dispatched is not true
      or q.taken_lease_generation is distinct from (p_input->>'leaseGeneration')::bigint
      or q.taken_lease_token_hash is distinct from v_hash
    then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    return jsonb_build_object('transactionId',ob.transaction_id,'homeGeneration',ob.home_generation);
  end if;
  if o.state<>'dispatched' then
    raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent and executor=e.executor for share;
  select generation into v_gen from atum_private.cloud_lease_generations where agent=e.agent;
  if l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=clock_timestamp()
    or v_gen is distinct from (p_input->>'leaseGeneration')::bigint then
    raise exception 'matrix_denied' using detail='stale_term'; end if;
  select * into h from atum_private.cloud_agent_home where agent_principal=e.agent for share;
  if q.state<>'taken' or not q.dispatched
    or q.taken_lease_generation<>v_gen or q.taken_lease_token_hash<>v_hash
    or coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then
    raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation'; end if;
  insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,
      occurrence_id,kind,status_code,body_sha256,body_key,transaction_id,home_generation,
      lease_generation,room_id,event_id,state,created_at)
    values((p_input->'outbox'->>'outboxId')::uuid,e.owner,e.agent,q.seq,o.id,'answer',null,
      p_input->'outbox'->>'bodySha256',p_input->'outbox'->>'bodyKey',v_tx,coalesce(h.generation,0),
      v_gen,o.room,null,'committed',clock_timestamp());
  return jsonb_build_object('transactionId',v_tx,'homeGeneration',coalesce(h.generation,0));
end $$;

-- Publisher recovery first expires stale finding leases, then runs the unchanged worker. The
-- settlement timestamp gate above keeps a newly staged sweep out of both generic and targeted
-- claims without adding another public outbox state.
alter function atum.agent_home_publication_claim(text,integer,integer) set schema atum_private;
alter function atum_private.agent_home_publication_claim(text,integer,integer)
  rename to agent_home_publication_claim_pre_0316;
create function atum.agent_home_publication_claim(
  p_worker text,p_limit integer default 8,p_lease_seconds integer default 45)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.agent_sweep_expire_pending();
  return atum_private.agent_home_publication_claim_pre_0316(p_worker,p_limit,p_lease_seconds);
end $$;

alter function atum.agent_home_publication_claim_one(uuid,text,integer) set schema atum_private;
alter function atum_private.agent_home_publication_claim_one(uuid,text,integer)
  rename to agent_home_publication_claim_one_pre_0316;
create function atum.agent_home_publication_claim_one(
  p_outbox uuid,p_worker text,p_lease_seconds integer default 45)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.agent_sweep_expire_pending();
  return atum_private.agent_home_publication_claim_one_pre_0316(p_outbox,p_worker,p_lease_seconds);
end $$;

-- Extend predecessor seams narrowly. Ordinary routines, occurrences, grants and home commits
-- still call their exact predecessor bodies.
alter function atum.cloud_controller_agent(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_agent(uuid,text,uuid,jsonb)
  rename to cloud_controller_agent_pre_0316;
create function atum.cloud_controller_agent(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_input->>'operation'='commit' and coalesce(p_input->>'occurrenceId','') ~
      '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    and exists(select 1 from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid
      and kind='followup_sweep') then
    return atum_private.agent_sweep_cloud_outbox_stage(
      p_controller,p_credential_digest,p_executor,p_input);
  end if;
  if p_input->>'operation'='outbox' then
    perform atum_private.agent_sweep_expire_pending();
    result:=atum_private.cloud_controller_agent_pre_0316(
      p_controller,p_credential_digest,p_executor,p_input);
    return jsonb_set(result,'{rows}',coalesce((select jsonb_agg(row_value order by ordinal)
      from jsonb_array_elements(result->'rows') with ordinality rows(row_value,ordinal)
      where not exists(select 1 from atum_private.cloud_agent_outbox outbox
        join atum_private.cloud_occurrences occurrence on occurrence.id=outbox.occurrence_id
        where outbox.outbox_id=(row_value->>'outboxId')::uuid
          and occurrence.kind='followup_sweep' and (
            occurrence.state<>'completed' or occurrence.sweep_terminal_disposition<>'offer'
            or not exists(select 1 from atum_private.agent_sweep_findings finding
              where finding.occurrence=occurrence.id and finding.state='pending'
                and finding.expires_at>clock_timestamp())))),'[]'::jsonb),false);
  end if;
  if p_input->>'operation'='published' and exists(select 1
      from atum_private.cloud_agent_outbox outbox
      join atum_private.cloud_occurrences occurrence on occurrence.id=outbox.occurrence_id
      where outbox.outbox_id=(p_input->>'outboxId')::uuid and occurrence.kind='followup_sweep'
        and (occurrence.state<>'completed' or occurrence.sweep_terminal_disposition<>'offer'
          or not exists(select 1 from atum_private.agent_sweep_findings finding
            where finding.occurrence=occurrence.id and finding.state='pending'
              and finding.expires_at>clock_timestamp()))) then
    raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
  end if;
  return atum_private.cloud_controller_agent_pre_0316(
    p_controller,p_credential_digest,p_executor,p_input);
end $$;

alter function atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean) set schema atum_private;
alter function atum_private.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)
  rename to agent_home_authority_admit_pre_0316;
create function atum.agent_home_authority_admit(p_owner uuid,p_agent uuid,p_kind text,p_fence jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; v_operation uuid;
begin
  result:=atum_private.agent_home_authority_admit_pre_0316(
    p_owner,p_agent,p_kind,p_fence,p_signer_key_id,p_signature_valid);
  if result->>'outcome'='accepted' or p_kind not in ('work_admission','matrix_publication')
    or result->>'reason'<>'wrong_operation' or p_fence->'operation'->>'kind'<>'job'
    or not atum_private.json_uuid(p_fence->'operation'->'id') then return result; end if;
  v_operation:=(p_fence->'operation'->>'id')::uuid;
  if not exists(select 1 from atum_private.cloud_occurrences where id=v_operation
      and owner=p_owner and agent=p_agent and kind='followup_sweep' and state='dispatched') then return result; end if;
  -- `checkpoint` runs the same complete home/term/lease/signer/move checks and omits only the
  -- predecessor's claimed/completed occurrence-state restriction. The existence check above is the
  -- narrow dispatched-sweep exception.
  return atum_private.agent_home_authority_admit_pre_0316(
    p_owner,p_agent,'checkpoint',p_fence,p_signer_key_id,p_signature_valid);
end $$;

alter function atum.cloud_model_grant_check(text,uuid,text) set schema atum_private;
alter function atum_private.cloud_model_grant_check(text,uuid,text)
  rename to cloud_model_grant_check_pre_0316;
create function atum.cloud_model_grant_check(
  p_token_digest text,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; g atum_private.cloud_model_grants;
begin
  result:=atum_private.cloud_model_grant_check_pre_0316(p_token_digest,p_controller,p_credential_digest);
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest and controller=p_controller;
  if result->>'state'<>'active' or g.task_kind<>'followup_sweep' then return result; end if;
  return result || jsonb_build_object('kind',case when g.model_alias='google-protected'
      then 'google_protected' else 'managed' end,
    'contextBudget',8000,'outputBudget',1000,'maxTurnMicroProtons',g.ceiling_micro_protons);
end $$;

alter function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_occurrence(uuid,text,uuid,jsonb)
  rename to cloud_controller_occurrence_pre_0316;
create function atum.cloud_controller_occurrence(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_input->>'operation'='claim' and coalesce(p_input->>'scheduleId','') like 'sys\_%' escape '\'
    or p_input->>'operation' in ('dispatch','complete','published')
      and coalesce(p_input->>'occurrenceId','') ~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
      and exists(select 1 from atum_private.cloud_occurrences
        where id=(p_input->>'occurrenceId')::uuid and kind='followup_sweep')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  return atum_private.cloud_controller_occurrence_pre_0316(
    p_controller,p_credential_digest,p_executor,p_input);
end $$;

alter function atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb)
  rename to cloud_controller_agent_routine_inventory_pre_0316;
create function atum.cloud_controller_agent_routine_inventory(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if jsonb_typeof(p_input->'schedules')='array' and exists(
    select 1 from jsonb_array_elements(p_input->'schedules') item
    where coalesce(item->>'scheduleId','') like 'sys\_%' escape '\')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  return atum_private.cloud_controller_agent_routine_inventory_pre_0316(
    p_controller,p_executor,p_credential_digest,p_input);
end $$;

create function atum.cloud_controller_agent_sweep(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; l atum_private.matrix_executor_leases;
  a atum.assistants; placement atum_private.agent_home_placements; generation bigint; op text:=p_input->>'operation';
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op not in ('claim','dispatch','settle') then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='dispatch' then return atum_private.agent_sweep_cloud_dispatch(
    p_controller,p_credential_digest,p_executor,p_input); end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller
    and kind='cloud' and state='active' and trust='trusted';
  if not found or not atum_private.cloud_owner_serial(e.owner) then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and state='active' for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent and executor=e.executor for share;
  if x.id is null or x.expires_at<=clock_timestamp() or l.expires_at<=clock_timestamp()
    or l.token::text is distinct from p_input->>'leaseToken' then
    raise exception 'matrix_denied' using detail='stale_lease'; end if;
  select * into placement from atum_private.agent_home_placements where owner_principal=e.owner and agent_principal=e.agent;
  if placement.home_id is not null and (placement.state<>'active' or placement.location_kind<>'cloud'
      or placement.active_move_id is not null) then
    return atum_private.agent_sweep_defer('home_unavailable',clock_timestamp()+interval '30 seconds'); end if;
  select * into a from atum.assistants where owner_principal=e.owner and principal=e.agent and status='active';
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if op='claim' then
    -- Creation order can briefly miss the assistant lifecycle trigger (assistant before matrix row).
    -- A runtime claim is an authoritative second chance and never overwrites an existing false.
    perform atum_private.agent_sweep_ensure(e.owner,a.id);
    select g.generation into generation from atum_private.cloud_lease_generations g where g.agent=e.agent;
    return atum_private.agent_sweep_claim(e.owner,e.agent,a.id,e.executor,'cloud',l.token,
      least(l.expires_at,x.expires_at),jsonb_build_object('kind','cloud','executorId',e.executor,
        'leaseGeneration',generation),p_input,true);
  end if;
  return atum_private.agent_sweep_settle(e.owner,e.agent,'cloud',p_input);
end $$;

create function atum.matrix_agent_sweep_executor(
  p_owner uuid,p_assistant uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; meta jsonb:=p_input->'meta'; req jsonb:=p_input->'request';
  admitted jsonb; replay text; v_replay jsonb; v_hash text; prior atum_private.agent_sweep_native_requests;
  v_device uuid; v_command uuid; result jsonb; op text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      case when req->>'operation'='claim' then array['meta','home','request'] else array['meta','fence','request'] end)
    or not atum_private.json_keys_exact(meta,array[
      'requestId','commandId','signer','signerKeyId','deviceServiceId','sequence','issuedAt','expiresAt','nonce','signature'])
    or meta->>'signer'<>'mac_executor' or meta->>'signerKeyId' is distinct from p_signer_key_id
    or not atum_private.json_uuid(meta->'deviceServiceId') or not atum_private.json_uuid(meta->'commandId')
    or not coalesce(p_signature_valid,false) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  s:=atum_private.agent_sweep_ensure(p_owner,p_assistant); op:=req->>'operation';
  if op not in ('claim','dispatch','settle') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_device:=(meta->>'deviceServiceId')::uuid; v_command:=(meta->>'commandId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into prior from atum_private.agent_sweep_native_requests
    where device_service_id=v_device and command_id=v_command;
  if found then
    if prior.request_hash<>v_hash then raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    return prior.result;
  end if;
  v_replay:=jsonb_build_object('commandId',meta->>'commandId','sequence',(meta->>'sequence')::bigint,
    'issuedAt',(meta->>'issuedAt')::bigint,'expiresAt',(meta->>'expiresAt')::bigint,'nonce',meta->>'nonce');
  replay:=atum_private.agent_home_replay_admit(v_device,p_signer_key_id,v_replay);
  if replay<>'accepted' then raise exception 'matrix_denied' using detail='stale_authority'; end if;
  if op='claim' then
    admitted:=atum_private.agent_sweep_native_home_admit(
      p_owner,s.agent,meta,p_input->'home',p_signer_key_id,p_signature_valid);
    if admitted->>'outcome'<>'accepted' then
      result:=atum_private.agent_sweep_defer('stale_lease',clock_timestamp()+interval '30 seconds');
    else
      result:=atum_private.agent_sweep_claim(p_owner,s.agent,p_assistant,(admitted->>'executor')::uuid,'mac',
        (admitted->>'leaseId')::uuid,to_timestamp((admitted->>'leaseExpiresAt')::bigint/1000.0),
        p_input->'home',req,false);
    end if;
  elsif op='dispatch' then
    result:=atum_private.agent_sweep_native_dispatch(
      p_owner,s.agent,p_input,p_signer_key_id,p_signature_valid);
  else
    admitted:=atum.agent_home_authority_admit(p_owner,s.agent,'work_admission',p_input->'fence',
      p_signer_key_id,p_signature_valid);
    if admitted->>'outcome'<>'accepted' then raise exception 'matrix_denied' using detail='stale_authority'; end if;
    result:=atum_private.agent_sweep_settle(p_owner,s.agent,'mac',req);
  end if;
  insert into atum_private.agent_sweep_native_requests(device_service_id,command_id,request_hash,result)
    values(v_device,v_command,v_hash,result);
  return result;
end $$;

create function atum_private.agent_sweep_publication_receipt() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_occurrence uuid; v_event text;
begin
  if tg_table_name='cloud_agent_outbox' then
    if new.state<>'published' or old.state='published' then return new; end if;
    v_occurrence:=new.occurrence_id; v_event:=new.published_event;
  else
    if new.operation_kind<>'job' then return new; end if;
    v_occurrence:=new.operation_id; v_event:=new.event_id;
    if new.state='refused' and old.state is distinct from new.state then
      -- A refusal is proof the effect did not happen; it releases both live leases and held
      -- unknown-delivery protection.
      delete from atum_private.agent_sweep_findings
        where occurrence=v_occurrence and state in ('pending','uncertain');
      return new;
    end if;
    if new.state in ('uncertain','partial') and old.state is distinct from new.state then
      -- The send may have been accepted; the receipt is simply unprovable. Keep bounded dedupe
      -- protection instead of releasing the finding for another agent/home to admit again.
      update atum_private.agent_sweep_findings set state='uncertain',
        expires_at=greatest(expires_at,clock_timestamp()+interval '30 days'),updated_at=clock_timestamp()
        where occurrence=v_occurrence and state='pending';
      return new;
    end if;
    if new.state<>'published' or old.state='published' then return new; end if;
  end if;
  update atum_private.cloud_occurrences set published_event=v_event,updated_at=clock_timestamp()
    where id=v_occurrence and kind='followup_sweep' and state='completed'
      and sweep_terminal_disposition='offer' and published_event is null;
  if found then
    update atum_private.agent_sweep_findings set state='sent',published_event=v_event,
      expires_at=clock_timestamp()+interval '30 days',updated_at=clock_timestamp()
      where occurrence=v_occurrence and state in ('pending','uncertain');
  end if;
  return new;
end $$;
create trigger cloud_sweep_publication_receipt after update of state on atum_private.cloud_agent_outbox
  for each row execute function atum_private.agent_sweep_publication_receipt();
create trigger native_sweep_publication_receipt after update of state on atum_private.agent_home_publication_outbox
  for each row execute function atum_private.agent_sweep_publication_receipt();

create function atum.agent_sweep_erase(p_owner uuid,p_agent uuid)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o record;
begin
  if p_owner is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  for o in select id,state from atum_private.cloud_occurrences
    where owner=p_owner and agent=p_agent and kind='followup_sweep' and state in ('claimed','dispatched') for update
  loop
    if o.state='claimed' then perform atum_private.agent_sweep_cancel_claim(o.id,'erased',clock_timestamp()+interval '100 years');
    else
      update atum_private.cloud_occurrences set expires_at=least(expires_at,clock_timestamp()) where id=o.id;
      perform atum_private.agent_sweep_recover_expired(p_agent);
    end if;
  end loop;
  delete from atum_private.agent_sweep_findings where owner=p_owner and agent=p_agent;
  delete from atum_private.agent_sweep_native_authorizations where owner=p_owner and agent=p_agent;
  delete from atum_private.agent_sweep_setting_requests r using atum.assistants a
    where r.assistant=a.id and a.owner_principal=p_owner and a.principal=p_agent;
  delete from atum_private.agent_sweep_state where owner=p_owner and agent=p_agent;
  return true;
end $$;

revoke all on function atum_private.agent_sweep_next_boundary(uuid,timestamptz),
  atum_private.agent_sweep_setting_json(atum_private.agent_sweep_state),
  atum_private.agent_sweep_policy_json(atum_private.agent_sweep_policy),
  atum_private.agent_sweep_ensure(uuid,uuid),atum_private.agent_sweep_suppress_offer(uuid,text),
  atum_private.agent_sweep_expire_pending(),atum_private.agent_sweep_hold_native_publication(),
  atum_private.agent_sweep_activity_valid(jsonb),atum_private.agent_sweep_defer(text,timestamptz),
  atum_private.agent_sweep_roll_budget_day(atum_private.agent_sweep_state,text,timestamptz),
  atum_private.agent_sweep_recover_expired(uuid),atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean),
  atum_private.agent_sweep_cancel_claim(uuid,text,timestamptz),
  atum_private.agent_sweep_cloud_dispatch(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_native_home_admit(uuid,uuid,jsonb,jsonb,text,boolean),
  atum_private.agent_sweep_native_dispatch(uuid,uuid,jsonb,text,boolean),
  atum_private.agent_sweep_settle_valid(jsonb),atum_private.agent_sweep_settle(uuid,uuid,text,jsonb),
  atum_private.agent_sweep_cloud_outbox_stage(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_assistant_lifecycle(),atum_private.agent_sweep_zone_changed(),
  atum_private.agent_sweep_publication_receipt(),
  atum_private.cloud_controller_agent_pre_0316(uuid,text,uuid,jsonb),
  atum_private.agent_home_publication_claim_pre_0316(text,integer,integer),
  atum_private.agent_home_publication_claim_one_pre_0316(uuid,text,integer),
  atum_private.agent_home_authority_admit_pre_0316(uuid,uuid,text,jsonb,text,boolean),
  atum_private.cloud_model_grant_check_pre_0316(text,uuid,text),
  atum_private.cloud_controller_occurrence_pre_0316(uuid,text,uuid,jsonb),
  atum_private.cloud_controller_agent_routine_inventory_pre_0316(uuid,uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

revoke all on function atum.matrix_agent_sweep_setting_read(uuid,uuid),
  atum.matrix_agent_sweep_setting_mutate(uuid,uuid,jsonb),
  atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid),
  atum.agent_sweep_policy_set(text,uuid,timestamptz),
  atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb),
  atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean),
  atum.agent_sweep_erase(uuid,uuid),
  atum.agent_sweep_pending_publications(integer),
  atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_claim_one(uuid,text,integer),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.cloud_model_grant_check(text,uuid,text),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_sweep_setting_read(uuid,uuid),
  atum.matrix_agent_sweep_setting_mutate(uuid,uuid,jsonb),
  atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid),
  atum.agent_sweep_policy_set(text,uuid,timestamptz),
  atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb),
  atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean),
  atum.agent_sweep_erase(uuid,uuid),
  atum.agent_sweep_pending_publications(integer),
  atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_claim_one(uuid,text,integer),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb)
  to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

commit;
