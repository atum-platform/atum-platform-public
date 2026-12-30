-- Rollback of 0239 (cloud requeue). Restores the six replaced bodies byte for byte (production's md5 on 2026-10-17 once 0236-0238 are
-- applied), drops the counters and the credit helper, and keeps the log as an audit table (atum_private.cloud_requeues_0239_audit_<stamp>).
-- A repeat is a no-op. Rolling back brings back what the verifier found in the first version: the occurrences route can again complete an
-- occurrence's later run (the refusal needs the counter this rollback drops), a requeue no longer exists to credit anything, and 0238's
-- settlement again charges an undelivered turn whose end arrives after the reservation's deadline (the credit is dropped with the helper;
-- what it already gave back stays in the ledger, which is append-only). It also removes the lease the invocations route's `complete` needs
-- for a put-back message (the Muse review's blocker); with no requeue left to put a message back, no message has a second run to protect.
--
-- Refuses (unsafe_0239_rollback) when:
--   * a message that was put back in the queue still awaits its next dispatch (its next admission would reuse the settled reservation's
--     key), i.e. a queue item with requeues>0 that is queued, waiting for a device, or taken and not yet dispatched, or a requeued
--     occurrence that is claimed again;
--   * one of the six bodies is neither the reviewed 0239 body nor the one it replaced (somebody changed it since).
-- Order: this rollback goes BEFORE the rollback of 0238 and 0237 (their bodies are what it restores).
begin;
set local lock_timeout = '10s';

do $guard$
declare v_new integer:=0; v_old integer:=0; v_h text;
begin
  v_h:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)')));
  if v_h='026d6643888c58f7dd35e91b76aed672' then v_new:=v_new+1; elsif v_h='6062677acd9b2ded83cd1b5f1196b85f' then v_old:=v_old+1;
  else raise exception 'unsafe_0239_rollback: atum_private.cloud_admission_settle_outcome is neither the 0239 body nor the one it replaced'; end if;
  v_h:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)')));
  if v_h='11c503fd027e00e6c46ec175050bd41f' then v_new:=v_new+1; elsif v_h='a48df2b8124246050a5af098fc9a9aea' then v_old:=v_old+1;
  else raise exception 'unsafe_0239_rollback: atum.cloud_controller_agent is neither the 0239 body nor the one it replaced'; end if;
  v_h:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation_pre_0224(uuid,jsonb)')));
  if v_h='bde041b2c260695521671d5c927b162c' then v_new:=v_new+1; elsif v_h='1943420434d37931ef12e5dcd995f5a3' then v_old:=v_old+1;
  else raise exception 'unsafe_0239_rollback: atum.cloud_controller_invocation_pre_0224 is neither the 0239 body nor the one it replaced'; end if;
  v_h:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)')));
  if v_h='bdfab451ddae693c6879fb870a854506' then v_new:=v_new+1; elsif v_h='239281e5d108422354d6aacee9a62085' then v_old:=v_old+1;
  else raise exception 'unsafe_0239_rollback: atum_private.cloud_controller_occurrence_pre_0226 is neither the 0239 body nor the one it replaced'; end if;
  v_h:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)')));
  if v_h='4469cfc2f4c063bbd407e61bae3d0577' then v_new:=v_new+1; elsif v_h='48b741f74bf4551dfb0f553cd7f171c3' then v_old:=v_old+1;
  else raise exception 'unsafe_0239_rollback: atum_private.cloud_occurrence_json is neither the 0239 body nor the one it replaced'; end if;
  v_h:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)')));
  if v_h='846173ac456215c86cba356b2997bfcc' then v_new:=v_new+1; elsif v_h='579d836a1042cb6d4fd70b73e8fd42bb' then v_old:=v_old+1;
  else raise exception 'unsafe_0239_rollback: atum.cloud_controller_invocation_result is neither the 0239 body nor the one it replaced'; end if;
  if v_old=6 and to_regclass('atum_private.cloud_requeues') is null then
    raise notice '0239 rollback: nothing to undo';
  elsif v_new+v_old<>6 then
    raise exception 'unsafe_0239_rollback: the bodies are in mixed states';
  end if;
  if to_regclass('atum_private.cloud_requeues') is not null then
    if exists(select 1 from atum_private.cloud_agent_queue q where q.requeues>0
        and (q.state in ('queued','waiting_device') or (q.state='taken' and not q.dispatched)))
      or exists(select 1 from atum_private.cloud_occurrences o where o.requeues>0 and o.state='claimed')
    then raise exception 'unsafe_0239_rollback: a requeued message awaits its next dispatch'; end if;
  end if;
end $guard$;

