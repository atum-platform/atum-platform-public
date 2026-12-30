-- REQ-WORK-CONSENT-UX-01 Slice 1: Account-level Work subscription consent with
-- backward-compatible projection, safe backfill preserving explicit per-provider
-- pause overrides, and fail-closed default coverage.
-- Rollback: supabase/rollbacks/0605_work_account_consent.down.sql
begin;
set local lock_timeout = '5s';

create table atum_private.work_account_consents (
  owner uuid primary key references atum.principals(id) on delete cascade,
  state text not null check (state in ('on', 'off')),
  also_when_scheduled boolean not null default false,
  revision bigint not null check (revision between 1 and 9007199254740991),
  granted_at timestamptz,
  revoked_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  check (state <> 'on' or (granted_at is not null and revoked_at is null)),
  check (state <> 'off' or (revoked_at is not null and not also_when_scheduled))
);

create table atum_private.work_account_consent_events (
  id bigint generated always as identity primary key,
  owner uuid not null references atum.principals(id) on delete cascade,
  kind text not null check (kind in ('grant', 'revoke')),
  revision bigint not null check (revision >= 1),
  also_when_scheduled boolean not null default false,
  resumed_plan text check (resumed_plan is null or resumed_plan in ('codex', 'claude', 'antigravity', 'opencode-go')),
  at timestamptz not null default clock_timestamp()
);
create index work_account_consent_events_owner on atum_private.work_account_consent_events(owner, id);

alter table atum_private.work_account_consents enable row level security;
alter table atum_private.work_account_consent_events enable row level security;
revoke all on atum_private.work_account_consents, atum_private.work_account_consent_events
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- Keep pinned Mac choices consistent when account-level consent changes.
create trigger work_selection_mac_sweep after insert or update on atum_private.work_account_consents
  for each row execute function atum_private.work_selection_mac_sweep_consent();

-- BEGIN ACCOUNT CONSENT BACKFILL
-- Owners who already have at least one active per-provider grant receive an
-- account-level grant. granted_at is placed strictly before any pre-existing
-- explicit per-provider revoke (state='off' with revoked_at) so paused plans
-- stay paused until explicitly resumed.
-- also_when_scheduled is derived strictly from active non-opencode-go grants so
-- a Go-only foreground owner never receives scheduled authority for other plans.
-- Revision starts strictly above any 0596 observed_ms snapshot (subscription
-- facts without a work_consents row) so upgrades never move revisions backward.
with unconsented_facts as (
  select
    d.owner_principal as owner,
    max(f.observed_ms) as max_observed_ms
  from atum_private.device_services d
  join atum_private.work_subscription_facts f on f.device_service_id = d.device_service_id
  left join atum_private.work_consents fc
    on fc.owner = d.owner_principal and fc.provider = f.provider
  where fc.owner is null
  group by d.owner_principal
),
consent_agg as (
  select
    c.owner,
    bool_or(c.state = 'on') as has_any_on,
    coalesce(bool_or(c.also_when_scheduled) filter (where c.state = 'on' and c.provider <> 'opencode-go'), false) as any_non_go_sched,
    max(c.revision) as max_c_rev,
    least(
      coalesce(min(c.granted_at) filter (where c.state = 'on'), clock_timestamp()),
      coalesce(min(c.revoked_at) filter (where c.state = 'off') - interval '1 millisecond', clock_timestamp())
    ) as backfilled_granted_at
  from atum_private.work_consents c
  group by c.owner
),
on_candidates as (
  select
    ca.owner,
    ca.any_non_go_sched as also_when_scheduled,
    greatest(
      1::bigint,
      ca.max_c_rev,
      case when uf.max_observed_ms is not null then uf.max_observed_ms + 1 else 0::bigint end
    ) as rev,
    ca.backfilled_granted_at
  from consent_agg ca
  left join unconsented_facts uf on uf.owner = ca.owner
  where ca.has_any_on
),
inserted_on as (
  insert into atum_private.work_account_consents (
    owner, state, also_when_scheduled, revision, granted_at, revoked_at, updated_at
  )
  select
    owner,
    'on',
    also_when_scheduled,
    rev,
    backfilled_granted_at,
    null,
    clock_timestamp()
  from on_candidates
  on conflict (owner) do nothing
  returning owner, revision, also_when_scheduled
),
off_candidates as (
  select
    uf.owner,
    greatest(coalesce(ca.max_c_rev, 0::bigint), uf.max_observed_ms) + 1 as rev
  from unconsented_facts uf
  left join consent_agg ca on ca.owner = uf.owner
  where not coalesce(ca.has_any_on, false)
),
inserted_off as (
  insert into atum_private.work_account_consents (
    owner, state, also_when_scheduled, revision, granted_at, revoked_at, updated_at
  )
  select
    owner,
    'off',
    false,
    rev,
    null,
    clock_timestamp(),
    clock_timestamp()
  from off_candidates
  on conflict (owner) do nothing
  returning owner, revision, also_when_scheduled
)
insert into atum_private.work_account_consent_events (owner, kind, revision, also_when_scheduled)
select owner, 'grant', revision, also_when_scheduled from inserted_on
union all
select owner, 'revoke', revision, also_when_scheduled from inserted_off;
-- END ACCOUNT CONSENT BACKFILL

