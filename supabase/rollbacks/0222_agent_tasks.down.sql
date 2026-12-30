-- Loss-averse rollback for 0222_agent_tasks.sql.
-- Quiesce named-agent task creation first. Once any durable task claim exists, preserve
-- its authority ledger and fix forward instead of deleting task identity columns.
begin;
set local lock_timeout='5s';

do $$
begin
  if exists(select 1 from atum.matrix_invocations where task_id is not null) then
    raise exception '0222 rollback refused: durable named-agent tasks exist; fix forward';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_agent_task_invocation(uuid,jsonb,boolean)')))
      is distinct from '88d430195f983a2fafca8db2bd1f91bd'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_invocation(uuid,jsonb)')))
      is distinct from '61a1b6d8c9bb17f159daf942b5b4c909'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)')))
      is distinct from 'd3f8b91a14756c07cf68d81507a259fe'
  then
    raise exception '0222 rollback refused: an authority function is not the reviewed task body';
  end if;
end $$;

-- Restore 0200's local route and 0168's cloud route exactly.
create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.matrix_answering_fenced(atum_private.matrix_answering_executor_agent(p_owner,p_input->>'executorId')) then
    raise exception 'matrix_denied' using detail='cloud_answering';
  end if;
  if p_input ? 'group' then return atum_private.matrix_group_invocation(p_owner,p_input); end if;
  return atum_private.matrix_invocation_selected(p_owner,p_input,false);
end $$;

create or replace function atum.cloud_controller_invocation(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; r jsonb; b jsonb; raw bytea; token text; token_digest text; key text; subject jsonb;
  grant_expiry timestamptz; access jsonb; policy atum_private.cloud_dispatch_policy; receipts jsonb; v_reservation uuid; v_invocation uuid;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('claim','dispatch','complete','published')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','executorId','roomId','eventId','requestHash','senderDevice','protocol','admission','leaseToken','invocationId','publishedEvent','outcome','usage'))
  then raise exception 'matrix_invalid'; end if;
  if p_input->>'operation'='complete' and (p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or jsonb_typeof(p_input->'usage')<>'object' or coalesce((p_input->'usage'->>'computeSeconds')::integer,-1)<0
      or exists(select 1 from jsonb_object_keys(p_input->'usage') k where k<>'computeSeconds')) then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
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
  r:=atum_private.matrix_invocation_selected(e.owner,(p_input-'protocol'-'outcome'-'usage')||jsonb_build_object('protocol',2),true);
  if r ? '_cloudError' then return r; end if;
  if p_input->>'operation'='complete' then
    v_invocation:=(r->>'invocationId')::uuid;
    select g.reservation into v_reservation from atum_private.cloud_model_grants g where g.invocation=v_invocation for update;
    if v_reservation is null then raise exception 'matrix_denied' using detail='reservation_missing'; end if;
    select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
      into receipts from atum.cloud_admission_model_calls where reservation=v_reservation;
    perform atum.cloud_admission_settle(v_reservation,'complete:'||v_invocation::text,receipts,(p_input->'usage'->>'computeSeconds')::integer);
    insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
      values(v_invocation,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer)
      on conflict(invocation) do nothing;
    return (r-'capability') || jsonb_build_object('capability','cloud-hermes-turn','outcome',p_input->>'outcome');
  end if;
  if p_input->>'operation'<>'dispatch' then return (r-'capability') || jsonb_build_object('capability','cloud-hermes-turn'); end if;
  subject:=jsonb_build_object('kind','turn','roomId',p_input->>'roomId','eventId',p_input->>'eventId');
  key:='turn:'||(p_input->>'roomId')||':'||(p_input->>'eventId')||':'||e.agent::text;
  b:=atum.cloud_admission_reserve(e.owner,e.agent,subject,key,policy.model_ceiling_micro_protons,policy.compute_seconds);
  if b->>'state'<>'reserved' then raise exception 'matrix_denied' using detail=coalesce(b->>'reason','budget_exhausted'); end if;
  raw:=extensions.gen_random_bytes(32);
  token:=replace(translate(encode(raw,'base64'),'+/','-_'),'=','');
  token_digest:=encode(extensions.digest(token,'sha256'),'hex');
  grant_expiry:=to_timestamp((r->>'expiresAt')::bigint/1000.0);
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
    values(token_digest,e.owner,e.agent,e.id,e.executor,e.controller,(r->>'invocationId')::uuid,(b->>'reservationId')::uuid,(p_input->>'leaseToken')::uuid,
      policy.aliases,(b->>'ceilingMicroProtons')::bigint,b->>'funding',grant_expiry);
  return (r-'capability') || jsonb_build_object('capability','cloud-hermes-turn',
    'grants',jsonb_build_object('model',jsonb_build_object('token',token,'expiresAt',(r->>'expiresAt')::bigint,'aliases',policy.aliases,
      'ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,'funding',b->>'funding')),
    'budget',jsonb_build_object('reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,
      'computeSeconds',(b->>'computeSeconds')::integer,'firstAdmission',(b->>'firstAdmission')::boolean));
end $$;

drop function atum_private.matrix_agent_task_invocation(uuid,jsonb,boolean);
drop index atum.matrix_invocations_owner_task;
alter table atum.matrix_invocations
  drop constraint matrix_invocation_task_shape,
  drop column task_id,
  drop column task_origin,
  drop column task_binding,
  drop column task_expires_at;

commit;