-- atum_private.cloud_admission_settle_outcome (0238)
create or replace function atum_private.cloud_admission_settle_outcome(p_reservation uuid, p_key text, p_receipts jsonb,
  p_compute_seconds integer, p_outcome text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $fn$
declare v_res atum.cloud_admission_reservations;
  v_fp text; v_received jsonb; v_expected jsonb; v_charge bigint; v_expired_result jsonb; v_closed jsonb;
begin
  if p_reservation is null or p_key is null or length(p_key) not between 1 and 200 or p_receipts is null
    or jsonb_typeof(p_receipts) <> 'array' or p_compute_seconds is null or p_compute_seconds < 0
    or p_outcome is null or p_outcome not in ('answered', 'stopped', 'failed', 'uncertain') then perform atum_private.cloud_fail('cloud_invalid'); end if;
  perform pg_advisory_xact_lock(hashtextextended('cloud_settle:' || p_reservation::text || ':' || p_key, 0));
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_res.state = 'open' and v_res.expires_at <= clock_timestamp() then
    perform atum_private.cloud_admission_expire_one(p_reservation);
    select settlement_result into v_expired_result from atum.cloud_admission_reservations where id = p_reservation;
    return v_expired_result;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey', request_key, 'chargedMicroProtons',
      coalesce(charged_micro_protons, ceiling_micro_protons)) order by request_key), '[]'::jsonb)
    into v_expected from atum.cloud_admission_model_calls where reservation = p_reservation;
  select coalesce(jsonb_agg(case
      when receipt->'chargedMicroProtons' = 'null'::jsonb and call_row.request_key is not null
        then jsonb_set(receipt, '{chargedMicroProtons}', to_jsonb(call_row.ceiling_micro_protons), false)
      else receipt end order by ordinal), '[]'::jsonb)
    into v_received
    from jsonb_array_elements(p_receipts) with ordinality as supplied(receipt, ordinal)
    left join atum.cloud_admission_model_calls call_row
      on call_row.reservation = p_reservation and call_row.request_key = receipt->>'requestKey';
  if v_res.state <> 'settled' and p_compute_seconds > v_res.compute_seconds then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_received <> v_expected then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
  v_fp := ledger._fingerprint(jsonb_build_array(v_received, p_compute_seconds, p_outcome));
  if v_res.state = 'settled' then
    if v_res.settlement_key <> p_key
      or (v_res.settled_outcome is not null and (v_res.settled_outcome <> p_outcome or v_res.settlement_fingerprint <> v_fp))
      or (v_res.settled_outcome is null
        and v_res.settlement_fingerprint <> ledger._fingerprint(jsonb_build_array(v_received, p_compute_seconds)))
    then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_res.settlement_result;
  end if;
  if atum_private.cloud_outcome_undelivered(p_outcome) and not atum_private.cloud_answer_published(p_reservation) then
    -- Released: nothing is charged, and the call rows are not touched.
    v_closed := atum_private.cloud_admission_close(v_res, p_key, v_fp, 0, 0);
  else
    -- Charged: an unbilled call is accounted at its ceiling, and its row is marked so.
    update atum.cloud_admission_model_calls set charged_micro_protons = ceiling_micro_protons
      where reservation = p_reservation and charged_micro_protons is null;
    select coalesce(sum(charged_micro_protons), 0) into v_charge from atum.cloud_admission_model_calls where reservation = p_reservation;
    v_closed := atum_private.cloud_admission_close(v_res, p_key, v_fp, v_charge, p_compute_seconds);
  end if;
  update atum.cloud_admission_reservations set settled_outcome = p_outcome where id = p_reservation;
  return v_closed;
end $fn$;

