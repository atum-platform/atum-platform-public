begin;

-- Back to the 0185 bodies. A not_charged resolution already recorded stays valid: the table check allows it.
create or replace function atum.app_bot_turn_resolve(p_operator text,p_turn uuid,p_resolution text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin if p_operator is null or p_resolution not in ('refunded','charged_answer_lost','confirmed_answered') then raise exception 'app_bot_invalid' using errcode='22023';end if;update atum_private.app_bot_turns set reconciliation_resolution=p_resolution,reconciliation_resolved_at=clock_timestamp(),updated_at=clock_timestamp() where id=p_turn and state='reconciling' and reconciliation_resolution is null;if not found then raise exception 'turn_not_reconciling' using errcode='PT409';end if;return true;end $$;

create or replace function atum.app_bot_turn_attempt_finish(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_turn uuid,p_kind text,p_attempt integer,p_outcome text,p_result_class text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; a atum_private.app_bot_turn_attempts;
begin
  select * into b from atum_private.app_bots where slug=p_slug; if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  select * into t from atum_private.app_bot_turns where id=p_turn and app_id=b.app_id for update;
  select * into a from atum_private.app_bot_turn_attempts where turn_id=p_turn and kind=p_kind and attempt=p_attempt for update;
  if not found or a.outcome is not null or p_outcome not in ('result','refused_before_execution','unknown') then raise exception 'attempt_invalid' using errcode='22023'; end if;
  update atum_private.app_bot_turn_attempts set finished_at=clock_timestamp(),outcome=p_outcome,result_class=p_result_class where turn_id=p_turn and kind=p_kind and attempt=p_attempt;
  if p_outcome='unknown' then update atum_private.app_bot_turns set state='reconciling',outcome_code=case when p_result_class='app_timeout' then 'app_timeout' else 'outcome_unknown' end where id=p_turn and outcome_code is null; end if;
  return true;
end $$;

commit;
