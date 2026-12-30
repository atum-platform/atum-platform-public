-- Roll back 0257 to the exact 0239 count-of-two behavior. This is safe only before any third-or-later
-- attempt has been retained; otherwise the old table constraints could not represent current state.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum.matrix_invocations where requeues>2)
    or exists(select 1 from atum_private.cloud_agent_queue where requeues>2)
    or exists(select 1 from atum_private.cloud_occurrences where requeues>2)
    or exists(select 1 from atum_private.cloud_requeues where attempt>2)
  then raise exception 'unsafe_0257_rollback: attempt 3 or later exists'; end if;
end $guard$;

do $replace$
declare
  v_body text;
  v_installed text;
  v_old text;
  v_new text;
begin
  select prosrc into v_body from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)');

  v_new := $new$    -- 0257. Any term of this agent may put back an item (a stale one is the main use), but only a dispatched one and only for
    -- the invocation or occurrence it names. Effect-none retries use the original queue age (30 minutes for chat/follow-up, 5 minutes
    -- for occurrences); effectful retries keep 0239's count of two. The owner's Stop remains final.$new$;
  v_old := $old$    -- 0239. Any term of this agent may put back an item (a stale one is the main use), but only a dispatched one, only for the
    -- invocation or occurrence the item names, at most twice, and never after the owner's Stop.$old$;
  if (length(v_body)-length(replace(v_body,v_new,'')))/length(v_new)<>1 then
    raise exception 'unsafe_0257_rollback: requeue comment is not the 0257 body';
  end if;
  v_body:=replace(v_body,v_new,v_old);

  v_new := $new$    if not q.dispatched or v_target is distinct from coalesce(q.invocation_id,q.occurrence_id)::text
      or (q.source='occurrence') <> (p_input ? 'occurrenceId') or q.requeues>=100
      or (p_input->>'effect'<>'none' and q.requeues>=2)
      or (p_input->>'effect'='none' and v_now > coalesce(
        (select min(x.enqueued_at) from atum_private.cloud_requeues x where x.agent=e.agent and x.queue_seq=q.seq),q.enqueued_at)
        + case when q.source='occurrence' then interval '5 minutes' else interval '30 minutes' end) then$new$;
  v_old := $old$    if not q.dispatched or v_target is distinct from coalesce(q.invocation_id,q.occurrence_id)::text
      or (q.source='occurrence') <> (p_input ? 'occurrenceId') or q.requeues>=2 then$old$;
  if (length(v_body)-length(replace(v_body,v_new,'')))/length(v_new)<>1 then
    raise exception 'unsafe_0257_rollback: queue guard is not the 0257 body';
  end if;
  v_body:=replace(v_body,v_new,v_old);

  v_new := $new$      if not found or o.state<>'dispatched' or o.requeues>=100
        or (p_input->>'effect'<>'none' and o.requeues>=2)
      then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;$new$;
  v_old := $old$      if not found or o.state<>'dispatched' or o.requeues>=2 then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;$old$;
  if (length(v_body)-length(replace(v_body,v_new,'')))/length(v_new)<>1 then
    raise exception 'unsafe_0257_rollback: occurrence guard is not the 0257 body';
  end if;
  v_body:=replace(v_body,v_new,v_old);

  v_new := $new$    if i.state not in ('dispatched','completed') or i.requeues>=100
      or (p_input->>'effect'<>'none' and i.requeues>=2) or i.published_event is not null$new$;
  v_old := $old$    if i.state not in ('dispatched','completed') or i.requeues>=2 or i.published_event is not null$old$;
  if (length(v_body)-length(replace(v_body,v_new,'')))/length(v_new)<>1 then
    raise exception 'unsafe_0257_rollback: invocation guard is not the 0257 body';
  end if;
  v_body:=replace(v_body,v_new,v_old);

  if md5(v_body)<>'11c503fd027e00e6c46ec175050bd41f' then
    raise exception 'unsafe_0257_rollback: reverse transform did not produce the reviewed 0239 body';
  end if;
  execute format($sql$create or replace function atum.cloud_controller_agent(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
    returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L$sql$,v_body);
  select prosrc into v_installed from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)');
  if md5(v_installed) is distinct from '11c503fd027e00e6c46ec175050bd41f' then
    raise exception 'unsafe_0257_rollback: atum.cloud_controller_agent was not restored';
  end if;
end $replace$;

alter table atum.matrix_invocations
  drop constraint matrix_invocations_requeues_check,
  add constraint matrix_invocations_requeues_check check (requeues between 0 and 2);
alter table atum_private.cloud_agent_queue
  drop constraint cloud_agent_queue_requeues_check,
  add constraint cloud_agent_queue_requeues_check check (requeues between 0 and 2);
alter table atum_private.cloud_occurrences
  drop constraint cloud_occurrences_requeues_check,
  add constraint cloud_occurrences_requeues_check check (requeues between 0 and 2);
alter table atum_private.cloud_requeues
  drop constraint cloud_requeues_attempt_check,
  add constraint cloud_requeues_attempt_check check (attempt between 1 and 2);

revoke all on function atum.cloud_controller_agent(uuid,text,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.cloud_controller_agent(uuid,text,uuid,jsonb) to service_role;

commit;
