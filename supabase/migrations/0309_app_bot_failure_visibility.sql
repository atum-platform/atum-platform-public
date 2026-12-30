-- App-bot failure visibility (2026-10-25 Skinexa diagnosis).
-- 1. app_bot_turn_resolve accepted refunded, charged_answer_lost and confirmed_answered only, while the
--    table check (0185) and spec/app-bots/v1 also name not_charged: the right resolution for a turn whose
--    provider failed before it ran could not be recorded.
-- 2. The Shell now stores the provider's raw failure code after the mapped class in
--    app_bot_turn_attempts.result_class ("outcome_unknown:specialist_upstream_503"). The one place SQL reads
--    that column (app_bot_turn_attempt_finish choosing app_timeout) now compares the class before the colon,
--    so a suffixed value cannot change a turn's outcome. A plain class behaves exactly as before.
-- Both functions keep their signature, owner, security definer and search_path pin, so the 0185 grants stand.
-- Rollback: supabase/rollbacks/0309_app_bot_failure_visibility.down.sql.
begin;

create or replace function atum.app_bot_turn_resolve(p_operator text,p_turn uuid,p_resolution text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin if p_operator is null or p_resolution not in ('refunded','not_charged','charged_answer_lost','confirmed_answered') then raise exception 'app_bot_invalid' using errcode='22023';end if;update atum_private.app_bot_turns set reconciliation_resolution=p_resolution,reconciliation_resolved_at=clock_timestamp(),updated_at=clock_timestamp() where id=p_turn and state='reconciling' and reconciliation_resolution is null;if not found then raise exception 'turn_not_reconciling' using errcode='PT409';end if;return true;end $$;

create or replace function atum.app_bot_turn_attempt_finish(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_turn uuid,p_kind text,p_attempt integer,p_outcome text,p_result_class text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; a atum_private.app_bot_turn_attempts;
begin
  select * into b from atum_private.app_bots where slug=p_slug; if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  select * into t from atum_private.app_bot_turns where id=p_turn and app_id=b.app_id for update;
  select * into a from atum_private.app_bot_turn_attempts where turn_id=p_turn and kind=p_kind and attempt=p_attempt for update;
  if not found or a.outcome is not null or p_outcome not in ('result','refused_before_execution','unknown') then raise exception 'attempt_invalid' using errcode='22023'; end if;
  update atum_private.app_bot_turn_attempts set finished_at=clock_timestamp(),outcome=p_outcome,result_class=p_result_class where turn_id=p_turn and kind=p_kind and attempt=p_attempt;
  if p_outcome='unknown' then update atum_private.app_bot_turns set state='reconciling',outcome_code=case when split_part(p_result_class,':',1)='app_timeout' then 'app_timeout' else 'outcome_unknown' end where id=p_turn and outcome_code is null; end if;
  return true;
end $$;

commit;