-- Account-level consent projection for the owner's devices and clients.
create function atum_private.work_account_consent_record(p_owner uuid) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce((
    select jsonb_build_object(
        'state', ac.state,
        'alsoWhenScheduled', ac.also_when_scheduled,
        'revision', ac.revision,
        'pausedPlans', case when ac.state = 'on' then coalesce((
          select jsonb_agg(c.provider order by c.provider)
          from atum_private.work_consents c
          where c.owner = p_owner
            and c.state = 'off'
            and c.revoked_at > ac.granted_at
        ), '[]'::jsonb) else '[]'::jsonb end
      )
      || case when ac.granted_at is null then '{}'::jsonb
              else jsonb_build_object('grantedAt', floor(extract(epoch from ac.granted_at) * 1000)::bigint) end
      || case when ac.revoked_at is null then '{}'::jsonb
              else jsonb_build_object('revokedAt', floor(extract(epoch from ac.revoked_at) * 1000)::bigint) end
    from atum_private.work_account_consents ac
    where ac.owner = p_owner
  ), jsonb_build_object(
    'state', 'off',
    'alsoWhenScheduled', false,
    'revision', 0,
    'pausedPlans', '[]'::jsonb
  ))
$$;
revoke all on function atum_private.work_account_consent_record(uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- Effective coverage: explicit per-provider pause wins; then account-level grant
-- across all active enrolled Macs and eligible personal assistants; then legacy
-- per-provider grant; otherwise fail closed.
create or replace function atum_private.work_consent_covers(
  p_owner uuid, p_device uuid, p_agent uuid, p_provider text
) returns boolean language sql stable security definer
set search_path = pg_catalog, pg_temp as $$
  select exists(
    select 1
    from atum_private.device_services d
    join atum_private.work_routes w
      on w.device_service_id = d.device_service_id
     and w.enrollment_epoch = d.enrollment_epoch
    left join atum_private.work_account_consents ac
      on ac.owner = p_owner
    left join atum_private.work_consents c
      on c.owner = p_owner and c.provider = p_provider
    left join atum_private.work_agent_state s
      on s.device_service_id = d.device_service_id
     and s.agent_principal = p_agent
    where d.device_service_id = p_device
      and d.owner_principal = p_owner
      and d.state = 'active'
      and atum_private.work_agent_eligible(p_owner, p_agent)
      and not coalesce(s.excluded, false)
      and case
        when c.state = 'off' and c.revoked_at > coalesce(ac.granted_at, '-infinity'::timestamptz) then
          false
        when ac.state = 'on' then
          true
        when c.state = 'on' then
          p_device = any(c.devices)
          and (c.all_owner_agents or (p_agent = any(c.agents) and coalesce(s.announced, false)))
        else
          false
      end
  )
$$;

-- Backward-compatible per-provider consent record projection for existing clients.
create or replace function atum_private.work_consent_record(p_owner uuid, p_provider text) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select case
    when c.state = 'off' and c.revoked_at > coalesce(ac.granted_at, '-infinity'::timestamptz) then
      jsonb_build_object(
        'provider', p_provider,
        'state', 'off',
        'agents', '[]'::jsonb,
        'devices', '[]'::jsonb,
        'alsoWhenScheduled', false,
        'revision', greatest(coalesce(ac.revision, 0), c.revision)
      )
      || case when c.granted_at is null then '{}'::jsonb
              else jsonb_build_object('grantedAt', floor(extract(epoch from c.granted_at) * 1000)::bigint) end
      || case when c.revoked_at is null then '{}'::jsonb
              else jsonb_build_object('revokedAt', floor(extract(epoch from c.revoked_at) * 1000)::bigint) end
    when ac.state = 'on' then
      jsonb_build_object(
        'provider', p_provider,
        'state', 'on',
        'agents', '"all"'::jsonb,
        'devices', coalesce((
          select to_jsonb((array_agg(d.device_service_id order by d.device_service_id))[1:32])
          from atum_private.device_services d
          join atum_private.work_routes w
            on w.device_service_id = d.device_service_id
           and w.enrollment_epoch = d.enrollment_epoch
          where d.owner_principal = p_owner and d.state = 'active'
        ), '[]'::jsonb),
        'alsoWhenScheduled', (ac.also_when_scheduled and p_provider <> 'opencode-go'),
        'revision', greatest(ac.revision, coalesce(c.revision, 0)),
        'grantedAt', floor(extract(epoch from ac.granted_at) * 1000)::bigint
      )
    when c.owner is not null then
      jsonb_build_object(
        'provider', c.provider,
        'state', c.state,
        'agents', case when c.all_owner_agents then '"all"'::jsonb else to_jsonb(c.agents) end,
        'devices', to_jsonb(c.devices),
        'alsoWhenScheduled', (c.also_when_scheduled and p_provider <> 'opencode-go'),
        'revision', greatest(coalesce(ac.revision, 0), c.revision)
      )
      || case when c.granted_at is null then '{}'::jsonb
              else jsonb_build_object('grantedAt', floor(extract(epoch from c.granted_at) * 1000)::bigint) end
      || case when c.revoked_at is null then '{}'::jsonb
              else jsonb_build_object('revokedAt', floor(extract(epoch from c.revoked_at) * 1000)::bigint) end
    when ac.owner is not null then
      jsonb_build_object(
        'provider', p_provider,
        'state', 'off',
        'agents', '[]'::jsonb,
        'devices', '[]'::jsonb,
        'alsoWhenScheduled', false,
        'revision', ac.revision
      )
      || case when ac.granted_at is null then '{}'::jsonb
              else jsonb_build_object('grantedAt', floor(extract(epoch from ac.granted_at) * 1000)::bigint) end
      || case when ac.revoked_at is null then '{}'::jsonb
              else jsonb_build_object('revokedAt', floor(extract(epoch from ac.revoked_at) * 1000)::bigint) end
    else
      jsonb_build_object(
        'provider', p_provider,
        'state', 'off',
        'agents', '[]'::jsonb,
        'devices', '[]'::jsonb,
        'alsoWhenScheduled', false,
        'revision', 0
      )
  end
  from (select 1) one
  left join atum_private.work_account_consents ac on ac.owner = p_owner
  left join atum_private.work_consents c on c.owner = p_owner and c.provider = p_provider
$$;

create or replace function atum_private.work_consent_snapshot(p_owner uuid, p_device uuid) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
      'provider', 'codex',
      'state', case
        when c.state = 'off' and c.revoked_at > coalesce(ac.granted_at, '-infinity'::timestamptz) then 'off'
        when ac.state = 'on' then 'on'
        else coalesce(c.state, 'off')
      end,
      'revision', greatest(coalesce(ac.revision, 0), coalesce(c.revision, 0)),
      'agents', coalesce((
        select jsonb_agg(a order by a)
        from atum_private.work_entitled(p_owner) a
        where atum_private.work_consent_covers(p_owner, p_device, a, 'codex')
      ), '[]'::jsonb),
      'alsoWhenScheduled', case
        when c.state = 'off' and c.revoked_at > coalesce(ac.granted_at, '-infinity'::timestamptz) then false
        when ac.state = 'on' then ac.also_when_scheduled
        else coalesce(c.also_when_scheduled, false)
      end
    )
    || case
      when c.state = 'off' and c.revoked_at > coalesce(ac.granted_at, '-infinity'::timestamptz) then
        case when c.granted_at is null then '{}'::jsonb
             else jsonb_build_object('grantedAt', floor(extract(epoch from c.granted_at) * 1000)::bigint) end
      when ac.state = 'on' then
        jsonb_build_object('grantedAt', floor(extract(epoch from ac.granted_at) * 1000)::bigint)
      when c.granted_at is not null then
        jsonb_build_object('grantedAt', floor(extract(epoch from c.granted_at) * 1000)::bigint)
      when ac.granted_at is not null then
        jsonb_build_object('grantedAt', floor(extract(epoch from ac.granted_at) * 1000)::bigint)
      else '{}'::jsonb
    end
  from (select 1) one
  left join atum_private.work_account_consents ac on ac.owner = p_owner
  left join atum_private.work_consents c on c.owner = p_owner and c.provider = 'codex'
