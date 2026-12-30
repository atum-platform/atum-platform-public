-- REQ-NEW-USER-FLOW-LEAN-01 Slice NF-2a: conditional onboarding account consent
-- guard (`onlyIfUntouched`) and opt-in history projection (`includeHistory`).
-- Preserves 100% backward compatibility for existing 0605 callers and strict
-- older Desktop/iOS parsers when the new opt-in flags are omitted.
-- Rollback: supabase/rollbacks/0616_work_account_consent_conditional_onboarding.down.sql
begin;
set local lock_timeout = '5s';

-- Server-owned check for any prior account-level or legacy per-provider consent
-- history (active grants, revokes, or audit events). Runs only inside security
-- definer RPCs under verified owner identity.
create or replace function atum_private.work_account_consent_has_history(p_owner uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select
    exists(select 1 from atum_private.work_account_consents where owner = p_owner)
    or exists(select 1 from atum_private.work_account_consent_events where owner = p_owner)
    or exists(select 1 from atum_private.work_consents where owner = p_owner)
    or exists(select 1 from atum_private.work_consent_events where owner = p_owner)
$$;
revoke all on function atum_private.work_account_consent_has_history(uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- Account-level Work consent read: exact 0605 shape unless opt-in
-- `includeHistory: true` is requested, in which case `hasHistory` is appended
-- within the same statement snapshot.
create or replace function atum.device_service_work_account_consent_read(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_include_history boolean := false;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or p_input->>'operation' is distinct from 'work_account_consent_read'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'includeHistory'))
    or (p_input ? 'includeHistory' and jsonb_typeof(p_input->'includeHistory') is distinct from 'boolean')
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_include_history := coalesce(p_input->'includeHistory' = 'true'::jsonb, false);
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if not v_include_history then
    return atum_private.work_account_consent_record(p_owner);
  end if;
  return atum_private.work_account_consent_record(p_owner)
    || jsonb_build_object('hasHistory', atum_private.work_account_consent_has_history(p_owner));
end $$;

-- Account-level Work consent write: preserves exact 0605 behavior when
-- `onlyIfUntouched` is omitted or false, and adds a lock-serialized conditional
-- onboarding guard refusing any account with prior account or legacy consent
-- history with deterministic PT409 `work_account_consent_already_configured`.
create or replace function atum.device_service_work_account_consent_set(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  ac atum_private.work_account_consents;
  v_sched boolean;
  v_resume_plan text;
  v_only_if_untouched boolean := false;
  v_plan_was_paused boolean := false;
  v_now timestamptz;
  v_granted_at timestamptz;
  v_rev bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or p_input->>'operation' is distinct from 'work_account_consent_set'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'alsoWhenScheduled', 'resumePlan', 'onlyIfUntouched'))
    or jsonb_typeof(p_input->'alsoWhenScheduled') is distinct from 'boolean'
    or (p_input ? 'resumePlan' and (
      jsonb_typeof(p_input->'resumePlan') is distinct from 'string'
      or p_input->>'resumePlan' not in ('codex', 'claude', 'antigravity', 'opencode-go')
    ))
    or (p_input ? 'onlyIfUntouched' and jsonb_typeof(p_input->'onlyIfUntouched') is distinct from 'boolean')
  then raise exception 'matrix_invalid' using detail = 'invalid'; end if;
  v_sched := (p_input->>'alsoWhenScheduled')::boolean;
  v_resume_plan := p_input->>'resumePlan';
  v_only_if_untouched := coalesce(p_input->'onlyIfUntouched' = 'true'::jsonb, false);
  if v_only_if_untouched and v_resume_plan is not null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;

  if v_only_if_untouched and atum_private.work_account_consent_has_history(p_owner) then
    raise exception 'work_account_consent_already_configured' using errcode = 'PT409';
  end if;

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

revoke all on function atum.device_service_work_account_consent_read(uuid, jsonb),
  atum.device_service_work_account_consent_set(uuid, jsonb)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_account_consent_read(uuid, jsonb),
  atum.device_service_work_account_consent_set(uuid, jsonb) to service_role;

commit;
