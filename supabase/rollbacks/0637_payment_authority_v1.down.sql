-- Guarded rollback for 0637_payment_authority_v1.sql.
--
-- Acquires ACCESS EXCLUSIVE locks on agent_runtime_hosts, agent_managed_selections, and
-- payment_authority_policy first (matching commit/arm lock order so a concurrent commit
-- and rollback can never both succeed). Refuses if any host has committed the v1 profile,
-- if the cleanup policy is armed, or if any affirmation row exists.
--
-- Login order on down: revoke the new grants / re-render both login scripts at the prior
-- revision, then run this rollback. Restores exact pre-0637 md5(prosrc) bodies and triggers.
begin;
set local lock_timeout = '5s';

do $guard$
declare
  v_committed bigint;
  v_armed boolean;
  v_rows bigint;
begin
  lock table atum_private.agent_runtime_hosts in access exclusive mode;
  if to_regclass('atum_private.agent_managed_selections') is not null then
    lock table atum_private.agent_managed_selections in access exclusive mode;
  end if;
  if to_regclass('atum_private.payment_authority_policy') is not null then
    lock table atum_private.payment_authority_policy in access exclusive mode;
  end if;

  if exists (
    select 1 from information_schema.columns
    where table_schema = 'atum_private'
      and table_name = 'agent_runtime_hosts'
      and column_name = 'payment_authority_profile'
  ) then
    execute 'select count(*) from atum_private.agent_runtime_hosts where payment_authority_profile is not null'
      into v_committed;
    if v_committed > 0 then
      raise exception '0637 rollback refused: % committed host(s) present', v_committed;
    end if;
  end if;

  if to_regclass('atum_private.payment_authority_policy') is not null then
    execute 'select coalesce(bool_or(cleanup_armed), false) from atum_private.payment_authority_policy'
      into v_armed;
    if v_armed then
      raise exception '0637 rollback refused: payment_authority_policy is armed';
    end if;
  end if;

  if to_regclass('atum_private.agent_managed_selections') is not null then
    execute 'select count(*) from atum_private.agent_managed_selections'
      into v_rows;
    if v_rows > 0 then
      raise exception '0637 rollback refused: % affirmation row(s) exist', v_rows;
    end if;
  end if;
end $guard$;

-- Restore pre-0637 patched writer bodies by exact reverse marker replace.
do $unpatch$
declare
  v_def text;
  v_target text;
  v_replacement text;
  v_hits integer;
  v_restored text;
begin
  -- Restore atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb).
  select pg_catalog.pg_get_functiondef(
    'atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb)'::regprocedure
  ) into v_def;
  v_replacement := $m$    insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
      values(p_owner,p_agent,1,candidate.alias,v_effort,mp.policy_digest)
      on conflict(owner,agent) do update set revision=atum_private.matrix_model_choices.revision+1,
        model=excluded.model,effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();$m$;
  v_target := v_replacement || E'\n' ||
    $m$    perform atum_private.agent_managed_selection_affirm(p_owner,p_agent,candidate.alias,v_effort,v_request,'owner_choice');$m$;
  v_hits := (length(v_def) - length(replace(v_def, v_target, ''))) / length(v_target);
  if v_hits = 1 then
    execute replace(v_def, v_target, v_replacement);
  elsif (select md5(prosrc) from pg_catalog.pg_proc
      where oid = to_regprocedure('atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb)'))
      is distinct from 'c3e0743f2475b10f0bb2dbcaeb6f8d0e' then
    raise exception '0637 rollback failed: destination writer unexpected body';
  end if;

  -- Restore atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb).
  select pg_catalog.pg_get_functiondef(
    'atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb)'::regprocedure
  ) into v_def;

  v_replacement := $m$  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;$m$;
  v_target := $m$  if not atum_private.cloud_owner_serial(p_owner) then
    raise exception 'agent_home_denied' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.model-choice:'||p_agent::text,0));$m$
    || E'\n' || v_replacement;
  v_hits := (length(v_def) - length(replace(v_def, v_target, ''))) / length(v_target);
  if v_hits = 1 then
    v_restored := replace(v_def, v_target, v_replacement);
    v_replacement := $m$    v_revision:=atum_private.agent_home_apply_choice(p_owner,p_agent,v_choice);$m$;
    v_target := v_replacement || E'\n' ||
      $m$    if p.location_kind='cloud' and v_choice->>'source'='atum' then
      perform atum_private.agent_managed_selection_affirm(p_owner,p_agent,v_choice->>'model',v_choice->>'effort',v_request,'home_choice');
    end if;$m$;
    v_hits := (length(v_restored) - length(replace(v_restored, v_target, ''))) / length(v_target);
    if v_hits <> 1 then
      raise exception '0637 rollback failed: direct home affirm marker count %', v_hits;
    end if;
    execute replace(v_restored, v_target, v_replacement);
  elsif (select md5(prosrc) from pg_catalog.pg_proc
      where oid = to_regprocedure('atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb)'))
      is distinct from '7218710c6383a0da0a1abf7057729a7a' then
    raise exception '0637 rollback failed: direct home writer unexpected body';
  end if;
