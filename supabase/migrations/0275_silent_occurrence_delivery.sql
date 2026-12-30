-- 0275: atum.agent-home/1.8 occurrence-only silent delivery.
--
-- A useful routine run may finish without posting a Matrix event. It remains an
-- answered run for funding and history; `delivery` changes only publication.
-- The old commit form is unchanged and still requires an outbox. The new strict
-- form requires occurrenceId + outcome answered + delivery silent and forbids
-- outbox. Completion, optional home advance, disposition persistence and queue
-- settlement remain one transaction, with no recoverable outbox row.
--
-- 0274 belongs to in-flight PR #646 (feat/morning-brief-v3), so this independent
-- lane uses the next free main-sequence number. The 0290 hotfix maximum remains.
-- Rollback: supabase/rollbacks/0275_silent_occurrence_delivery.down.sql. It
-- refuses once any occurrence has completed silently because an older platform
-- cannot faithfully represent or recover that no-outbox completion. Ordinary
-- 'delivered' dispositions are replay bookkeeping and are dropped with the columns.
-- A silent commit also ends its matrix_invocations claim window (expires_at) so the
-- 0224/0235/0238/0243 activity checks do not count the unpublished completion as busy.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_controller_agent(uuid,text,uuid,jsonb)'))) is distinct from '1f9ef269a0a3c69d9775afe69db7f906'
  then raise exception '0275 refused: atum.cloud_controller_agent is not the reviewed 0257 body'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)'))) is distinct from '4469cfc2f4c063bbd407e61bae3d0577'
  then raise exception '0275 refused: cloud_occurrence_json is not the reviewed 0239 body'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.matrix_agent_routine_runs(uuid,uuid,uuid)'))) is distinct from 'b914c307cef432d96bef6643bbc06ce3'
  then raise exception '0275 refused: matrix_agent_routine_runs is not the reviewed 0230 body'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_occurrence_complete(uuid,uuid,text,integer)'))) is distinct from '41b50febfb2db75210a2d767238d6b4d'
  then raise exception '0275 refused: cloud_occurrence_complete is not the reviewed 0238 body'; end if;
  if exists(select 1 from pg_attribute where attrelid='atum_private.cloud_occurrences'::regclass
      and attname in ('delivery_disposition','delivery_queue_seq','delivery_home_generation') and not attisdropped)
  then raise exception '0275 refused: occurrence delivery columns already exist'; end if;
end $guard$;

alter table atum_private.cloud_occurrences
  add column delivery_disposition text,
  add column delivery_queue_seq bigint,
  add column delivery_home_generation bigint,
  add constraint cloud_occurrences_delivery_disposition_check
    check (delivery_disposition in ('delivered','silent')),
  add constraint cloud_occurrences_delivery_queue_seq_check
    check (delivery_queue_seq>=1),
  add constraint cloud_occurrences_delivery_home_generation_check
    check (delivery_home_generation between 0 and 9007199254740991),
  add constraint cloud_occurrences_delivery_record_check check (
    (delivery_disposition is null and delivery_queue_seq is null and delivery_home_generation is null)
    or (delivery_disposition is not null and delivery_queue_seq is not null and delivery_home_generation is not null
      and state='completed'
      and (delivery_disposition<>'silent' or (outcome='answered' and published_event is null)))
  );

-- The controller and owner projections distinguish silent completion from the
-- older "completed but not published yet" state.
create or replace function atum_private.cloud_occurrence_json(o atum_private.cloud_occurrences) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_strip_nulls(jsonb_build_object('occurrenceId',o.id,'state',o.state,'scheduleId',o.schedule_id,
    'occurrenceAt',o.occurrence_at_ms,'agentPrincipal',o.agent,'executorId',o.executor,'roomId',o.room,
    'expiresAt',floor(extract(epoch from o.expires_at)*1000),'skipReason',o.skip_reason,'transactionId',o.transaction_id,
    'publishedEvent',o.published_event,'outcome',o.outcome,'deliveryDisposition',o.delivery_disposition,
    'resume',case when o.requeues>0 then jsonb_build_object('attempt',o.requeues,'effect',o.resume_effect,'tools',to_jsonb(o.resume_tools)) end))
$fn$;