$$;

-- Keep 1.2 ack head aligned with the projected account/provider consent revision.
create or replace function atum.device_service_work_sync_ack_12(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_result jsonb; v_device uuid; v_rev bigint; v_head bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  if p_input ? 'consentRevision' and (jsonb_typeof(p_input->'consentRevision') is distinct from 'number' or coalesce(p_input->>'consentRevision', '') !~ '^[0-9]{1,15}$')
    then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_result := atum.device_service_work_sync_ack(p_owner, p_input - 'consentRevision');
  if p_input ? 'consentRevision' then
    v_device := (p_input->>'deviceServiceId')::uuid; v_rev := (p_input->>'consentRevision')::bigint;
    select greatest(coalesce(ac.revision, 0), coalesce(c.revision, 0)) into v_head
    from (select 1) one
    left join atum_private.work_account_consents ac on ac.owner = p_owner
    left join atum_private.work_consents c on c.owner = p_owner and c.provider = 'codex';
    if v_rev > v_head then raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'ahead_of_head'; end if;
    insert into atum_private.work_consent_delivery(device_service_id, applied_revision) values (v_device, v_rev)
      on conflict (device_service_id) do update set applied_revision = greatest(work_consent_delivery.applied_revision, excluded.applied_revision), applied_at = clock_timestamp();
  end if;
  return v_result;
end $$;

-- Legacy per-provider setter advances monotonically above both account and provider revisions.
create or replace function atum.device_service_work_consent_set(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_provider text := p_input->>'provider';
  c atum_private.work_consents;
  ac atum_private.work_account_consents;
  v_agents uuid[];
  v_devices uuid[];
  v_sched boolean;
  v_rev bigint;
  v_item jsonb;
  v_all boolean := coalesce(p_input->'agents' = '"all"'::jsonb, false);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_set'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'provider', 'agents', 'devices', 'alsoWhenScheduled'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity', 'opencode-go')
    or not (v_all or case when jsonb_typeof(p_input->'agents') = 'array' then jsonb_array_length(p_input->'agents') between 1 and 256 else false end)
    or jsonb_typeof(p_input->'devices') is distinct from 'array' or jsonb_array_length(p_input->'devices') not between 1 and 32
    or jsonb_typeof(p_input->'alsoWhenScheduled') is distinct from 'boolean'
    or (v_provider = 'opencode-go' and p_input->'alsoWhenScheduled' = 'true'::jsonb)
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  for v_item in select value from jsonb_array_elements(case when v_all then '[]'::jsonb else p_input->'agents' end) loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  end loop;
  for v_item in select value from jsonb_array_elements(p_input->'devices') loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  end loop;
  select array_agg(x::uuid order by x) into v_agents from jsonb_array_elements_text(case when v_all then '[]'::jsonb else p_input->'agents' end) x;
  select array_agg(x::uuid order by x) into v_devices from jsonb_array_elements_text(p_input->'devices') x;
  if cardinality(v_agents) <> (select count(distinct a) from unnest(v_agents) a) or cardinality(v_devices) <> (select count(distinct d) from unnest(v_devices) d)
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_agents := coalesce(v_agents, '{}'::uuid[]);
  v_sched := (p_input->>'alsoWhenScheduled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if exists(select 1 from unnest(v_agents) a where not exists(select 1 from atum_private.work_entitled(p_owner) e where e = a))
    then raise exception 'matrix_denied' using detail = 'not_eligible'; end if;
  if exists(select 1 from unnest(v_devices) x where not exists(select 1 from atum_private.device_services d join atum_private.work_routes w on w.device_service_id = d.device_service_id
      where d.device_service_id = x and d.owner_principal = p_owner and d.state = 'active'))
    then raise exception 'matrix_denied' using detail = 'unknown_device'; end if;
  select * into ac from atum_private.work_account_consents where owner = p_owner for share;
  select * into c from atum_private.work_consents where owner = p_owner and provider = v_provider for update;
  if found and c.state = 'on' and c.all_owner_agents = v_all and c.agents = v_agents and c.devices = v_devices and c.also_when_scheduled = v_sched then
    return atum_private.work_consent_record(p_owner, v_provider);
  end if;
  v_rev := greatest(coalesce(c.revision, 0), coalesce(ac.revision, 0)) + 1;
  insert into atum_private.work_consents(owner, provider, state, agents, devices, also_when_scheduled, revision, granted_at, revoked_at, all_owner_agents)
    values (p_owner, v_provider, 'on', v_agents, v_devices, v_sched, v_rev, clock_timestamp(), null, v_all)
    on conflict (owner, provider) do update set all_owner_agents = excluded.all_owner_agents, state = 'on', agents = excluded.agents, devices = excluded.devices,
      also_when_scheduled = excluded.also_when_scheduled, revision = excluded.revision, granted_at = excluded.granted_at, revoked_at = null, updated_at = clock_timestamp();
  insert into atum_private.work_consent_events(owner, provider, kind, revision, agents, devices, also_when_scheduled, all_owner_agents)
    values (p_owner, v_provider, 'grant', v_rev, v_agents, v_devices, v_sched, v_all);
  return atum_private.work_consent_record(p_owner, v_provider);
end $$;

-- Per-provider revoke doubles as a per-plan pause override when account consent is on.
create or replace function atum.device_service_work_consent_revoke(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_provider text := p_input->>'provider';
  c atum_private.work_consents;
  ac atum_private.work_account_consents;
  v_rev bigint;
  v_now timestamptz;
  v_revoked_at timestamptz;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_revoke'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'provider'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or v_provider not in ('codex', 'claude', 'antigravity', 'opencode-go')
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into ac from atum_private.work_account_consents where owner = p_owner for share;
  select * into c from atum_private.work_consents where owner = p_owner and provider = v_provider for update;
  -- Idempotent only if this provider is already effectively off (not currently covered by an active account grant).
  if found and c.state = 'off'
    and not (coalesce(ac.state = 'on', false) and not coalesce(c.revoked_at > ac.granted_at, false))
  then
    return atum_private.work_consent_record(p_owner, v_provider);
  end if;
  v_now := clock_timestamp();
  v_revoked_at := case when ac.state = 'on' then greatest(v_now, ac.granted_at + interval '1 microsecond') else v_now end;
  v_rev := greatest(coalesce(c.revision, 0), coalesce(ac.revision, 0)) + 1;
  if c.owner is null then
    insert into atum_private.work_consents(owner, provider, state, revision, revoked_at, updated_at)
    values (p_owner, v_provider, 'off', v_rev, v_revoked_at, v_now);
  else
    update atum_private.work_consents
    set all_owner_agents = false, state = 'off', agents = '{}', devices = '{}',
        also_when_scheduled = false, revision = v_rev, revoked_at = v_revoked_at, updated_at = v_now
    where owner = p_owner and provider = v_provider;
  end if;
  insert into atum_private.work_consent_events(owner, provider, kind, revision) values (p_owner, v_provider, 'revoke', v_rev);
  return atum_private.work_consent_record(p_owner, v_provider);
end $$;

-- Account-level Work consent RPCs (service_role only; owner from verified Shell auth).
create function atum.device_service_work_account_consent_read(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or p_input->>'operation' is distinct from 'work_account_consent_read'
    or (p_input - array['operation']) <> '{}'::jsonb
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return atum_private.work_account_consent_record(p_owner);
end $$;

create function atum.device_service_work_account_consent_set(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  ac atum_private.work_account_consents;
  v_sched boolean;
  v_resume_plan text;
  v_plan_was_paused boolean := false;
  v_now timestamptz;
  v_granted_at timestamptz;
  v_rev bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or p_input->>'operation' is distinct from 'work_account_consent_set'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'alsoWhenScheduled', 'resumePlan'))
    or jsonb_typeof(p_input->'alsoWhenScheduled') is distinct from 'boolean'
    or (p_input ? 'resumePlan' and (
      jsonb_typeof(p_input->'resumePlan') is distinct from 'string'
      or p_input->>'resumePlan' not in ('codex', 'claude', 'antigravity', 'opencode-go')
    ))
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_sched := (p_input->>'alsoWhenScheduled')::boolean;
  v_resume_plan := p_input->>'resumePlan';
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;

  select * into ac from atum_private.work_account_consents where owner = p_owner for update;
  if v_resume_plan is not null and ac.state = 'on' then
    v_plan_was_paused := exists(
      select 1 from atum_private.work_consents c
      where c.owner = p_owner and c.provider = v_resume_plan
        and c.state = 'off' and c.revoked_at > ac.granted_at
    );
  end if;

  if ac.owner is not null and ac.state = 'on' and ac.also_when_scheduled = v_sched and not v_plan_was_paused then
    return atum_private.work_account_consent_record(p_owner);
  end if;

  v_now := clock_timestamp();
  v_rev := greatest(
    coalesce(ac.revision, 0),
    coalesce((select max(revision) from atum_private.work_consents where owner = p_owner), 0)
  ) + 1;

  if ac.owner is null or ac.state <> 'on' then
    -- Fresh account grant supersedes any earlier per-provider revokes.
    v_granted_at := greatest(
      v_now,
      coalesce((select max(revoked_at) from atum_private.work_consents where owner = p_owner), v_now)
    );
    insert into atum_private.work_account_consents (
      owner, state, also_when_scheduled, revision, granted_at, revoked_at, updated_at
    ) values (p_owner, 'on', v_sched, v_rev, v_granted_at, null, v_now)
    on conflict (owner) do update set
      state = 'on',
      also_when_scheduled = excluded.also_when_scheduled,
      revision = excluded.revision,
      granted_at = excluded.granted_at,
      revoked_at = null,
      updated_at = excluded.updated_at;
  else
    -- Already on: preserve granted_at so unrelated paused plans stay paused, and only clear resumePlan if requested.
    update atum_private.work_account_consents
    set also_when_scheduled = v_sched, revision = v_rev, updated_at = v_now
    where owner = p_owner;
    if v_plan_was_paused then
      update atum_private.work_consents
      set revoked_at = ac.granted_at, updated_at = v_now
      where owner = p_owner and provider = v_resume_plan and state = 'off';
    end if;
  end if;

  insert into atum_private.work_account_consent_events (owner, kind, revision, also_when_scheduled, resumed_plan)
  values (p_owner, 'grant', v_rev, v_sched, case when v_plan_was_paused then v_resume_plan else null end);
  return atum_private.work_account_consent_record(p_owner);
end $$;

create function atum.device_service_work_account_consent_revoke(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  ac atum_private.work_account_consents;
  v_has_legacy_on boolean;
  v_has_missing_off boolean;
  v_now timestamptz;
  v_rev bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or p_input->>'operation' is distinct from 'work_account_consent_revoke'
    or (p_input - array['operation']) <> '{}'::jsonb
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;

  select * into ac from atum_private.work_account_consents where owner = p_owner for update;
  v_has_legacy_on := exists(select 1 from atum_private.work_consents where owner = p_owner and state = 'on');
  v_has_missing_off := (
    select count(*) from atum_private.work_consents
    where owner = p_owner and state = 'off' and provider in ('codex', 'claude', 'antigravity', 'opencode-go')
  ) < 4;
  if ac.owner is not null and ac.state = 'off' and not v_has_legacy_on and not v_has_missing_off then
    return atum_private.work_account_consent_record(p_owner);
  end if;

  v_now := clock_timestamp();
  v_rev := greatest(
    coalesce(ac.revision, 0),
    coalesce((select max(revision) from atum_private.work_consents where owner = p_owner), 0)
  ) + 1;

  insert into atum_private.work_account_consents (
    owner, state, also_when_scheduled, revision, granted_at, revoked_at, updated_at
  ) values (p_owner, 'off', false, v_rev, null, v_now, v_now)
  on conflict (owner) do update set
    state = 'off',
    also_when_scheduled = false,
    revision = excluded.revision,
    revoked_at = excluded.revoked_at,
    updated_at = excluded.updated_at;

  -- Materialize explicit state='off' rows across all four plans so a rollback to 0596
  -- can never restore implicit connection authority the owner revoked.
  with revoked as (
    insert into atum_private.work_consents (
      owner, provider, state, agents, devices, also_when_scheduled,
      revision, granted_at, revoked_at, updated_at, all_owner_agents
    )
    select
      p_owner, p.plan, 'off', '{}', '{}', false,
      v_rev, null, v_now, v_now, false
    from (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
    on conflict (owner, provider) do update set
      all_owner_agents = false,
      state = 'off',
      agents = '{}',
      devices = '{}',
      also_when_scheduled = false,
      revision = greatest(atum_private.work_consents.revision, excluded.revision),
      revoked_at = excluded.revoked_at,
      updated_at = excluded.updated_at
    where atum_private.work_consents.state <> 'off'
       or atum_private.work_consents.revision < excluded.revision
    returning provider, revision
  )
  insert into atum_private.work_consent_events (owner, provider, kind, revision)
  select p_owner, provider, 'revoke', revision from revoked;

  insert into atum_private.work_account_consent_events (owner, kind, revision, also_when_scheduled)
  values (p_owner, 'revoke', v_rev, false);
  return atum_private.work_account_consent_record(p_owner);
end $$;

revoke all on function atum.device_service_work_account_consent_read(uuid, jsonb),
  atum.device_service_work_account_consent_set(uuid, jsonb),
  atum.device_service_work_account_consent_revoke(uuid, jsonb)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_account_consent_read(uuid, jsonb),
  atum.device_service_work_account_consent_set(uuid, jsonb),
  atum.device_service_work_account_consent_revoke(uuid, jsonb) to service_role;

-- Update 1.3/1.6 sync pull to resolve scheduled flag & revision from account + per-provider consent.
create or replace function atum.device_service_work_sync_pull_13(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_page jsonb; v_opencode_go boolean := p_input->>'contract' = '1.6';
begin
 if p_input->>'contract' is distinct from '1.3' and not coalesce(v_opencode_go, false) then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
 v_page := atum.device_service_work_sync_pull_12(p_owner, jsonb_set(p_input - 'planConsent', '{contract}', '"1.2"'));
 if p_input->'planConsent' = 'true'::jsonb then
   v_page := v_page || jsonb_build_object('planConsents', (
     select jsonb_agg(jsonb_build_object(
       'provider', p.plan,
       'state', case when f.state = 'connected' and e.agents <> '[]'::jsonb then 'on' else 'off' end,
       'agents', case when f.state = 'connected' then e.agents else '[]'::jsonb end,
       'revision', greatest(coalesce(ac.revision, 0), coalesce(c.revision, 0)),
       'alsoWhenScheduled', p.plan <> 'opencode-go' and coalesce(f.state = 'connected' and e.agents <> '[]'::jsonb and eff.also_when_scheduled, false),
       'scheduledAgents', case when p.plan <> 'opencode-go' and f.state = 'connected' and eff.also_when_scheduled then e.agents else '[]'::jsonb end
     ) || case when f.state = 'connected' then jsonb_build_object('grantedAt', coalesce(
         case when ac.state = 'on' and not coalesce(c.state = 'off' and c.revoked_at > coalesce(ac.granted_at, '-infinity'::timestamptz), false)
           then floor(extract(epoch from ac.granted_at) * 1000)::bigint
           when c.granted_at is not null then floor(extract(epoch from c.granted_at) * 1000)::bigint
         end, f.observed_ms)) else '{}'::jsonb end
       order by p.plan)
     from (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
     cross join (select (p_input->>'deviceServiceId')::uuid id) d
     left join atum_private.work_account_consents ac on ac.owner = p_owner
     left join atum_private.work_consents c on c.owner = p_owner and c.provider = p.plan
     cross join lateral (select case
       when c.state = 'off' and c.revoked_at > coalesce(ac.granted_at, '-infinity'::timestamptz) then false
       when ac.state = 'on' then ac.also_when_scheduled
       when c.state = 'on' then c.also_when_scheduled
       else false
     end as also_when_scheduled) eff
     cross join lateral (select coalesce(jsonb_agg(s.agent_principal order by s.agent_principal), '[]'::jsonb) agents
       from atum_private.work_agent_state s
       where s.device_service_id = d.id and s.announced and not s.excluded
         and s.agent_principal in (select jsonb_array_elements_text(v_page->'entitled')::uuid)
         and atum_private.work_consent_covers(p_owner, d.id, s.agent_principal, p.plan)
         and (p.plan <> 'opencode-go' or exists (
           select 1 from atum_private.work_opencode_go_macs(p_owner, s.agent_principal, null) m
           where m.device_service_id = d.id))) e
     left join atum_private.work_subscription_facts f on f.device_service_id = d.id and f.provider = p.plan
     where p.plan <> 'opencode-go' or v_opencode_go));
 end if;
 return v_page || jsonb_build_object('selections', coalesce((select jsonb_agg(jsonb_build_object('agentPrincipal', c.agent,
    'selection', c.work_selection || jsonb_build_object('revision', c.revision)) order by c.agent)
   from atum_private.matrix_model_choices c where c.owner = p_owner and c.work_selection is not null
     and (v_opencode_go or c.work_selection->>'plan' <> 'opencode-go')
     and c.agent in (select jsonb_array_elements_text(v_page->'entitled')::uuid)), '[]'::jsonb));
end $$;

-- Update S2 runtime subscription projection with exact backward-compatible wire keys.
create or replace function atum.agent_runtime_work_subscriptions(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare binding jsonb; v_owner uuid; v_agent uuid;
begin
  binding := atum.agent_runtime_credential_check(p_credential);
  if binding->>'desired' <> 'running' or binding->>'state' <> 'active' then raise exception 'runtime_stale'; end if;
  v_owner := (binding->>'owner')::uuid; v_agent := (binding->>'agent')::uuid;
  return jsonb_build_object('owner', v_owner, 'agent', v_agent, 'subscriptions', coalesce((
    select jsonb_agg(jsonb_build_object(
        'deviceServiceId', d.device_service_id,
        'provider', p.plan,
        'consented', cov.ok,
        'alsoWhenScheduled', cov.ok and p.plan <> 'opencode-go' and eff.also_when_scheduled,
        'connected', coalesce(atum_private.work_subscription_status(d.device_service_id, p.plan) = 'connected', false),
        'consentRevision', rev.n,
        'appliedRevision', rev.n
      ) order by d.created_at, d.device_service_id, p.plan)
    from atum_private.device_services d
      cross join (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
      left join atum_private.work_account_consents ac on ac.owner = v_owner
      left join atum_private.work_consents c on c.owner = v_owner and c.provider = p.plan
      join atum_private.work_routes w on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
      cross join lateral (select atum_private.work_consent_covers(v_owner, d.device_service_id, v_agent, p.plan) as ok) cov
      cross join lateral (select case
        when c.state = 'off' and c.revoked_at > coalesce(ac.granted_at, '-infinity'::timestamptz) then false
        when ac.state = 'on' then ac.also_when_scheduled
        when c.state = 'on' then c.also_when_scheduled
        else false
      end as also_when_scheduled) eff
      cross join lateral (select greatest(coalesce(ac.revision, 0), coalesce(c.revision, 0)) as n) rev
    where d.owner_principal = v_owner and d.state = 'active'
      and atum_private.work_agent_eligible(v_owner, v_agent)
      and (p.plan = 'codex' or atum_private.work_subscription_status(d.device_service_id, p.plan) is not null)
  ), '[]'::jsonb));
end $$;

-- Keep existing work_selection_set callers safe while allowing opted-in callers
-- (requireConsent: true) to receive structured matrix_denied / work_consent_required.
-- Preserves all 0596 OpenCode Go rules and 0597 extended model effort validations.
create or replace function atum.device_service_work_selection_set(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_agent uuid; v_expected bigint; v_selection jsonb; v_revision bigint;
  v_stored jsonb; v_device uuid; v_plan text; v_go_devices uuid[];
  v_require_consent boolean := false;
begin
 if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
   or not (p_input ?& array['operation','agentPrincipal','expectedRevision','selection'])
   or p_input->>'operation' is distinct from 'work_selection_set'
   or p_input - array['operation','agentPrincipal','expectedRevision','selection','requireConsent'] <> '{}'::jsonb
   or (p_input ? 'requireConsent' and jsonb_typeof(p_input->'requireConsent') is distinct from 'boolean')
   or jsonb_typeof(p_input->'selection') is distinct from 'object'
   or jsonb_typeof(p_input->'expectedRevision') is distinct from 'number'
   or (p_input->>'expectedRevision') !~ '^[0-9]{1,16}$'
 then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
 v_require_consent := coalesce(p_input->'requireConsent' = 'true'::jsonb, false);
 v_agent := (p_input->>'agentPrincipal')::uuid; v_expected := (p_input->>'expectedRevision')::bigint;
 if v_expected > 9007199254740991 then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
 v_selection := p_input->'selection';
 if not (v_selection ?& array['provider','plan','model']) or v_selection - array['provider','plan','model','effort','deviceServiceId'] <> '{}'
   or v_selection->>'provider' is distinct from 'atum-work' or coalesce(v_selection->>'plan', '') not in ('codex', 'claude', 'antigravity', 'opencode-go')
   or (v_selection ? 'effort' and coalesce(v_selection->>'effort', '') not in ('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'ultrathink'))
   or (v_selection->>'plan' = 'opencode-go' and
       (v_selection ? 'effort' or not atum_private.work_opencode_go_model_ok(v_selection->>'model')))
   or jsonb_typeof(v_selection->'model') is distinct from 'string' or length(v_selection->>'model') not between 1 and 200
   or (v_selection ? 'deviceServiceId' and (jsonb_typeof(v_selection->'deviceServiceId') not in ('string', 'null')
     or (jsonb_typeof(v_selection->'deviceServiceId') = 'string' and not atum_private.work_uuid_ok(v_selection->>'deviceServiceId'))))
 then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
 v_plan := v_selection->>'plan';
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
 perform atum_private.matrix_model_owned_agent(p_owner, v_agent);
 if v_plan = 'opencode-go' then
   select array_agg(f.device_service_id) into v_go_devices
   from atum_private.work_opencode_go_macs(p_owner, v_agent, v_selection->>'model') f
   join atum_private.work_t3_mcp_runtime_candidates(p_owner) candidate using (device_service_id);
   if v_go_devices is null then
     if v_require_consent and exists (
       select 1 from atum_private.work_signed_in_plan_macs(p_owner) f
       join atum_private.work_t3_mcp_runtime_candidates(p_owner) candidate using (device_service_id)
       where f.plan = 'opencode-go' and f.models <> '[]'::jsonb
         and atum_private.work_agent_eligible(p_owner, v_agent)
         and exists (select 1 from jsonb_array_elements(f.models) m where m->>'id' = v_selection->>'model')
     ) then
       raise exception 'matrix_denied' using detail = 'work_consent_required';
     end if;
     raise exception 'matrix_denied' using detail = 'plan_not_connected_or_consented';
   end if;
 elsif not exists(select 1 from atum_private.device_services d
   join atum_private.work_subscription_facts f on f.device_service_id = d.device_service_id and f.provider = v_selection->>'plan'
   where d.owner_principal = p_owner
     and atum_private.work_agent_eligible(p_owner, v_agent)
     and atum_private.work_subscription_status(d.device_service_id, f.provider) in ('connected', 'stale')
     and (exists(select 1 from jsonb_array_elements(f.models) m where m->>'id' = v_selection->>'model')
       or (f.provider = 'codex' and f.models = '[]'::jsonb)))
 then raise exception 'matrix_denied' using detail = 'plan_not_connected_or_consented';
 elsif v_require_consent and not exists(select 1 from atum_private.device_services d
   join atum_private.work_subscription_facts f on f.device_service_id = d.device_service_id and f.provider = v_selection->>'plan'
   where d.owner_principal = p_owner and d.state = 'active'
     and atum_private.work_agent_eligible(p_owner, v_agent)
     and atum_private.work_consent_covers(p_owner, d.device_service_id, v_agent, v_plan)
     and atum_private.work_subscription_status(d.device_service_id, f.provider) in ('connected', 'stale')
     and (exists(select 1 from jsonb_array_elements(f.models) m where m->>'id' = v_selection->>'model')
       or (f.provider = 'codex' and f.models = '[]'::jsonb)))
 then raise exception 'matrix_denied' using detail = 'work_consent_required'; end if;
 select revision, work_selection into v_revision, v_stored from atum_private.matrix_model_choices where owner = p_owner and agent = v_agent for update;
 if coalesce(v_revision, 0) <> v_expected then raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'selection_revision'; end if;
 if v_selection ? 'deviceServiceId' then
  if jsonb_typeof(v_selection->'deviceServiceId') = 'null' then
   v_selection := v_selection - 'deviceServiceId';
  else
   v_device := (v_selection->>'deviceServiceId')::uuid;
   if not exists(select 1 from atum_private.device_services d where d.device_service_id = v_device and d.owner_principal = p_owner and d.state = 'active'
     and atum_private.work_consent_covers(p_owner, v_device, v_agent, v_plan)
     and (v_plan <> 'opencode-go' or v_device = any(v_go_devices)))
   then
     if v_require_consent and exists(select 1 from atum_private.device_services d
       join atum_private.work_routes w on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
       where d.device_service_id = v_device and d.owner_principal = p_owner and d.state = 'active'
         and atum_private.work_agent_eligible(p_owner, v_agent)
         and not atum_private.work_consent_covers(p_owner, v_device, v_agent, v_plan))
     then raise exception 'matrix_denied' using detail = 'work_consent_required'; end if;
     raise exception 'matrix_invalid' using detail = 'invalid_field';
   end if;
  end if;
 elsif v_stored ? 'deviceServiceId' then
  v_device := (v_stored->>'deviceServiceId')::uuid;
  if exists(select 1 from atum_private.device_services d where d.device_service_id = v_device and d.owner_principal = p_owner and d.state = 'active'
    and atum_private.work_consent_covers(p_owner, v_device, v_agent, v_plan)
    and (v_plan <> 'opencode-go' or v_device = any(v_go_devices)))
  then v_selection := v_selection || jsonb_build_object('deviceServiceId', v_device); end if;
 end if;
 -- Check the final device after resolving the explicit or inherited pin (0597).
 if v_selection ? 'deviceServiceId' and v_plan <> 'opencode-go' and not exists (
   select 1 from atum_private.work_subscription_facts f
   where f.device_service_id = (v_selection->>'deviceServiceId')::uuid and f.provider = v_plan
     and atum_private.work_subscription_status(f.device_service_id, f.provider) in ('connected', 'stale')
     and (
       exists(select 1 from jsonb_array_elements(f.models) m where m->>'id' = v_selection->>'model'
         and (not (v_selection ? 'effort') or m->'efforts' @> jsonb_build_array(v_selection->'effort')))
       or (v_plan = 'codex' and f.models = '[]'::jsonb and not (v_selection ? 'effort')
         and not exists(
           select 1 from atum_private.work_subscription_facts known
           join atum_private.device_services d using (device_service_id)
           cross join lateral jsonb_array_elements(known.models) m
           where d.owner_principal = p_owner and d.state = 'active' and known.provider = v_plan
             and atum_private.work_subscription_status(known.device_service_id, known.provider) in ('connected', 'stale')
             and m->>'id' = v_selection->>'model'
         ))
     )
 ) then raise exception 'matrix_invalid' using detail = 'invalid_field'; end if;
 if exists(select 1 from atum_private.matrix_model_choices where owner = p_owner and agent = v_agent and work_selection = v_selection) then
  return v_selection || jsonb_build_object('revision', v_revision);
 end if;
 if v_revision is null then
  insert into atum_private.matrix_model_choices(owner, agent, revision, model, effort, policy_digest, work_selection)
   select p_owner, v_agent, 1, c.alias, c.default_effort, p.policy_digest, v_selection
   from atum_private.matrix_model_policy p join atum_private.matrix_model_catalog c on c.alias = 'nguyet-thuc' and c.active
   where p.singleton and p.active;
  if not found then raise exception 'model_policy_unavailable'; end if;
  v_revision := 1;
 else
  update atum_private.matrix_model_choices set revision = revision + 1, work_selection = v_selection, updated_at = clock_timestamp()
    where owner = p_owner and agent = v_agent returning revision into v_revision;
 end if;
 return v_selection || jsonb_build_object('revision', v_revision);
end $$;

-- Allow account deletion erasure to redact departing participant MXIDs on
-- revoked peer_bot_rooms rows without weakening active/pending invariants or
-- touching immutable peer_bot_consent_events.
alter table atum_private.peer_bot_rooms
  alter column initiator_mxid drop not null,
  alter column peer_mxid drop not null,
  add constraint peer_bot_rooms_initiator_mxid_active_check
    check (initiator_state = 'revoked' or initiator_mxid is not null),
  add constraint peer_bot_rooms_peer_mxid_active_check
    check (peer_state = 'revoked' or peer_mxid is not null);

-- Extend account deletion erasure (0573) to explicitly delete work_account_consents*
-- and revoke/redact 0602 peer_bot_rooms for the departing principal while leaving
-- immutable peer_bot_consent_events untouched (zero audit-trigger bypass).
do $erasure$
declare
  body text;
  marker text := 'delete from atum_private.work_consent_events where owner=p;';
  addition text := E'\n delete from atum_private.work_account_consents where owner=p;\n'
    || E' delete from atum_private.work_account_consent_events where owner=p;\n'
    || E' update atum_private.peer_bot_rooms\n'
    || E'  set initiator_state=case when initiator_owner=p then ''revoked'' else initiator_state end,\n'
    || E'      peer_state=case when peer_owner=p then ''revoked'' else peer_state end,\n'
    || E'      initiator_mxid=case when initiator_owner=p then null else initiator_mxid end,\n'
    || E'      peer_mxid=case when peer_owner=p then null else peer_mxid end,\n'
    || E'      initiator_scope=case when initiator_owner=p then null else initiator_scope end,\n'
    || E'      peer_scope=case when peer_owner=p then null else peer_scope end,\n'
    || E'      revoked_at=coalesce(revoked_at,clock_timestamp()),\n'
    || E'      revoked_by=coalesce(revoked_by,p),\n'
    || E'      revision=case when (initiator_owner=p and initiator_state<>''revoked'')\n'
    || E'        or (peer_owner=p and peer_state<>''revoked'') then revision+1 else revision end\n'
    || E'  where initiator_owner=p or peer_owner=p;';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0605 account deletion erasure predecessor drift';
  end if;
  execute replace(body, marker, marker || addition);
end $erasure$;

commit;