-- atum.cloud_controller_agent (0182)
create or replace function atum.cloud_controller_agent(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare op text:=p_input->>'operation'; e atum_private.cloud_enrollments; a atum.matrix_agents; l atum_private.matrix_executor_leases;
  q atum_private.cloud_agent_queue; h atum_private.cloud_agent_home; ob atum_private.cloud_agent_outbox; i atum.matrix_invocations;
  o atum_private.cloud_occurrences; v_gen bigint; v_hash text; v_now timestamptz:=clock_timestamp(); v_ok boolean; v_origin jsonb:=p_input->'origin';
  v_seqs jsonb; v_stale jsonb; v_stale_items jsonb; r jsonb; v_tx uuid; v_home bigint; v_outcome text; v_compute integer; v_room text; v_event text; v_detail text;
begin
  -- 1. The exact shape of each operation (spec/agent-home/v1 messages).
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or op is null
    or p_input->>'executorId' is distinct from p_executor::text then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_ok:=case op
    when 'enqueue' then case p_input->>'source'
      when 'matrix' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','roomId','eventId','requestHash','hashVersion','senderDevice','origin'])
        and atum_private.json_text(p_input->'senderDevice','^[!-~]+$',255)
      when 'followup' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','roomId','eventId','requestHash','hashVersion',
          'parentInvocationId','waitDeviceServiceId','origin'],array['senderDevice'])
        and atum_private.json_uuid(p_input->'parentInvocationId') and atum_private.json_uuid(p_input->'waitDeviceServiceId')
        and (not p_input ? 'senderDevice' or atum_private.json_text(p_input->'senderDevice','^[!-~]+$',255))
      when 'occurrence' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','occurrenceId','origin'],array['roomId'])
        and atum_private.json_uuid(p_input->'occurrenceId') and v_origin->>'kind'='schedule'
        and (not p_input ? 'roomId' or atum_private.json_text(p_input->'roomId','^![!-~]+$',1024))
      else false end
      and (p_input->>'source'='occurrence' or (atum_private.json_text(p_input->'roomId','^![!-~]+$',1024)
        and atum_private.json_text(p_input->'eventId','^\$[!-~]+$',1024) and atum_private.json_text(p_input->'requestHash','^[a-f0-9]{64}$',64)
        and atum_private.json_int(p_input->'hashVersion',2,2) is not null))
      and atum_private.cloud_agent_origin_valid(v_origin)
    when 'receipt' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','originReceiptEvent'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_text(p_input->'originReceiptEvent','^\$[!-~]+$',1024)
    when 'wake' then atum_private.json_keys_exact(p_input,array['executorId','operation','deviceServiceId']) and atum_private.json_uuid(p_input->'deviceServiceId')
    when 'take' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken']) and atum_private.json_uuid(p_input->'leaseToken')
    when 'dispatched' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','invocationId'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken') and atum_private.json_uuid(p_input->'invocationId')
    when 'release' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
    when 'commit' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','outcome','usage','expectedGeneration','outbox',
        case when p_input ? 'occurrenceId' then 'occurrenceId' else 'invocationId' end],array['home'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_uuid(coalesce(p_input->'invocationId',p_input->'occurrenceId'))
      and p_input->>'outcome' in ('answered','stopped','failed','uncertain')
      and atum_private.json_keys_exact(p_input->'usage',array['computeSeconds']) and atum_private.json_int(p_input->'usage'->'computeSeconds',0,86400) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null
      and jsonb_typeof(p_input->'outbox')='object' and (not p_input ? 'home' or jsonb_typeof(p_input->'home')='object')
    when 'learn' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','leaseGeneration','expectedGeneration','home'])
      and atum_private.json_uuid(p_input->'leaseToken') and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null and jsonb_typeof(p_input->'home')='object'
    when 'abandon' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','reason','outbox'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and p_input->>'reason' in ('stale','unfunded','trial_expired','unverified_origin','unsupported','failed') and jsonb_typeof(p_input->'outbox')='object'
    when 'outbox' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken']) and atum_private.json_uuid(p_input->'leaseToken')
    when 'published' then atum_private.json_keys_exact(p_input,array['executorId','operation','outboxId','publishedEvent'])
      and atum_private.json_uuid(p_input->'outboxId') and atum_private.json_text(p_input->'publishedEvent','^\$[!-~]+$',1024)
    when 'home' then atum_private.json_keys_exact(p_input,array['executorId','operation'])
    else false end;
  if v_ok is not true then raise exception 'matrix_invalid' using detail='invalid'; end if;

  -- 2. The controller, then the owner serial before any row lock, then the trusted enrollment.
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into a from atum.matrix_agents where principal=e.agent and owner=e.owner and app_id is null;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if (op='commit' and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))
    or (op='abandon' and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))
    or (op='commit' and p_input ? 'home' and not atum_private.cloud_agent_home_ref_valid(p_input->'home',e.owner,e.agent,(p_input->>'expectedGeneration')::bigint+1))
    or (op='learn' and not atum_private.cloud_agent_home_ref_valid(p_input->'home',e.owner,e.agent,(p_input->>'expectedGeneration')::bigint+1))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;

  -- 3. Operations that need no lease.
  if op='home' then
    select * into h from atum_private.cloud_agent_home where agent_principal=e.agent;
    return atum_private.cloud_agent_home_json(h);
  end if;
  if op='published' then
    select * into ob from atum_private.cloud_agent_outbox where outbox_id=(p_input->>'outboxId')::uuid and agent_principal=e.agent for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if ob.state='published' then
      if ob.published_event<>p_input->>'publishedEvent' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
      return '{"ok":true}'::jsonb;
    end if;
    update atum_private.cloud_agent_outbox set state='published',published_event=p_input->>'publishedEvent',published_at=v_now where outbox_id=ob.outbox_id;
    -- The ledger's own record of the turn's publication, as the invocation `published` makes it.
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent'
      where fence=coalesce(ob.invocation_id,ob.occurrence_id) and agent=e.agent and state='completed' and published_event is null;
    update atum_private.cloud_occurrences set published_event=p_input->>'publishedEvent',updated_at=v_now
      where id=ob.occurrence_id and agent=e.agent and state='completed' and published_event is null;
    return '{"ok":true}'::jsonb;
  end if;
  if op='receipt' then
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=(p_input->>'seq')::bigint for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if q.origin_kind<>'device' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    if q.origin_receipt_event is not null and q.origin_receipt_event<>p_input->>'originReceiptEvent' then
      raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
    end if;
    update atum_private.cloud_agent_queue set origin_receipt_event=p_input->>'originReceiptEvent' where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op in ('enqueue','wake') then
    -- Only an agent that answers in the cloud has a cloud queue (0179).
    if a.answering_mode<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
    if op='wake' then
      if not exists(select 1 from atum_private.device_services d where d.device_service_id=(p_input->>'deviceServiceId')::uuid and d.owner_principal=e.owner)
        then raise exception 'matrix_not_found'; end if;
      with woken as (update atum_private.cloud_agent_queue set state='queued'
          where agent_principal=e.agent and state='waiting_device' and wait_device_service=(p_input->>'deviceServiceId')::uuid returning seq)
        select coalesce(jsonb_agg(seq order by seq),'[]'::jsonb) into v_seqs from woken;
      return jsonb_build_object('woken',v_seqs);
    end if;
    -- An idempotent repeat returns the item it made; a different request under its key is invalid.
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and source=p_input->>'source' and case p_input->>'source'
      when 'matrix' then room_id=p_input->>'roomId' and event_id=p_input->>'eventId'
      when 'occurrence' then occurrence_id=(p_input->>'occurrenceId')::uuid
      else parent_invocation=(p_input->>'parentInvocationId')::uuid and wait_device_service=(p_input->>'waitDeviceServiceId')::uuid end;
    if found then
      if q.request_hash is distinct from p_input->>'requestHash' or (q.source='followup' and (q.room_id<>p_input->>'roomId' or q.event_id<>p_input->>'eventId'))
        then raise exception 'matrix_invalid' using detail='invalid'; end if;
      return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',true);
    end if;
    if (select count(*) from atum_private.cloud_agent_queue where agent_principal=e.agent and state in ('queued','waiting_device','taken'))>=100
      or (select count(*) from atum_private.cloud_agent_queue where owner_principal=e.owner and state in ('queued','waiting_device','taken'))>=200
    then raise exception 'matrix_conflict' using errcode='PT409',detail='queue_full'; end if;
    -- A device origin names one of this owner's registered device services (0180).
    if v_origin->>'kind'='device' and not exists(select 1 from atum_private.device_services d
        where d.device_service_id=(v_origin->>'deviceServiceId')::uuid and d.owner_principal=e.owner)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    if p_input->>'source'='occurrence' then
      select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid;
      if not found then raise exception 'matrix_invalid' using detail='invalid'; end if;
      if o.state not in ('claimed','dispatched') then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
      if p_input ? 'roomId' and p_input->>'roomId'<>o.room then raise exception 'matrix_invalid' using detail='invalid'; end if;
    elsif p_input->>'source'='followup' then
      if not exists(select 1 from atum_private.device_services d where d.device_service_id=(p_input->>'waitDeviceServiceId')::uuid
          and d.owner_principal=e.owner and d.state='active')
        or not exists(select 1 from atum.matrix_invocations x where x.fence=(p_input->>'parentInvocationId')::uuid and x.agent=e.agent and x.owner=e.owner)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    end if;
    insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,occurrence_id,parent_invocation,wait_device_service,
        request_hash,origin_kind,origin_device_service,origin_assertion_hash,sender_device,state)
      values(e.owner,e.agent,p_input->>'source',coalesce(p_input->>'roomId',o.room),p_input->>'eventId',(p_input->>'occurrenceId')::uuid,
        (p_input->>'parentInvocationId')::uuid,(p_input->>'waitDeviceServiceId')::uuid,p_input->>'requestHash',v_origin->>'kind',
        (v_origin->>'deviceServiceId')::uuid,v_origin->>'assertionHash',p_input->>'senderDevice',
        case when p_input->>'source'='followup' then 'waiting_device' else 'queued' end)
      returning * into q;
    return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',false);
  end if;

  -- 4. Idempotent repeats of a terminal commit or abandon return what was recorded.
  if op in ('commit','abandon') then
    select ob2.* into ob from atum_private.cloud_agent_outbox ob2 where ob2.outbox_id=(p_input->'outbox'->>'outboxId')::uuid;
    if found then
      if ob.agent_principal<>e.agent or ob.queue_seq is distinct from (p_input->>'seq')::bigint then
        raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
      end if;
      select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=ob.queue_seq;
      if op='commit' then return jsonb_build_object('transactionId',ob.transaction_id,'homeGeneration',ob.home_generation); end if;
      return jsonb_build_object('transactionId',ob.transaction_id,'state',q.state,'outcome',case when q.state='done' then 'uncertain' end);
    end if;
  end if;

  -- 5. The writer fence: the current lease term, and for writes its generation.
  select * into l from atum_private.matrix_executor_leases where agent=e.agent for share;
  select g.generation into v_gen from atum_private.cloud_lease_generations g where g.agent=e.agent;
  if l.executor is distinct from e.executor or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now
    or (op in ('commit','learn','abandon') and v_gen is distinct from (p_input->>'leaseGeneration')::bigint)
  then raise exception 'matrix_denied' using detail='stale_term'; end if;
  v_hash:=atum_private.lease_token_hash(p_input->>'leaseToken');

  if op='outbox' then
    select coalesce(jsonb_agg(jsonb_build_object('outboxId',x.outbox_id,'kind',x.kind,'statusCode',x.status_code,'bodySha256',x.body_sha256,'bodyKey',x.body_key,
        'transactionId',x.transaction_id,'queueSeq',x.queue_seq,'invocationId',x.invocation_id,'occurrenceId',x.occurrence_id,'roomId',x.room_id,
        'eventId',x.event_id,'createdAt',floor(extract(epoch from x.created_at)*1000)) order by x.created_at,x.outbox_id),'[]'::jsonb) into r
      from (select * from atum_private.cloud_agent_outbox where agent_principal=e.agent and state='committed' order by created_at,outbox_id limit 100) x;
    return jsonb_build_object('rows',r);
  end if;
  if op='learn' then
    select * into h from atum_private.cloud_agent_home where agent_principal=e.agent for update;
    if coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation'; end if;
    return jsonb_build_object('homeGeneration',atum_private.cloud_agent_home_write(e.owner,e.agent,p_input->'home',v_gen,null));
  end if;
  if op='take' then
    if a.answering_mode<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
    -- Both lists come from the same ordered rows. Keep old consumers' seq list while
    -- giving 1.1 consumers the identities needed to publish and abandon every stale turn.
    select coalesce(jsonb_agg(seq order by seq),'[]'::jsonb),
      coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('seq',seq,'source',source,
        'takenLeaseGeneration',taken_lease_generation,'dispatched',dispatched,'roomId',room_id,'eventId',event_id,
        'occurrenceId',occurrence_id,'parentInvocationId',parent_invocation,'waitDeviceServiceId',wait_device_service,
        'invocationId',invocation_id)) order by seq),'[]'::jsonb)
      into v_stale,v_stale_items from (select * from atum_private.cloud_agent_queue
        where agent_principal=e.agent and state='taken' and (taken_lease_generation<>v_gen or taken_lease_token_hash<>v_hash)
        order by seq limit 100) s;
    -- One turn at a time per agent (S1): the current term's taken item comes back first.
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and state='taken'
      and taken_lease_generation=v_gen and taken_lease_token_hash=v_hash order by seq limit 1 for update;
    if not found then
      select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and state='queued' order by seq limit 1 for update;
      if found then
        update atum_private.cloud_agent_queue set state='taken',taken_lease_generation=v_gen,taken_lease_token_hash=v_hash,taken_at=v_now
          where agent_principal=e.agent and seq=q.seq returning * into q;
      end if;
    end if;
    return jsonb_build_object('item',case when q.seq is null then null else atum_private.cloud_agent_item_json(q) end,'stale',v_stale,'staleItems',v_stale_items);
  end if;

  -- 6. Operations on one item.
  select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=(p_input->>'seq')::bigint for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if q.state in ('queued','waiting_device') then raise exception 'matrix_conflict' using errcode='PT409',detail='not_taken'; end if;
  if q.state<>'taken' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
  if op in ('dispatched','release','commit') and (q.taken_lease_generation<>v_gen or q.taken_lease_token_hash<>v_hash) then
    raise exception 'matrix_denied' using detail='stale_term';
  end if;
  if op='dispatched' then
    if q.dispatched then
      if q.invocation_id<>(p_input->>'invocationId')::uuid then raise exception 'matrix_conflict' using errcode='PT409',detail='already_dispatched'; end if;
      return '{"ok":true}'::jsonb;
    end if;
    select * into i from atum.matrix_invocations x where x.fence=(p_input->>'invocationId')::uuid and x.agent=e.agent and x.owner=e.owner
      and x.state in ('dispatched','completed');
    if not found or (q.source='matrix' and (i.room<>q.room_id or i.event<>q.event_id))
      or (q.source='occurrence' and i.fence<>q.occurrence_id) then raise exception 'matrix_invalid' using detail='invalid'; end if;
    update atum_private.cloud_agent_queue set dispatched=true,invocation_id=i.fence where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op='release' then
    if q.dispatched then raise exception 'matrix_conflict' using errcode='PT409',detail='already_dispatched'; end if;
    update atum_private.cloud_agent_queue set state='queued',taken_lease_generation=null,taken_lease_token_hash=null,taken_at=null
      where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op='commit' then
    -- A turn that was never dispatched has no reservation to complete: abandon it instead.
    if not q.dispatched then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    if (q.source='occurrence') <> (p_input ? 'occurrenceId')
      or coalesce(p_input->>'invocationId',p_input->>'occurrenceId')<>coalesce(q.invocation_id,q.occurrence_id)::text
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
    v_outcome:=p_input->>'outcome'; v_compute:=(p_input->'usage'->>'computeSeconds')::integer;
  else
    v_outcome:='uncertain'; v_compute:=0;
  end if;
  select * into h from atum_private.cloud_agent_home where agent_principal=e.agent for update;
  if op='commit' and coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then
    raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation';
  end if;
  if q.dispatched then
    if q.source='occurrence' then select room into v_room from atum_private.cloud_occurrences where id=q.occurrence_id;
    else v_room:=q.room_id; v_event:=q.event_id; end if;
    -- The invocation ledger's own completion, in this transaction: funding settles and the
    -- transaction_id is minted where every other completion mints it.
    begin
      if q.source='occurrence' then
        r:=atum_private.cloud_occurrence_complete(e.agent,q.occurrence_id,v_outcome,v_compute);
      else
        select * into i from atum.matrix_invocations x where x.fence=q.invocation_id and x.agent=e.agent;
        r:=atum.cloud_controller_invocation(p_controller,jsonb_build_object('operation','complete','executorId',e.executor,'protocol',3,
          'admission','automatic','leaseToken',p_input->>'leaseToken','roomId',i.room,'eventId',i.event,'requestHash',i.request_hash,
          'senderDevice',i.sender_device,'invocationId',i.fence,'outcome',v_outcome,'usage',jsonb_build_object('computeSeconds',v_compute)));
      end if;
      v_tx:=(r->>'transactionId')::uuid;
    exception when raise_exception then
      -- An abandon still reaches the owner when the ledger refuses the completion because
      -- access ended mid-turn: the reservation then expires on its own (0158) and the
      -- invocation lapses with its claim. A commit, or any other refusal, stays an error.
      get stacked diagnostics v_detail=pg_exception_detail;
      if op<>'abandon' or coalesce(v_detail,'') not in ('entitlement_required','trial_expired','trial_not_accepted','paid_lapsed','no_offer','consent_required')
        then raise; end if;
      v_tx:=gen_random_uuid();
    end;
    if v_tx is null then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  else
    v_tx:=gen_random_uuid(); v_room:=q.room_id; v_event:=q.event_id;
  end if;
  v_home:=case when op='commit' and p_input ? 'home'
    then atum_private.cloud_agent_home_write(e.owner,e.agent,p_input->'home',v_gen,q.invocation_id) else coalesce(h.generation,0) end;
  insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,occurrence_id,kind,status_code,body_sha256,
      body_key,transaction_id,home_generation,lease_generation,room_id,event_id,state,created_at)
    values((p_input->'outbox'->>'outboxId')::uuid,e.owner,e.agent,q.seq,case when q.source<>'occurrence' then q.invocation_id end,q.occurrence_id,
      p_input->'outbox'->>'kind',p_input->'outbox'->>'statusCode',p_input->'outbox'->>'bodySha256',p_input->'outbox'->>'bodyKey',v_tx,v_home,v_gen,
      v_room,v_event,'committed',v_now);
  update atum_private.cloud_agent_queue set state=case when q.dispatched then 'done' else 'dropped' end,
      terminal_reason=case when op='commit' then v_outcome else p_input->>'reason' end
    where agent_principal=e.agent and seq=q.seq;
  if op='commit' then return jsonb_build_object('transactionId',v_tx,'homeGeneration',v_home); end if;
  return jsonb_build_object('transactionId',v_tx,'state',case when q.dispatched then 'done' else 'dropped' end,
    'outcome',case when q.dispatched then 'uncertain' end);
