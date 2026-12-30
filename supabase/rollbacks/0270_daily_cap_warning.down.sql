-- 0270 rollback: remove the 80% notice claim and restore 0240's outbox status shape.
--
-- Refusals, all before any write:
--   * `unsafe_0270_rollback` for a partial state, or for a validator/claim body this migration did
--     not write (tamper);
--   * `0270 rollback refused: daily-cap notices exist` while any notice row exists.  Dropping the
--     claims while a warning was delivered would let a later apply notify the same agent again for
--     the same day; finish the day or let the rows expire with their day first.
--
-- Forward migration: supabase/migrations/0270_daily_cap_warning.sql.
begin;
set local lock_timeout = '10s';

do $rollback$
declare
  v_table boolean := to_regclass('atum_private.matrix_model_daily_notices') is not null;
  v_owner boolean := to_regprocedure('atum.matrix_model_daily_notice(uuid,uuid,jsonb)') is not null;
  v_controller boolean := to_regprocedure('atum.cloud_controller_daily_cap_notice(uuid,text,uuid,jsonb)') is not null;
  v_claim boolean := to_regprocedure('atum_private.matrix_model_daily_notice_claim(uuid,uuid,uuid)') is not null;
  v_published boolean := to_regprocedure('atum_private.matrix_model_daily_notice_published(uuid,uuid,text,text,uuid)') is not null;
  actual text;
begin
  if not v_table and not v_owner and not v_controller and not v_claim and not v_published then
    select md5(prosrc) into actual from pg_proc
      where oid = 'atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)'::regprocedure;
    if actual is distinct from '0424bc06d01b03b467f33f9438cc5de3' then
      raise exception 'unsafe_0270_rollback: rolled-back outbox validator changed (%)', coalesce(actual, 'missing');
    end if;
    return;
  end if;
  if not (v_table and v_owner and v_controller and v_claim and v_published) then
    raise exception 'unsafe_0270_rollback: partial 0270 state';
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_daily_notice_claim(uuid,uuid,uuid)'::regprocedure;
  if actual is distinct from '07e8b557bc500b6eb6628bd7902dde71' then
    raise exception 'unsafe_0270_rollback: claim body changed (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_daily_notice_published(uuid,uuid,text,text,uuid)'::regprocedure;
  if actual is distinct from '01cbebafd1964bcd950b75d8acb9c143' then
    raise exception 'unsafe_0270_rollback: published body changed (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)'::regprocedure;
  if actual is distinct from '506e1919fe1152845ba97baf0de51111' then
    raise exception 'unsafe_0270_rollback: outbox validator changed (%)', coalesce(actual, 'missing');
  end if;
  if exists (select 1 from atum_private.matrix_model_daily_notices) then
    raise exception '0270 rollback refused: daily-cap notices exist';
  end if;
end
$rollback$;

drop function atum.cloud_controller_daily_cap_notice(uuid,text,uuid,jsonb);
drop function atum.matrix_model_daily_notice(uuid,uuid,jsonb);
drop function atum_private.matrix_model_daily_notice_published(uuid,uuid,text,text,uuid);
drop function atum_private.matrix_model_daily_notice_claim(uuid,uuid,uuid);
drop table atum_private.matrix_model_daily_notices;

alter table atum_private.cloud_agent_outbox
  drop constraint cloud_agent_outbox_status_code_check,
  add constraint cloud_agent_outbox_status_code_check check (status_code in (
    'stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full',
    'memory_not_saved','couldnt_verify_mac','resuming_on_device','attachment_unsupported',
    'thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable',
    'turn_limit','reminder_missed','stuck','access_final'));

-- 0240's validator, verbatim.
create or replace function atum_private.cloud_agent_outbox_ref_valid(
  p jsonb,p_owner uuid,p_agent uuid) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case p->>'kind'
      when 'answer' then atum_private.json_keys_exact(
          p,array['outboxId','kind','bodySha256','bodyKey'],array['statusCode'])
        and (not p ? 'statusCode' or p->>'statusCode' in
          ('memory_not_saved','saved_to_drive','saved_as_copy','save_unconfirmed'))
      when 'status' then atum_private.json_keys_exact(
          p,array['outboxId','kind','statusCode','bodySha256','bodyKey'])
        and p->>'statusCode' in (
          'stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full',
          'memory_not_saved','couldnt_verify_mac','resuming_on_device','attachment_unsupported',
          'thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable',
          'turn_limit','reminder_missed','stuck','access_final')
      when 'file' then atum_private.json_keys_exact(
          p,array['outboxId','kind','bodySha256','bodyKey'])
      else false end
    and atum_private.json_uuid(p->'outboxId')
    and atum_private.json_text(p->'bodySha256','^[a-f0-9]{64}$',64)
    and p->>'bodyKey'='v1/'||p_owner::text||'/'||p_agent::text
      ||'/outbox/'||(p->>'outboxId')
$$;
revoke all on function atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

commit;
