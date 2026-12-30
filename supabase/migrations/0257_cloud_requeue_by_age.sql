-- 0257: effect-none cloud requeues are bounded by age, not the old count of two.
--
-- Contract first: atum.agent-home/1.6 (spec/agent-home/v1.6). Migration 0239 allowed at most two
-- requeues for every run. That is still the safety fence for read_only and side_effect_possible,
-- because such a run spent model work or may have made an external change. A run reported as none
-- did not leave the controller and is safe to retry until the controller's own age window expires:
-- 30 minutes for matrix/follow-up chat, 5 minutes for a routine occurrence.
--
-- 0239 deliberately restarts cloud_agent_queue.enqueued_at after each requeue because watchdog and
-- health checks measure the current queue wait. The original age therefore comes from the oldest
-- cloud_requeues.enqueued_at for the item, falling back to the queue row before its first requeue.
-- The attempt envelope widens to 100, matching the controller parser. Its increasing retry delays
-- make the age windows the operative bound (about 32 chat attempts and 7 routine attempts), not 100.
--
-- The Mac invocation route from 0237 still enforces two in its own function. Its shared storage
-- constraint widens only because cloud message invocations use the same columns.
--
-- Rollback: supabase/rollbacks/0257_cloud_requeue_by_age.down.sql. It refuses after any item has
-- used attempt 3+, because restoring the 0239 constraints would make those retained facts invalid.
begin;
set local lock_timeout = '10s';

do $guard$
declare
  v_count integer;
  v_name text;
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)')))
      is distinct from '11c503fd027e00e6c46ec175050bd41f'
  then raise exception '0257 refused: atum.cloud_controller_agent is not the reviewed 0239 body'; end if;

  -- 0239's rollback retains cloud_requeues as an audit table. PostgreSQL therefore gives a later
  -- reapplication's otherwise-identical live CHECK a numeric suffix. Match the exact reviewed
  -- preimage on each intended live table, reject missing or duplicate matches, then restore the
  -- canonical live name without touching the retained audit table or any unrelated constraint.
  select count(*),min(conname::text) into v_count,v_name from pg_constraint
    where conrelid='atum.matrix_invocations'::regclass and contype='c' and convalidated and not connoinherit
      and pg_get_constraintdef(oid)='CHECK (((requeues >= 0) AND (requeues <= 2)))';
  if v_count<>1 then raise exception '0257 refused: expected exactly one reviewed matrix_invocations requeue constraint, found %',v_count; end if;
  if v_name<>'matrix_invocations_requeues_check' then
    if exists(select 1 from pg_constraint where conrelid='atum.matrix_invocations'::regclass and conname='matrix_invocations_requeues_check')
    then raise exception '0257 refused: canonical matrix_invocations requeue constraint has different semantics'; end if;
    execute format('alter table atum.matrix_invocations rename constraint %I to matrix_invocations_requeues_check',v_name);
  end if;

  select count(*),min(conname::text) into v_count,v_name from pg_constraint
    where conrelid='atum_private.cloud_agent_queue'::regclass and contype='c' and convalidated and not connoinherit
      and pg_get_constraintdef(oid)='CHECK (((requeues >= 0) AND (requeues <= 2)))';
  if v_count<>1 then raise exception '0257 refused: expected exactly one reviewed cloud_agent_queue requeue constraint, found %',v_count; end if;
  if v_name<>'cloud_agent_queue_requeues_check' then
    if exists(select 1 from pg_constraint where conrelid='atum_private.cloud_agent_queue'::regclass and conname='cloud_agent_queue_requeues_check')
    then raise exception '0257 refused: canonical cloud_agent_queue requeue constraint has different semantics'; end if;
    execute format('alter table atum_private.cloud_agent_queue rename constraint %I to cloud_agent_queue_requeues_check',v_name);
  end if;

  select count(*),min(conname::text) into v_count,v_name from pg_constraint
    where conrelid='atum_private.cloud_occurrences'::regclass and contype='c' and convalidated and not connoinherit
      and pg_get_constraintdef(oid)='CHECK (((requeues >= 0) AND (requeues <= 2)))';
  if v_count<>1 then raise exception '0257 refused: expected exactly one reviewed cloud_occurrences requeue constraint, found %',v_count; end if;
  if v_name<>'cloud_occurrences_requeues_check' then
    if exists(select 1 from pg_constraint where conrelid='atum_private.cloud_occurrences'::regclass and conname='cloud_occurrences_requeues_check')
    then raise exception '0257 refused: canonical cloud_occurrences requeue constraint has different semantics'; end if;
    execute format('alter table atum_private.cloud_occurrences rename constraint %I to cloud_occurrences_requeues_check',v_name);
  end if;

  select count(*),min(conname::text) into v_count,v_name from pg_constraint
    where conrelid='atum_private.cloud_requeues'::regclass and contype='c' and convalidated and not connoinherit
      and pg_get_constraintdef(oid)='CHECK (((attempt >= 1) AND (attempt <= 2)))';
  if v_count<>1 then raise exception '0257 refused: expected exactly one reviewed cloud_requeues attempt constraint, found %',v_count; end if;
  if v_name<>'cloud_requeues_attempt_check' then
    if exists(select 1 from pg_constraint where conrelid='atum_private.cloud_requeues'::regclass and conname='cloud_requeues_attempt_check')
    then raise exception '0257 refused: canonical cloud_requeues attempt constraint has different semantics'; end if;
    execute format('alter table atum_private.cloud_requeues rename constraint %I to cloud_requeues_attempt_check',v_name);
  end if;