create or replace function atum.matrix_agent_routine_runs(p_owner uuid,p_assistant uuid,p_routine uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; r atum_private.agent_routines; runs jsonb;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  select * into r from atum_private.agent_routines
    where owner=p_owner and assistant=a.id and id=p_routine;
  if not found then raise exception 'matrix_not_found'; end if;
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'occurrenceId',o.id,'scheduledAt',o.occurrence_at_ms,'state',o.state,'outcome',o.outcome,
    'skipReason',o.skip_reason,'publishedEvent',o.published_event,
    'deliveryDisposition',o.delivery_disposition)) order by o.occurrence_at_ms desc),'[]'::jsonb)
    into runs from (select * from atum_private.cloud_occurrences
      where agent=a.principal and schedule_id=atum_private.agent_routine_schedule_id(p_routine)
      order by occurrence_at_ms desc limit 20) o;
  return jsonb_build_object('profile','atum.agent-routine-runs/1','routineId',p_routine,'runs',runs);
end $fn$;

-- Preserve 0257's complete reviewed body and replace only the 1.8 commit seams.
do $replace$
declare
  v_body text;
  v_expected text;
  v_installed text;
  v_old text;
  v_new text;
begin
  select prosrc into v_body from pg_proc where oid=to_regprocedure(
    'atum.cloud_controller_agent(uuid,text,uuid,jsonb)');

  v_old := $old$    when 'commit' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','outcome','usage','expectedGeneration','outbox',
        case when p_input ? 'occurrenceId' then 'occurrenceId' else 'invocationId' end],array['home'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_uuid(coalesce(p_input->'invocationId',p_input->'occurrenceId'))
      and p_input->>'outcome' in ('answered','stopped','failed','uncertain')
      and atum_private.json_keys_exact(p_input->'usage',array['computeSeconds']) and atum_private.json_int(p_input->'usage'->'computeSeconds',0,86400) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null
      and jsonb_typeof(p_input->'outbox')='object' and (not p_input ? 'home' or jsonb_typeof(p_input->'home')='object')$old$;
  v_new := $new$    when 'commit' then case when p_input->>'delivery'='silent' then
        atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','occurrenceId','outcome','usage',
          'expectedGeneration','delivery'],array['home'])
        and p_input->>'outcome'='answered' and atum_private.json_uuid(p_input->'occurrenceId')
      else
        not p_input ? 'delivery'
        and atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','outcome','usage','expectedGeneration','outbox',
          case when p_input ? 'occurrenceId' then 'occurrenceId' else 'invocationId' end],array['home'])
        and atum_private.json_uuid(coalesce(p_input->'invocationId',p_input->'occurrenceId'))
        and p_input->>'outcome' in ('answered','stopped','failed','uncertain')
        and jsonb_typeof(p_input->'outbox')='object'
      end
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_keys_exact(p_input->'usage',array['computeSeconds']) and atum_private.json_int(p_input->'usage'->'computeSeconds',0,86400) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null
      and (not p_input ? 'home' or jsonb_typeof(p_input->'home')='object')$new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 refused: commit request validator changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $old$  if (op='commit' and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))$old$;
  v_new := $new$  if (op='commit' and p_input->>'delivery' is distinct from 'silent'
      and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))$new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 refused: commit outbox validator changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $replay_old$  -- 4. Idempotent repeats of a terminal commit or abandon return what was recorded.
  if op in ('commit','abandon') then$replay_old$;
  v_new := $replay_new$  -- 4. Idempotent repeats of a terminal commit or abandon return what was recorded.
  -- 0275 stores the result on an occurrence because a silent commit deliberately has no outbox row.
  -- Recording delivered too makes a delivered/silent replay mismatch an explicit conflict.
  if op='commit' and p_input ? 'occurrenceId' then
    select * into o from atum_private.cloud_occurrences
      where agent=e.agent and id=(p_input->>'occurrenceId')::uuid;
    if found and o.delivery_disposition is not null then
      if o.delivery_disposition is distinct from coalesce(p_input->>'delivery','delivered')
        or o.delivery_queue_seq is distinct from (p_input->>'seq')::bigint
      then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
      if o.delivery_disposition='silent' then
        return jsonb_build_object('transactionId',o.transaction_id,'homeGeneration',o.delivery_home_generation);
      end if;
    end if;
  end if;
  if op in ('commit','abandon') then$replay_new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 refused: terminal replay seam changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $completion_old$      v_tx:=(r->>'transactionId')::uuid;$completion_old$;
  v_new := $completion_new$      -- A silent answer is refused after the owner's Stop, as is any outcome other than answered;
      -- the item stays dispatched for the controller's ordinary stop/uncertain handling.
      if p_input->>'delivery'='silent' and (r->>'outcome' is distinct from 'answered'
        or exists(select 1 from atum.matrix_invocations mi where mi.fence=q.occurrence_id and mi.agent=e.agent
          and (exists(select 1 from atum_private.cloud_invocation_stops s where s.invocation=mi.fence)
            or exists(select 1 from atum_private.cloud_turn_stops s where s.owner=e.owner and s.agent=e.agent
              and s.room=mi.room and s.event=mi.event)))) then
        raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
      end if;
      v_tx:=(r->>'transactionId')::uuid;$completion_new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 refused: occurrence completion seam changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $settlement_old$  insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,occurrence_id,kind,status_code,body_sha256,
      body_key,transaction_id,home_generation,lease_generation,room_id,event_id,state,created_at)
    values((p_input->'outbox'->>'outboxId')::uuid,e.owner,e.agent,q.seq,case when q.source<>'occurrence' then q.invocation_id end,q.occurrence_id,
      p_input->'outbox'->>'kind',p_input->'outbox'->>'statusCode',p_input->'outbox'->>'bodySha256',p_input->'outbox'->>'bodyKey',v_tx,v_home,v_gen,
      v_room,v_event,'committed',v_now);
  update atum_private.cloud_agent_queue set state=case when q.dispatched then 'done' else 'dropped' end,$settlement_old$;
  v_new := $settlement_new$  if p_input->>'delivery' is distinct from 'silent' then
    insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,occurrence_id,kind,status_code,body_sha256,
        body_key,transaction_id,home_generation,lease_generation,room_id,event_id,state,created_at)
      values((p_input->'outbox'->>'outboxId')::uuid,e.owner,e.agent,q.seq,case when q.source<>'occurrence' then q.invocation_id end,q.occurrence_id,
        p_input->'outbox'->>'kind',p_input->'outbox'->>'statusCode',p_input->'outbox'->>'bodySha256',p_input->'outbox'->>'bodyKey',v_tx,v_home,v_gen,
        v_room,v_event,'committed',v_now);
  end if;
  if op='commit' and q.source='occurrence' then
    update atum_private.cloud_occurrences set
        delivery_disposition=case when p_input->>'delivery'='silent' then 'silent' else 'delivered' end,
        delivery_queue_seq=q.seq,delivery_home_generation=v_home,updated_at=v_now
      where agent=e.agent and id=q.occurrence_id;
    -- A silent completion publishes nothing, so its invocation row would read as an unpublished
    -- completion (busy) until its claim window ends. End the window with the commit.
    if p_input->>'delivery'='silent' then
      update atum.matrix_invocations set expires_at=least(expires_at,v_now) where fence=q.occurrence_id and agent=e.agent;
    end if;
  end if;
  update atum_private.cloud_agent_queue set state=case when q.dispatched then 'done' else 'dropped' end,$settlement_new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 refused: outbox and queue settlement seam changed after review';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_expected:=md5(v_body);
  execute format($sql$create or replace function atum.cloud_controller_agent(
      p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
    returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L$sql$,v_body);
  select prosrc into v_installed from pg_proc where oid=to_regprocedure(
    'atum.cloud_controller_agent(uuid,text,uuid,jsonb)');
  if v_installed is distinct from v_body or md5(v_installed) is distinct from v_expected then
    raise exception '0275 failed: atum.cloud_controller_agent did not install as transformed';
  end if;
end $replace$;

revoke all on function atum_private.cloud_occurrence_json(atum_private.cloud_occurrences),
  atum.matrix_agent_routine_runs(uuid,uuid,uuid) from public,anon,authenticated,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_agent(uuid,text,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.matrix_agent_routine_runs(uuid,uuid,uuid),
  atum.cloud_controller_agent(uuid,text,uuid,jsonb) to service_role;

commit;
