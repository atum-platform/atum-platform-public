-- Roll back 0275 only while no occurrence has completed silently. A silent
-- completion has no outbox row, so the predecessor cannot faithfully represent
-- its terminal state and rollback must refuse. The 'delivered' disposition that
-- every ordinary occurrence commit records is replay bookkeeping only (the old
-- path replays through the outbox), so it is dropped with the columns.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_controller_agent(uuid,text,uuid,jsonb)'))) is distinct from '0a8a3deb81552dafbf78d6af1fe576f5'
  then raise exception '0275 rollback refused: agent authority changed after review'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)'))) is distinct from 'c2a05061bd638a9d484aea9dd805940a'
  then raise exception '0275 rollback refused: occurrence projection changed after review'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.matrix_agent_routine_runs(uuid,uuid,uuid)'))) is distinct from 'ff9a8f619e72f7ce1c39bde16958056c'
  then raise exception '0275 rollback refused: routine-run projection changed after review'; end if;
  if exists(select 1 from atum_private.cloud_occurrences where delivery_disposition='silent')
  then raise exception '0275 rollback refused: silent completions have been recorded'; end if;
end $guard$;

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

  v_old := $old$    when 'commit' then case when p_input->>'delivery'='silent' then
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
      and (not p_input ? 'home' or jsonb_typeof(p_input->'home')='object')$old$;
  v_new := $new$    when 'commit' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','outcome','usage','expectedGeneration','outbox',
        case when p_input ? 'occurrenceId' then 'occurrenceId' else 'invocationId' end],array['home'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_uuid(coalesce(p_input->'invocationId',p_input->'occurrenceId'))
      and p_input->>'outcome' in ('answered','stopped','failed','uncertain')
      and atum_private.json_keys_exact(p_input->'usage',array['computeSeconds']) and atum_private.json_int(p_input->'usage'->'computeSeconds',0,86400) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null
      and jsonb_typeof(p_input->'outbox')='object' and (not p_input ? 'home' or jsonb_typeof(p_input->'home')='object')$new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 rollback refused: commit request validator changed';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $old$  if (op='commit' and p_input->>'delivery' is distinct from 'silent'
      and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))$old$;
  v_new := $new$  if (op='commit' and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))$new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 rollback refused: commit outbox validator changed';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $replay_old$  -- 4. Idempotent repeats of a terminal commit or abandon return what was recorded.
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
  if op in ('commit','abandon') then$replay_old$;
  v_new := $replay_new$  -- 4. Idempotent repeats of a terminal commit or abandon return what was recorded.
  if op in ('commit','abandon') then$replay_new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 rollback refused: terminal replay seam changed';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $completion_old$      -- A silent answer is refused after the owner's Stop, as is any outcome other than answered;
      -- the item stays dispatched for the controller's ordinary stop/uncertain handling.
      if p_input->>'delivery'='silent' and (r->>'outcome' is distinct from 'answered'
        or exists(select 1 from atum.matrix_invocations mi where mi.fence=q.occurrence_id and mi.agent=e.agent
          and (exists(select 1 from atum_private.cloud_invocation_stops s where s.invocation=mi.fence)
            or exists(select 1 from atum_private.cloud_turn_stops s where s.owner=e.owner and s.agent=e.agent
              and s.room=mi.room and s.event=mi.event)))) then
        raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
      end if;
      v_tx:=(r->>'transactionId')::uuid;$completion_old$;
  v_new := $completion_new$      v_tx:=(r->>'transactionId')::uuid;$completion_new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 rollback refused: occurrence completion seam changed';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_old := $settlement_old$  if p_input->>'delivery' is distinct from 'silent' then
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
  update atum_private.cloud_agent_queue set state=case when q.dispatched then 'done' else 'dropped' end,$settlement_old$;
  v_new := $settlement_new$  insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,occurrence_id,kind,status_code,body_sha256,
      body_key,transaction_id,home_generation,lease_generation,room_id,event_id,state,created_at)
    values((p_input->'outbox'->>'outboxId')::uuid,e.owner,e.agent,q.seq,case when q.source<>'occurrence' then q.invocation_id end,q.occurrence_id,
      p_input->'outbox'->>'kind',p_input->'outbox'->>'statusCode',p_input->'outbox'->>'bodySha256',p_input->'outbox'->>'bodyKey',v_tx,v_home,v_gen,
      v_room,v_event,'committed',v_now);
  update atum_private.cloud_agent_queue set state=case when q.dispatched then 'done' else 'dropped' end,$settlement_new$;
  if (length(v_body)-length(replace(v_body,v_old,'')))/length(v_old)<>1 then
    raise exception '0275 rollback refused: outbox and queue settlement seam changed';
  end if;
  v_body:=replace(v_body,v_old,v_new);

  v_expected:=md5(v_body);
  execute format($sql$create or replace function atum.cloud_controller_agent(
      p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
    returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L$sql$,v_body);
  select prosrc into v_installed from pg_proc where oid=to_regprocedure(
    'atum.cloud_controller_agent(uuid,text,uuid,jsonb)');
  if v_installed is distinct from v_body or md5(v_installed) is distinct from v_expected then
    raise exception '0275 rollback failed: agent authority did not restore';
  end if;
end $replace$;

create or replace function atum_private.cloud_occurrence_json(o atum_private.cloud_occurrences) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_strip_nulls(jsonb_build_object('occurrenceId',o.id,'state',o.state,'scheduleId',o.schedule_id,
    'occurrenceAt',o.occurrence_at_ms,'agentPrincipal',o.agent,'executorId',o.executor,'roomId',o.room,
    'expiresAt',floor(extract(epoch from o.expires_at)*1000),'skipReason',o.skip_reason,'transactionId',o.transaction_id,
    'publishedEvent',o.published_event,'outcome',o.outcome,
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
    'skipReason',o.skip_reason,'publishedEvent',o.published_event)) order by o.occurrence_at_ms desc),'[]'::jsonb)
    into runs from (select * from atum_private.cloud_occurrences
      where agent=a.principal and schedule_id=atum_private.agent_routine_schedule_id(p_routine)
      order by occurrence_at_ms desc limit 20) o;
  return jsonb_build_object('profile','atum.agent-routine-runs/1','routineId',p_routine,'runs',runs);
end $fn$;

alter table atum_private.cloud_occurrences
  drop constraint cloud_occurrences_delivery_record_check,
  drop constraint cloud_occurrences_delivery_home_generation_check,
  drop constraint cloud_occurrences_delivery_queue_seq_check,
  drop constraint cloud_occurrences_delivery_disposition_check,
  drop column delivery_home_generation,
  drop column delivery_queue_seq,
  drop column delivery_disposition;

revoke all on function atum_private.cloud_occurrence_json(atum_private.cloud_occurrences),
  atum.matrix_agent_routine_runs(uuid,uuid,uuid) from public,anon,authenticated,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_agent(uuid,text,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.matrix_agent_routine_runs(uuid,uuid,uuid),
  atum.cloud_controller_agent(uuid,text,uuid,jsonb) to service_role;

commit;
