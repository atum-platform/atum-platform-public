-- Scheduled occurrences, implemented as written in atum.cloud-execution/1 §9 (S1 build plan
-- §4 WS-1). Reserved as 0177 in C0, renumbered 0181 (see 0179's header).
--
-- An occurrence is keyed (agent, scheduleId, occurrenceAt). Only the agent's current lease
-- holder claims or dispatches, with its term token; the first claim wins and fixes the
-- definition digest, catch-up window and room; a claim after occurrenceAt + catchupWindowMs
-- records `skipped: missed`, so a missed run is never replayed. Dispatch reserves funding as
-- a turn does (key occurrence:<occurrenceId>) and returns the same model grant; a denial is
-- a committed `skipped` with its reason, never an exception that would erase it.
--
-- So that the gateway's unchanged grant check (0159 atum.cloud_model_grant_check) and the
-- busy-holder rule apply as they do to a turn, a dispatched occurrence is also one ledger row
-- in atum.matrix_invocations: room = the schedule's room, event = '$atum-occurrence-<id>',
-- fence = the occurrence ID, state dispatched under the lease term. Completion settles the
-- reservation and records the outcome and transaction exactly as a turn's completion does.
-- The agent home (0182) commits an occurrence through atum_private.cloud_occurrence_complete
-- in the same transaction as its pointer and outbox.
-- Rollback: supabase/rollbacks/0181_cloud_occurrences.down.sql.
begin;

create table atum_private.cloud_occurrences (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  executor uuid not null references atum.matrix_executors(id) on delete restrict,
  schedule_id text not null check (schedule_id ~ '^[A-Za-z0-9_-]{1,64}$'),
  occurrence_at_ms bigint not null check (occurrence_at_ms between 0 and 9007199254740991),
  definition_digest text not null check (definition_digest ~ '^[a-f0-9]{64}$'),
  catchup_window_ms integer not null check (catchup_window_ms between 120000 and 7200000),
  room text not null check (room ~ '^![!-~]+$' and length(room)<=1024),
  state text not null check (state in ('claimed','dispatched','completed','skipped')),
  skip_reason text check (skip_reason in ('missed','unfunded','capacity_unavailable','stopped','revoked','access_ended')),
  lease_token uuid,
  reservation uuid,
  expires_at timestamptz not null,
  outcome text check (outcome in ('answered','stopped','failed','uncertain')),
  transaction_id uuid,
  published_event text check (published_event ~ '^\$[!-~]+$' and length(published_event)<=1024),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique (agent,schedule_id,occurrence_at_ms),
  unique (agent,id),
  check ((state='skipped')=(skip_reason is not null)),
  check (state<>'completed' or (outcome is not null and transaction_id is not null))
);
alter table atum_private.cloud_occurrences enable row level security;
revoke all on atum_private.cloud_occurrences from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.cloud_occurrence_json(o atum_private.cloud_occurrences) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_strip_nulls(jsonb_build_object('occurrenceId',o.id,'state',o.state,'scheduleId',o.schedule_id,
    'occurrenceAt',o.occurrence_at_ms,'agentPrincipal',o.agent,'executorId',o.executor,'roomId',o.room,
    'expiresAt',floor(extract(epoch from o.expires_at)*1000),'skipReason',o.skip_reason,'transactionId',o.transaction_id,
    'publishedEvent',o.published_event,'outcome',o.outcome))
$$;

-- Completion, shared by the occurrence route and the agent home's commit (0182). The
-- caller holds the owner serial and has authenticated the executor.
create function atum_private.cloud_occurrence_complete(p_agent uuid,p_occurrence uuid,p_outcome text,p_compute integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; receipts jsonb; v_transaction uuid;
begin
  if p_outcome is null or p_outcome not in ('answered','stopped','failed','uncertain') or p_compute is null or p_compute not between 0 and 86400
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  select * into o from atum_private.cloud_occurrences where agent=p_agent and id=p_occurrence for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if o.state='completed' then return atum_private.cloud_occurrence_json(o); end if;
  if o.state<>'dispatched' then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
    into receipts from atum.cloud_admission_model_calls where reservation=o.reservation;
  perform atum.cloud_admission_settle(o.reservation,'complete:'||o.id::text,receipts,p_compute);
  insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds) values(o.id,p_outcome,p_compute)
    on conflict(invocation) do nothing;
  update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid())
    where fence=o.id and agent=o.agent returning transaction_id into v_transaction;
  if v_transaction is null then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  update atum_private.cloud_occurrences set state='completed',outcome=p_outcome,transaction_id=v_transaction,updated_at=clock_timestamp()
    where id=o.id returning * into o;
  return atum_private.cloud_occurrence_json(o);
end $$;

-- POST /api/matrix/v1/cloud/controller/occurrences: claim, dispatch, complete, published.
create function atum.cloud_controller_occurrence(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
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
  if o.state<>'claimed' or o.lease_token::text is distinct from p_input->>'leaseToken' or o.expires_at<=v_now then
    raise exception 'matrix_denied' using detail='wrong_state';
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
end $$;

revoke all on function atum_private.cloud_occurrence_json(atum_private.cloud_occurrences),
  atum_private.cloud_occurrence_complete(uuid,uuid,text,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) to service_role;
commit;