end $unpatch$;

-- Restore the two clearing triggers without WHEN clauses (pre-0637 behavior).
drop trigger if exists matrix_subscription_choice_clear on atum_private.matrix_model_choices;
create trigger matrix_subscription_choice_clear after insert or update
  on atum_private.matrix_model_choices
  for each row execute function atum_private.matrix_subscription_choice_clear();

drop trigger if exists matrix_atum_choice_clear_chatgpt on atum_private.matrix_model_choices;
create trigger matrix_atum_choice_clear_chatgpt after insert or update
  on atum_private.matrix_model_choices
  for each row execute function atum_private.matrix_atum_choice_clear_chatgpt();

-- Drop withdraw triggers and all 0637 functions, column, and tables.
drop trigger if exists agent_managed_selection_withdraw_subscription
  on atum_private.matrix_subscription_model_choices;
drop trigger if exists agent_managed_selection_withdraw_chatgpt
  on atum_private.matrix_chatgpt_model_choices;
drop trigger if exists agent_managed_selection_withdraw_choice_update
  on atum_private.matrix_model_choices;
drop trigger if exists agent_managed_selection_withdraw_choice_delete
  on atum_private.matrix_model_choices;

drop function if exists atum.payment_authority_arm();
drop function if exists atum.host_payment_authority_floor(uuid);
drop function if exists atum.host_payment_authority_commit(uuid, uuid, text);
drop function if exists atum.host_key_release(uuid, uuid, text, uuid, uuid, bigint, text, text);
drop function if exists atum.host_payment_authority(uuid, uuid, text, uuid, uuid, bigint);
drop function if exists atum.agent_managed_selection_withdraw(uuid, uuid, jsonb);
drop function if exists atum_private.host_payment_authority_core(uuid, uuid, text, uuid, uuid, bigint);
drop function if exists atum_private.agent_managed_selection_withdraw_choice();
drop function if exists atum_private.agent_managed_selection_withdraw_route();
drop function if exists atum_private.agent_managed_selection_affirm(uuid, uuid, text, text, uuid, text);

alter table atum_private.agent_runtime_hosts
  drop column if exists payment_authority_profile;
drop table if exists atum_private.agent_managed_selections;
drop table if exists atum_private.payment_authority_policy;

-- Verify exact pre-0637 md5(prosrc) restoration for all six guarded functions.
do $verify$
declare
  predecessor record;
  actual_md5 text;
begin
  for predecessor in select * from (values
    ('atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb)', 'c3e0743f2475b10f0bb2dbcaeb6f8d0e'),
    ('atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb)', '7218710c6383a0da0a1abf7057729a7a'),
    ('atum.matrix_model_choice_write(uuid,uuid,jsonb)', '83a2a5b00f0078d38fbcad9e4bfd6276'),
    ('atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint)', '45ab0b9e75766de5d0acb21e0a4ca5b3'),
    ('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)', '6dfa6690e00ff6b608ed66b6f101a3a6'),
    ('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)', '6391527ffab8711296e075354a7b9eb9')
  ) expected(signature, body_hash) loop
    select md5(prosrc) into actual_md5
    from pg_catalog.pg_proc
    where oid = to_regprocedure(predecessor.signature);
    if actual_md5 is distinct from predecessor.body_hash then
      raise exception '0637 rollback verification failed: % (expected %, got %)',
        predecessor.signature, predecessor.body_hash, actual_md5;
    end if;
  end loop;
end $verify$;

commit;