end $fn$;

-- atum.cloud_controller_invocation_pre_0224 (0222, as 0238 left it)
create or replace function atum.cloud_controller_invocation_pre_0224(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare e atum_private.cloud_enrollments; r jsonb; b jsonb; raw bytea; token text; token_digest text; key text; subject jsonb;
  grant_expiry timestamptz; access jsonb; policy atum_private.cloud_dispatch_policy; receipts jsonb; v_reservation uuid; v_invocation uuid;
  effective_input jsonb:=p_input; existing_task jsonb;
  task_call boolean:=p_input ? 'task'; capability text; v_outcome text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('claim','dispatch','complete','published')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','executorId','roomId','eventId','requestHash','senderDevice','protocol','admission','leaseToken','invocationId','publishedEvent','outcome','usage','task'))
  then raise exception 'matrix_invalid'; end if;
  if p_input->>'operation'='complete' and (p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or jsonb_typeof(p_input->'usage')<>'object' or coalesce((p_input->'usage'->>'computeSeconds')::integer,-1)<0
      or exists(select 1 from jsonb_object_keys(p_input->'usage') k where k<>'computeSeconds')) then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- Agent Home commits a previously dispatched item by invocation id and does not
  -- duplicate the task envelope. Recover it only from that exact durable row; new
  -- claims and dispatches must still present the authenticated Matrix binding.
  if not task_call and p_input->>'operation' in ('complete','published') then
    select i.task_binding into existing_task from atum.matrix_invocations i
      where i.owner=e.owner and i.agent=e.agent and i.room=p_input->>'roomId'
        and i.event=p_input->>'eventId' and i.fence=(p_input->>'invocationId')::uuid;
    if existing_task is not null then
      effective_input:=p_input||jsonb_build_object('task',existing_task);
      task_call:=true;
    end if;
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if p_input->>'operation' in ('claim','dispatch') and exists(select 1 from atum_private.cloud_turn_stops s
    where s.owner=e.owner and s.agent=e.agent and s.room=p_input->>'roomId' and s.event=p_input->>'eventId') then
    raise exception 'matrix_denied' using detail='stopped'; end if;
  if p_input->>'operation'='dispatch' then
    select * into policy from atum_private.cloud_dispatch_policy where singleton and active for share;
    if not found then raise exception 'matrix_denied' using detail='capacity_unavailable'; end if;
  end if;
  if task_call then
    r:=atum_private.matrix_agent_task_invocation(e.owner,(effective_input-'protocol'-'outcome'-'usage')||jsonb_build_object('protocol',2),true);
    capability:='agent-task';
  else
    r:=atum_private.matrix_invocation_selected(e.owner,(p_input-'protocol'-'outcome'-'usage')||jsonb_build_object('protocol',2),true);
    capability:='cloud-hermes-turn';
  end if;
  if r ? '_cloudError' then return r; end if;
  if p_input->>'operation'='complete' then
    v_invocation:=(r->>'invocationId')::uuid;
    select g.reservation into v_reservation from atum_private.cloud_model_grants g where g.invocation=v_invocation for update;
    if v_reservation is null then raise exception 'matrix_denied' using detail='reservation_missing'; end if;
    select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
      into receipts from atum.cloud_admission_model_calls where reservation=v_reservation;
    -- 0238 (R3 billing): a turn that ends without a delivered answer releases its reservation instead of charging it.
    perform atum_private.cloud_admission_settle_outcome(v_reservation,'complete:'||v_invocation::text,receipts,(p_input->'usage'->>'computeSeconds')::integer,p_input->>'outcome');
    insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
      values(v_invocation,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer)
      on conflict(invocation) do nothing;
    -- Answer with the outcome that was recorded (a repeat with another outcome never gets here: the settlement
    -- refuses it), not with what this call said.
    select o.outcome into v_outcome from atum_private.cloud_invocation_outcomes o where o.invocation=v_invocation;
    return (r-'capability') || jsonb_build_object('capability',capability,'outcome',v_outcome);
  end if;
  if p_input->>'operation'<>'dispatch' then return (r-'capability') || jsonb_build_object('capability',capability); end if;
  subject:=case when task_call then jsonb_build_object('kind','agent-task','taskId',effective_input->'task'->>'task_id')
    else jsonb_build_object('kind','turn','roomId',p_input->>'roomId','eventId',p_input->>'eventId') end;
  key:=case when task_call then 'agent-task:'||(effective_input->'task'->>'task_id')||':'||e.agent::text
    else 'turn:'||(p_input->>'roomId')||':'||(p_input->>'eventId')||':'||e.agent::text end;
  b:=atum.cloud_admission_reserve(e.owner,e.agent,subject,key,policy.model_ceiling_micro_protons,policy.compute_seconds);
  if b->>'state'<>'reserved' then raise exception 'matrix_denied' using detail=coalesce(b->>'reason','budget_exhausted'); end if;
  raw:=extensions.gen_random_bytes(32);
  token:=replace(translate(encode(raw,'base64'),'+/','-_'),'=','');
  token_digest:=encode(extensions.digest(token,'sha256'),'hex');
  grant_expiry:=to_timestamp((r->>'expiresAt')::bigint/1000.0);
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
    values(token_digest,e.owner,e.agent,e.id,e.executor,e.controller,(r->>'invocationId')::uuid,(b->>'reservationId')::uuid,(p_input->>'leaseToken')::uuid,
      policy.aliases,(b->>'ceilingMicroProtons')::bigint,b->>'funding',grant_expiry);
  return (r-'capability') || jsonb_build_object('capability',capability,
    'grants',jsonb_build_object('model',jsonb_build_object('token',token,'expiresAt',(r->>'expiresAt')::bigint,'aliases',policy.aliases,
      'ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,'funding',b->>'funding')),
    'budget',jsonb_build_object('reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,
      'computeSeconds',(b->>'computeSeconds')::integer,'firstAdmission',(b->>'firstAdmission')::boolean));
end $fn$;

-- atum_private.cloud_controller_occurrence_pre_0226 (0215)
create or replace function atum_private.cloud_controller_occurrence_pre_0226(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare op text:=p_input->>'operation'; e atum_private.cloud_enrollments; x atum.matrix_executors; o atum_private.cloud_occurrences;
  l atum_private.matrix_executor_leases; access jsonb; policy atum_private.cloud_dispatch_policy; b jsonb; raw bytea; token text;
  v_now timestamptz:=clock_timestamp(); v_at bigint; v_window integer; v_skip text; v_expiry timestamptz; v_keys text[];
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or op is null
    or op not in ('claim','dispatch','complete','published') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_keys:=case op when 'claim' then array['operation','executorId','protocol','leaseToken','scheduleId','occurrenceAt','definitionDigest','catchupWindowMs','roomId']
    when 'dispatch' then array['operation','executorId','protocol','leaseToken','occurrenceId']
    when 'complete' then array['operation','executorId','protocol','occurrenceId','outcome','usage']
    else array['operation','executorId','protocol','occurrenceId','publishedEvent'] end;
  if (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from (select array_agg(k order by k) from unnest(v_keys) k)
    or p_input->'protocol' is distinct from '3'::jsonb or p_input->>'executorId' is distinct from p_executor::text
    or (op in ('claim','dispatch') and coalesce(p_input->>'leaseToken','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    or (op<>'claim' and coalesce(p_input->>'occurrenceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='claim' and (coalesce(p_input->>'scheduleId','') !~ '^[A-Za-z0-9_-]{1,64}$' or coalesce(p_input->>'definitionDigest','') !~ '^[a-f0-9]{64}$'
      or jsonb_typeof(p_input->'occurrenceAt') is distinct from 'number' or coalesce(p_input->>'occurrenceAt','') !~ '^[0-9]{1,16}$'
      or jsonb_typeof(p_input->'catchupWindowMs') is distinct from 'number' or coalesce(p_input->>'catchupWindowMs','') !~ '^[0-9]{6,7}$'
      or coalesce(p_input->>'roomId','') !~ '^![!-~]+$' or length(p_input->>'roomId')>1024) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='claim' then
    v_at:=(p_input->>'occurrenceAt')::bigint; v_window:=(p_input->>'catchupWindowMs')::integer;
    if v_at>9007199254740991 or v_window not between 120000 and 7200000 then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end if;
  if op='complete' and (p_input->>'outcome' is null or p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or jsonb_typeof(p_input->'usage') is distinct from 'object' or (select array_agg(k) from jsonb_object_keys(p_input->'usage') k) is distinct from array['computeSeconds']
      or jsonb_typeof(p_input->'usage'->'computeSeconds') is distinct from 'number' or coalesce(p_input->'usage'->>'computeSeconds','') !~ '^[0-9]{1,5}$'
      or (p_input->'usage'->>'computeSeconds')::integer>86400) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='published' and (coalesce(p_input->>'publishedEvent','') !~ '^\$[!-~]+$' or length(p_input->>'publishedEvent')>1024)
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if op in ('complete','published') then
    if op='complete' then
      return atum_private.cloud_occurrence_complete(e.agent,(p_input->>'occurrenceId')::uuid,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer);
    end if;
    select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if o.state<>'completed' or (o.published_event is not null and o.published_event<>p_input->>'publishedEvent') then
      raise exception 'matrix_denied' using detail='wrong_state';
    end if;
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent' where fence=o.id and agent=o.agent;
    update atum_private.cloud_occurrences set published_event=p_input->>'publishedEvent',updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  if op='dispatch' then
    select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid for update;
    if not found then raise exception 'matrix_not_found'; end if;
    -- A revoked enrollment records its claimed occurrence as skipped, never as work.
    if e.state in ('revoking','revoked') and o.state='claimed' then
      update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',updated_at=v_now where id=o.id returning * into o;
      return atum_private.cloud_occurrence_json(o);
    end if;
  end if;
  if e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent for share;
  if x.state<>'active' or x.expires_at is null or x.expires_at<=v_now or l.executor is distinct from e.executor
    or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now then raise exception 'matrix_denied' using detail='stale_term'; end if;
  if op='claim' then
    if v_at>floor(extract(epoch from v_now)*1000)+60000 then raise exception 'matrix_denied' using detail='wrong_state'; end if;
    select * into o from atum_private.cloud_occurrences where agent=e.agent and schedule_id=p_input->>'scheduleId' and occurrence_at_ms=v_at for update;
    if not found then
      insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,skip_reason,lease_token,expires_at)
        values(e.owner,e.agent,e.executor,p_input->>'scheduleId',v_at,p_input->>'definitionDigest',v_window,p_input->>'roomId',
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then 'skipped' else 'claimed' end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then 'missed' end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then null else (p_input->>'leaseToken')::uuid end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then to_timestamp((v_at+v_window)/1000.0)
            else least(x.expires_at,v_now+interval '120 seconds') end)
        returning * into o;
      return atum_private.cloud_occurrence_json(o);
    end if;
    if o.definition_digest<>p_input->>'definitionDigest' or o.catchup_window_ms<>v_window or o.room<>p_input->>'roomId' then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict';
    end if;
    if o.state='claimed' and o.lease_token::text is distinct from p_input->>'leaseToken' then
      if o.expires_at>v_now then raise exception 'matrix_denied' using detail='wrong_state'; end if;
      if floor(extract(epoch from v_now)*1000)<=o.occurrence_at_ms+o.catchup_window_ms then
        update atum_private.cloud_occurrences set executor=e.executor,lease_token=(p_input->>'leaseToken')::uuid,
          expires_at=least(x.expires_at,v_now+interval '120 seconds'),updated_at=v_now where id=o.id returning * into o;
      end if;
    end if;
    return atum_private.cloud_occurrence_json(o);
  end if;
  -- Dispatch.
  if o.state='dispatched' then raise exception 'matrix_denied' using detail='already_dispatched'; end if;
  if o.state<>'claimed' or o.lease_token::text is distinct from p_input->>'leaseToken' then
    raise exception 'matrix_denied' using detail='wrong_state';
  end if;
  -- 0215: this term's own claim outlives its 120 s while the term holds the lease (no other term
  -- can claim it meanwhile), so a run that waited on busy still starts inside its catch-up
  -- window.  Past the window it is missed (§9 rule 2), never replayed.
  if o.expires_at<=v_now and floor(extract(epoch from v_now)*1000)>o.occurrence_at_ms+o.catchup_window_ms then
    update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if exists(select 1 from atum_private.cloud_turn_stops s where s.owner=e.owner and s.agent=e.agent and s.room=o.room
      and s.event='$atum-occurrence-'||o.id::text) then v_skip:='stopped';
  elsif access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then v_skip:='access_ended';
  else
    select * into policy from atum_private.cloud_dispatch_policy where singleton and active for share;
    if not found then v_skip:='capacity_unavailable';
    else
      b:=atum.cloud_admission_reserve(e.owner,e.agent,jsonb_build_object('kind','occurrence','occurrenceId',o.id,'scheduleId',o.schedule_id),
        'occurrence:'||o.id::text,policy.model_ceiling_micro_protons,policy.compute_seconds);
      -- 0215: a busy admission (the agent's own running work, or funds held by the owner's other
      -- open reservations) is a wait, not a skip: rolled back, the occurrence stays claimed.
      if b->>'reason'='busy' then raise exception 'matrix_denied' using detail='busy'; end if;
      if b->>'state' is distinct from 'reserved' then v_skip:='unfunded'; end if;
    end if;
  end if;
  if v_skip is not null then
    update atum_private.cloud_occurrences set state='skipped',skip_reason=v_skip,updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  v_expiry:=least(x.expires_at,v_now+interval '30 minutes');
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,admission,lease_token)
    values(o.room,'$atum-occurrence-'||o.id::text,e.agent,e.owner,e.executor,o.definition_digest,'ATUM_SCHEDULE',x.device,o.id,'dispatched',v_expiry,'automatic',l.token);
  raw:=extensions.gen_random_bytes(32);
  token:=replace(translate(encode(raw,'base64'),'+/','-_'),'=','');
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
    values(encode(extensions.digest(token,'sha256'),'hex'),e.owner,e.agent,e.id,e.executor,e.controller,o.id,(b->>'reservationId')::uuid,l.token,
      policy.aliases,(b->>'ceilingMicroProtons')::bigint,b->>'funding',v_expiry);
  update atum_private.cloud_occurrences set state='dispatched',reservation=(b->>'reservationId')::uuid,expires_at=v_expiry,updated_at=v_now
    where id=o.id returning * into o;
  return atum_private.cloud_occurrence_json(o) || jsonb_build_object(
    'grants',jsonb_build_object('model',jsonb_build_object('token',token,'expiresAt',floor(extract(epoch from v_expiry)*1000),'aliases',policy.aliases,
      'ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,'funding',b->>'funding')),
    'budget',jsonb_build_object('reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,
      'computeSeconds',(b->>'computeSeconds')::integer,'firstAdmission',(b->>'firstAdmission')::boolean));
end $fn$;

-- atum_private.cloud_occurrence_json (0181)
create or replace function atum_private.cloud_occurrence_json(o atum_private.cloud_occurrences) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_strip_nulls(jsonb_build_object('occurrenceId',o.id,'state',o.state,'scheduleId',o.schedule_id,
    'occurrenceAt',o.occurrence_at_ms,'agentPrincipal',o.agent,'executorId',o.executor,'roomId',o.room,
    'expiresAt',floor(extract(epoch from o.expires_at)*1000),'skipReason',o.skip_reason,'transactionId',o.transaction_id,
    'publishedEvent',o.published_event,'outcome',o.outcome))
$fn$;

-- atum.cloud_controller_invocation_result (0159)
create or replace function atum.cloud_controller_invocation_result(p_controller uuid,p_executor uuid,p_credential_digest text,p_room text,p_event text,p_request_hash text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare i atum.matrix_invocations; e atum_private.cloud_enrollments;
begin
  if p_room !~ '^!.+' or p_event !~ '^\$.+' or p_request_hash !~ '^[a-f0-9]{64}$'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into i from atum.matrix_invocations where owner=e.owner and agent=e.agent and executor=e.executor and room=p_room and event=p_event and request_hash=p_request_hash;
  if not found then return jsonb_build_object('state','unknown'); end if;
  return jsonb_build_object('state',case when exists(select 1 from atum_private.cloud_invocation_stops s where s.invocation=i.fence)
    then 'stop_requested' else i.state end,'invocationId',i.fence,'expiresAt',floor(extract(epoch from i.expires_at)*1000));
end $fn$;

do $objects$
declare v_stamp text:=to_char(clock_timestamp(),'YYYYMMDD"T"HH24MISS');
begin
  alter table atum_private.cloud_occurrences drop constraint if exists cloud_occurrence_resume_shape;
  alter table atum_private.cloud_occurrences drop column if exists resume_tools, drop column if exists resume_effect, drop column if exists requeues;
  alter table atum_private.cloud_agent_queue drop column if exists requeues;
  -- The credit helper (nothing the restored bodies call). What it recorded in the ledger (operations of kind cloud_admission_settle named
  -- cloud-credit:<reservation>, and the reversals) stays: the ledger is append-only, and those operations are the owner's refunds.
  drop function if exists atum_private.cloud_requeue_credit(uuid);
  if to_regclass('atum_private.cloud_requeues') is not null then
    execute format('alter table atum_private.cloud_requeues rename to %I','cloud_requeues_0239_audit_'||v_stamp);
    -- A renamed table keeps its index names; drop them so that a re-apply can create its own.
    drop index if exists atum_private.cloud_requeues_spent;
    drop index if exists atum_private.cloud_requeues_recent;
  end if;
end $objects$;

do $post$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)'))) is distinct from '6062677acd9b2ded83cd1b5f1196b85f'
  then raise exception 'unsafe_0239_rollback: atum_private.cloud_admission_settle_outcome was not restored'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)'))) is distinct from 'a48df2b8124246050a5af098fc9a9aea'
  then raise exception 'unsafe_0239_rollback: atum.cloud_controller_agent was not restored'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation_pre_0224(uuid,jsonb)'))) is distinct from '1943420434d37931ef12e5dcd995f5a3'
  then raise exception 'unsafe_0239_rollback: atum.cloud_controller_invocation_pre_0224 was not restored'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)'))) is distinct from '239281e5d108422354d6aacee9a62085'
  then raise exception 'unsafe_0239_rollback: atum_private.cloud_controller_occurrence_pre_0226 was not restored'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)'))) is distinct from '48b741f74bf4551dfb0f553cd7f171c3'
  then raise exception 'unsafe_0239_rollback: atum_private.cloud_occurrence_json was not restored'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)'))) is distinct from '579d836a1042cb6d4fd70b73e8fd42bb'
  then raise exception 'unsafe_0239_rollback: atum.cloud_controller_invocation_result was not restored'; end if;
end $post$;
commit;
