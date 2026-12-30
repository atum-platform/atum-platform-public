-- 0271 rollback: restore the 0187 official-account answer and remove the roster
-- presentation policy.
--
-- Refusals, all before any write:
--   * `unsafe_0271_rollback` for a partial state or a changed official_accounts body;
--   * `0271 rollback refused: roster policy activity exists` while any policy row,
--     audience assignment, or audit event exists. Clear policy rows and assignments
--     with the operator command first; rolling back operator configuration silently
--     would change what people see on next read. Audit-only history — events rows
--     left after the configuration is cleared — is also refused: `roster_policy_events`
--     is the only record of who set or cleared what, so the rollback never destroys
--     it silently. To proceed from an audit-only refusal, preserve and verify the
--     existing database backup through normal custody procedure, then explicitly and
--     deliberately delete the remaining `roster_policy_events` rows as an operator
--     custody decision, and only then run the rollback again.
--
-- Forward migration: supabase/migrations/0271_roster_policy.sql.
begin;
set local lock_timeout = '10s';

do $rollback$
declare
  v_policy boolean := to_regclass('atum_private.roster_policy') is not null;
  v_assignments boolean := to_regclass('atum_private.roster_audience_assignments') is not null;
  v_events boolean := to_regclass('atum_private.roster_policy_events') is not null;
  v_effective boolean := to_regprocedure('atum.roster_policy_effective(uuid)') is not null;
  v_set boolean := to_regprocedure('atum.roster_policy_set(text,uuid,text,text,text,boolean,integer,text,text)') is not null;
  v_audience boolean := to_regprocedure('atum_private.roster_audience(uuid)') is not null;
  v_body text;
begin
  if not v_policy and not v_assignments and not v_events and not v_effective and not v_set and not v_audience then
    select prosrc into v_body from pg_proc where oid = 'atum.official_accounts(uuid)'::regprocedure;
    if position('roster_audience' in coalesce(v_body, '')) > 0 then
      raise exception 'unsafe_0271_rollback: official answer still reads roster policy';
    end if;
    return;
  end if;
  if not (v_policy and v_assignments and v_events and v_effective and v_set and v_audience) then
    raise exception 'unsafe_0271_rollback: partial 0271 state';
  end if;
  -- Nothing is seeded. Any policy row or audience assignment is active operator
  -- configuration, and any `roster_policy_events` row is operator audit history
  -- that has no other record; both refuse the rollback before any write. The
  -- audit-only case (history after the configuration is cleared) is released only
  -- by an explicit operator custody decision against a verified backup, never
  -- by this file.
  if exists (select 1 from atum_private.roster_policy)
    or exists (select 1 from atum_private.roster_audience_assignments)
    or exists (select 1 from atum_private.roster_policy_events) then
    raise exception '0271 rollback refused: roster policy activity exists';
  end if;
end $rollback$;

create or replace function atum.official_accounts(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  verdict record;
  v_accounts jsonb;
  v_founder text;
begin
  if p_owner is null then raise exception 'account_verification_invalid' using errcode = '22023'; end if;
  perform 1 from atum.principals where id = p_owner and state = 'active';
  if not found then raise exception 'account_verification_denied' using errcode = '42501'; end if;
  select * into verdict from atum.check_rate_limit('official-accounts-3600:' || p_owner::text, 120, 3600);
  if not verdict.allowed then
    raise exception 'official_accounts_rate_limited' using errcode = 'PT429', detail = verdict.retry_after_seconds::text;
  end if;
  with listed as (
    select u.matrix_user, v.tier, v.role,
      (select a.handle from atum_private.aliases a where a.principal = v.principal and a.state = 'assigned') as handle,
      case v.tier when 'official' then 0 else 1 end as tier_order
    from atum_private.account_verifications v
    join atum.principals p on p.id = v.principal and p.kind = 'human' and p.state = 'active'
    join atum_private.human_matrix_users u on u.principal = v.principal
    join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
  ), shown as (
    (select * from listed where role = 'founder')
    union all
    (select * from listed where role is null
      order by tier_order, matrix_user collate "C"
      limit 64 - (select count(*) from listed where role = 'founder'))
  )
  select coalesce(jsonb_agg(jsonb_build_object('user_id', matrix_user, 'tier', tier, 'role', role, 'handle', handle)
      order by tier_order, matrix_user collate "C"), '[]'::jsonb),
    max(matrix_user) filter (where role = 'founder')
    into v_accounts, v_founder from shown;
  return jsonb_build_object('founder', case when v_founder is null then null else jsonb_build_object('user_id', v_founder) end,
    'accounts', v_accounts);
end $$;

drop function atum.roster_policy_effective(uuid);
drop function atum.roster_audience_plan(uuid);
drop function atum.roster_policy_plan(text, text);
drop function atum.roster_audience_clear(text, uuid, uuid, text);
drop function atum.roster_audience_assign(text, uuid, uuid, text);
drop function atum.roster_policy_clear(text, uuid, text, text, text, text);
drop function atum.roster_policy_set(text, uuid, text, text, text, boolean, integer, text, text);
drop function atum_private.roster_audience(uuid);
drop function atum_private.roster_policy_request_conflict();
drop function atum_private.roster_policy_entry_lock(text, text, text);
drop function atum_private.roster_policy_request_lock(text, uuid);
drop function atum_private.roster_policy_operator_valid(text, text);
drop function atum_private.roster_policy_valid(text, text, text, boolean, integer, text);
drop table atum_private.roster_policy_events;
drop table atum_private.roster_audience_assignments;
drop table atum_private.roster_policy;

commit;
