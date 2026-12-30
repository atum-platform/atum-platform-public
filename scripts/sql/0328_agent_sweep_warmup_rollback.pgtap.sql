-- Run only after 0328_agent_sweep_warmup.down.sql. Proves the rollback restores the exact
-- 0316 sweep entry points and removes every warm-up and release surface.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(to_regprocedure('atum_private.agent_sweep_release_valid_v11(jsonb)') is null
    and to_regprocedure('atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)') is null
    and to_regprocedure('atum_private.agent_sweep_cloud_release_v11(uuid,text,uuid,jsonb)') is null,
  'rollback removes every release helper');
select ok(not exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='agent_sweep_state' and column_name like 'warmup\_%' escape '\'),
  'rollback removes every warm-up state column');
select ok(not exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='agent_sweep_policy' and column_name like 'warmup\_%' escape '\'),
  'rollback removes every warm-up policy column');
select ok(not exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='cloud_occurrences'
      and (column_name like 'sweep\_release\_%' escape '\' or column_name like 'sweep\_warmup\_%' escape '\'
        or column_name='sweep_protocol_profile')),
  'rollback removes the warm-up and release occurrence columns');
select ok((select version=1 and definition_digest='54cc890372a044d51000e37a30b66f2fc3a6bd7b18900268bcfea36749be67aa'
    from atum_private.agent_sweep_policy where singleton),
  'rollback restores the frozen v1 policy version and digest');
select ok(pg_get_constraintdef((select oid from pg_constraint where conrelid='atum_private.cloud_occurrences'::regclass
      and conname='cloud_occurrences_kind_check')) not like '%warmup_nudge%'
    and pg_get_constraintdef((select oid from pg_constraint where conrelid='atum_private.cloud_occurrences'::regclass
      and conname='cloud_occurrences_skip_reason_check')) not like '%released%',
  'rollback restores the 0316 occurrence kind and skip-reason bounds');
select ok(pg_get_constraintdef((select oid from pg_constraint where conrelid='atum_private.cloud_occurrences'::regclass
      and conname='cloud_occurrences_sweep_policy_version_check')) like '%= 1%'
    and pg_get_constraintdef((select oid from pg_constraint where conrelid='atum_private.agent_sweep_state'::regclass
      and conname='agent_sweep_state_checks_held_check')) like '%12%',
  'rollback restores the 0316 policy and daily source bounds');
select ok(not exists(select 1 from pg_trigger where tgname in (
      'assistant_sweep_warmup_lifecycle','assistant_sweep_00_warmup_retire',
      'owner_time_zone_sweep_warmup_reschedule','agent_sweep_occurrence_profile',
      'hold_native_warmup_publication','cloud_warmup_publication_receipt',
      'native_warmup_publication_receipt','agent_sweep_warmup_setting_change'))
    and to_regprocedure('atum_private.cloud_controller_agent_sweep_pre_0328(uuid,text,uuid,jsonb)') is null
    and to_regprocedure('atum_private.matrix_agent_sweep_executor_pre_0328(uuid,uuid,jsonb,text,boolean)') is null,
  'rollback removes warm-up triggers and predecessor wrappers');
select ok(to_regprocedure('atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb)') is not null
    and to_regprocedure('atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean)') is not null
    and atum_private.agent_sweep_settle_valid(jsonb_build_object('profile','atum.agent-sweep/1.1'))=false,
  'rollback restores the 0316 entry points and refuses the 1.1 settle profile');

select * from finish();
rollback;