end $guard$;

-- This is the wire envelope, not the retry policy. The supported controller's delay schedule cannot
-- reach 100 inside either age window.
alter table atum.matrix_invocations
  drop constraint matrix_invocations_requeues_check,
  add constraint matrix_invocations_requeues_check check (requeues between 0 and 100);
alter table atum_private.cloud_agent_queue
  drop constraint cloud_agent_queue_requeues_check,
  add constraint cloud_agent_queue_requeues_check check (requeues between 0 and 100);
alter table atum_private.cloud_occurrences
  drop constraint cloud_occurrences_requeues_check,
  add constraint cloud_occurrences_requeues_check check (requeues between 0 and 100);
alter table atum_private.cloud_requeues
  drop constraint cloud_requeues_attempt_check,
  add constraint cloud_requeues_attempt_check check (attempt between 1 and 100);

-- Replace only the three count guards in 0239's reviewed body. Keeping the complete predecessor
-- body as the input makes every unrelated authority, settlement, stop and idempotency rule byte-for-
-- byte identical. Each replacement is required exactly once, and the installed prosrc must equal
-- the transformed bytes.
do $replace$
declare
  v_body text;
  v_expected text;
  v_installed text;
  v_old text;
  v_new text;
begin
  select prosrc into v_body from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)');

  v_old := $old$    -- 0239. Any term of this agent may put back an item (a stale one is the main use), but only a dispatched one, only for the
    -- invocation or occurrence the item names, at most twice, and never after the owner's Stop.$old$;
  v_new := $new$    -- 0257. Any term of this agent may put back an item (a stale one is the main use), but only a dispatched one and only for
    -- the invocation or occurrence it names. Effect-none retries use the original queue age (30 minutes for chat/follow-up, 5 minutes
    -- for occurrences); effectful retries keep 0239's count of two. The owner's Stop remains final.$new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0257 refused: cloud_controller_agent requeue comment changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $old$    if not q.dispatched or v_target is distinct from coalesce(q.invocation_id,q.occurrence_id)::text
      or (q.source='occurrence') <> (p_input ? 'occurrenceId') or q.requeues>=2 then$old$;
  v_new := $new$    if not q.dispatched or v_target is distinct from coalesce(q.invocation_id,q.occurrence_id)::text
      or (q.source='occurrence') <> (p_input ? 'occurrenceId') or q.requeues>=100
      or (p_input->>'effect'<>'none' and q.requeues>=2)
      or (p_input->>'effect'='none' and v_now > coalesce(
        (select min(x.enqueued_at) from atum_private.cloud_requeues x where x.agent=e.agent and x.queue_seq=q.seq),q.enqueued_at)
        + case when q.source='occurrence' then interval '5 minutes' else interval '30 minutes' end) then$new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0257 refused: cloud_controller_agent queue guard changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $old$      if not found or o.state<>'dispatched' or o.requeues>=2 then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;$old$;
  v_new := $new$      if not found or o.state<>'dispatched' or o.requeues>=100
        or (p_input->>'effect'<>'none' and o.requeues>=2)
      then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;$new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0257 refused: cloud_controller_agent occurrence guard changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $old$    if i.state not in ('dispatched','completed') or i.requeues>=2 or i.published_event is not null$old$;
  v_new := $new$    if i.state not in ('dispatched','completed') or i.requeues>=100
      or (p_input->>'effect'<>'none' and i.requeues>=2) or i.published_event is not null$new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0257 refused: cloud_controller_agent invocation guard changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_expected:=md5(v_body);
  execute format($sql$create or replace function atum.cloud_controller_agent(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
    returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L$sql$,v_body);
  select prosrc into v_installed from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)');
  if v_installed is distinct from v_body or md5(v_installed) is distinct from v_expected then
    raise exception '0257 failed: atum.cloud_controller_agent did not install as transformed';
  end if;
end $replace$;

-- CREATE OR REPLACE preserves the existing owner and ACL. Reassert the public boundary explicitly.
revoke all on function atum.cloud_controller_agent(uuid,text,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.cloud_controller_agent(uuid,text,uuid,jsonb) to service_role;

commit;
