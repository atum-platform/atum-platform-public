-- Durable named-agent tasks reuse the canonical Matrix invocation ledger. Matrix rooms
-- carry the authenticated task transcript, while the target's own executor, lease, model
-- grant, billing and Hermes home remain the only execution authority.
-- Rollback: supabase/rollbacks/0222_agent_tasks.down.sql. It refuses after the
-- first durable task claim so an authenticated task ledger is never erased.
begin;

-- Refuse to overwrite a concurrent migration's invocation authority body. These
-- hashes are the exact 0200/0168 sources this migration was reviewed against.
do $$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_invocation(uuid,jsonb)')))
      is distinct from 'ff3f279b00db392de81a34b8bd150467'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)')))
      is distinct from '82542f137b5030ff85654e0630a2f6bf'
  then
    raise exception '0222 apply refused: an authority function changed after review';
  end if;
end $$;

alter table atum.matrix_invocations
  add column task_id uuid,
  add column task_origin uuid references atum.principals(id),
  add column task_binding jsonb,
  add column task_expires_at timestamptz,
  add constraint matrix_invocation_task_shape check (
    (task_id is null and task_origin is null and task_binding is null and task_expires_at is null) or
    (task_id is not null and task_origin is not null and task_binding is not null and task_expires_at is not null)
  );
create unique index matrix_invocations_owner_task on atum.matrix_invocations(owner,task_id)
  where task_id is not null;

create function atum_private.matrix_agent_task_invocation(p_owner uuid,p_input jsonb,p_cloud boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  t jsonb:=p_input->'task';
  op text:=p_input->>'operation';
  task_uuid uuid;
  created_ms bigint;
  expires_ms bigint;
  target atum.matrix_agents;
  origin atum.matrix_agents;
  bound_main atum.matrix_agents;
  i atum.matrix_invocations;
  human_user text;
  r jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or jsonb_typeof(t) is distinct from 'object'
    or op not in ('claim','dispatch','complete','published')
    or exists(select 1 from jsonb_object_keys(t) k where k not in
      ('v','task_id','owner','origin_principal','origin_user','target_principal','target_user',
       'main_principal','main_user','created_at','expires_at'))
    or (select count(*) from jsonb_object_keys(t))<>11
    or t->'v' is distinct from '1'::jsonb
    or coalesce(t->>'task_id','') !~* '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(t->>'origin_principal','') !~* '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(t->>'target_principal','') !~* '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(t->>'main_principal','') !~* '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(t->>'owner','') !~ '^@[^:[:space:]]+:[^[:space:]]+$' or length(t->>'owner')>1024
    or coalesce(t->>'origin_user','') !~ '^@[^:[:space:]]+:[^[:space:]]+$' or length(t->>'origin_user')>1024
    or coalesce(t->>'target_user','') !~ '^@[^:[:space:]]+:[^[:space:]]+$' or length(t->>'target_user')>1024
    or coalesce(t->>'main_user','') !~ '^@[^:[:space:]]+:[^[:space:]]+$' or length(t->>'main_user')>1024
    or coalesce(t->>'created_at','') !~ '^(0|[1-9][0-9]{0,15})$'
    or coalesce(t->>'expires_at','') !~ '^(0|[1-9][0-9]{0,15})$'
  then raise exception 'matrix_invalid'; end if;

  task_uuid:=(t->>'task_id')::uuid;
  created_ms:=(t->>'created_at')::bigint;
  expires_ms:=(t->>'expires_at')::bigint;
  if expires_ms<=created_ms or expires_ms-created_ms>1800000
    or to_timestamp(created_ms/1000.0)>clock_timestamp()+interval '5 minutes'
  then raise exception 'matrix_invalid'; end if;

  select m.* into target from atum.matrix_executors e
    join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner and m.app_id is null
    join atum.assistants a on a.principal=m.principal and a.owner_principal=m.owner and a.status='active'
    join atum.principals p on p.id=m.principal and p.kind='agent' and p.state='active'
    where e.id=(p_input->>'executorId')::uuid and e.owner=p_owner for share of m;
  if not found or target.principal::text<>t->>'target_principal' or target.matrix_user<>t->>'target_user'
    then raise exception 'matrix_denied'; end if;

  select m.* into origin from atum.matrix_agents m
    join atum.assistants a on a.principal=m.principal and a.owner_principal=m.owner and a.status='active'
    join atum.principals p on p.id=m.principal and p.kind='agent' and p.state='active'
    where m.owner=p_owner and m.principal=(t->>'origin_principal')::uuid and m.app_id is null for share of m;
  if not found or origin.matrix_user<>t->>'origin_user' or origin.principal=target.principal
    then raise exception 'matrix_denied'; end if;
  if p_input->>'senderDevice'<>'agent:'||origin.principal::text
    then raise exception 'matrix_denied'; end if;

  select h.matrix_user into human_user from atum_private.human_matrix_users h where h.principal=p_owner;
  if human_user is null or human_user<>t->>'owner' then raise exception 'matrix_denied'; end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.agent-task:'||p_owner::text||':'||task_uuid::text,0));
  select * into i from atum.matrix_invocations where agent=target.principal
    and room=p_input->>'roomId' and event=p_input->>'eventId' for update;

  if found then
    if i.owner<>p_owner or i.task_id is null or i.task_id<>task_uuid
      or i.task_origin<>origin.principal
      or i.task_binding-'main_principal'-'main_user' is distinct from t-'main_principal'-'main_user'
      or i.task_expires_at<>to_timestamp(expires_ms/1000.0)
    then raise exception 'matrix_denied'; end if;
    if op in ('claim','dispatch') and i.task_expires_at<=clock_timestamp()
      then raise exception 'matrix_denied'; end if;
  else
    if op<>'claim' or to_timestamp(expires_ms/1000.0)<=clock_timestamp()
      or exists(select 1 from atum.matrix_invocations x where x.owner=p_owner and x.task_id=task_uuid)
    then raise exception 'matrix_denied'; end if;
  end if;

  -- Main is coordination authority, not task identity. The owner-signed Matrix pointer may
  -- move while an invocation is recoverable, so claim/dispatch accepts the current pointer
  -- while the ledger keeps the original audit binding. Completion/publication may recover that
  -- stored binding after execution without making a role change destroy the result.
  if op in ('claim','dispatch') then
    select m.* into bound_main from atum.matrix_agents m
      join atum.assistants a on a.principal=m.principal and a.owner_principal=m.owner
        and a.status='active' and a.is_default
      join atum.principals p on p.id=m.principal and p.kind='agent' and p.state='active'
      where m.owner=p_owner and m.principal=(t->>'main_principal')::uuid and m.app_id is null for share of m;
    if not found or bound_main.principal::text<>t->>'main_principal' or bound_main.matrix_user<>t->>'main_user'
      then raise exception 'matrix_denied'; end if;
  end if;

  r:=atum_private.matrix_invocation_selected(p_owner,p_input-'task',p_cloud);
  if r ? '_cloudError' then return r; end if;

  -- A short task timeout is authoritative even though automatic dispatch normally
  -- extends an invocation to the executor's broader 30-minute ceiling.
  update atum.matrix_invocations set expires_at=least(expires_at,to_timestamp(expires_ms/1000.0))
    where agent=target.principal and room=p_input->>'roomId' and event=p_input->>'eventId'
    returning * into i;
  r:=r||jsonb_build_object('expiresAt',floor(extract(epoch from i.expires_at)*1000));

  select * into i from atum.matrix_invocations where agent=target.principal
    and room=p_input->>'roomId' and event=p_input->>'eventId' for update;
  if i.task_id is null and op='claim' then
    update atum.matrix_invocations set task_id=task_uuid,task_origin=origin.principal,
      task_binding=t,task_expires_at=to_timestamp(expires_ms/1000.0)
      where agent=target.principal and room=p_input->>'roomId' and event=p_input->>'eventId'
      returning * into i;
  end if;
  if i.task_id<>task_uuid or i.task_origin<>origin.principal
    or i.task_binding-'main_principal'-'main_user' is distinct from t-'main_principal'-'main_user'
    then raise exception 'matrix_denied'; end if;

  return (r-'capability')||jsonb_build_object('capability','agent-task','task',t);
end $$;
revoke all on function atum_private.matrix_agent_task_invocation(uuid,jsonb,boolean)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Preserve the cloud-answering fence and group route; a task is mutually exclusive with
-- the group envelope and enters the same selected-executor invocation ledger.
create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.matrix_answering_fenced(atum_private.matrix_answering_executor_agent(p_owner,p_input->>'executorId')) then
    raise exception 'matrix_denied' using detail='cloud_answering';
  end if;
  if p_input ? 'task' then
    if p_input ? 'group' then raise exception 'matrix_invalid'; end if;
    return atum_private.matrix_agent_task_invocation(p_owner,p_input,false);
  end if;
  if p_input ? 'group' then return atum_private.matrix_group_invocation(p_owner,p_input); end if;
  return atum_private.matrix_invocation_selected(p_owner,p_input,false);
end $$;

create or replace function atum.cloud_controller_invocation(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; r jsonb; b jsonb; raw bytea; token text; token_digest text; key text; subject jsonb;
  grant_expiry timestamptz; access jsonb; policy atum_private.cloud_dispatch_policy; receipts jsonb; v_reservation uuid; v_invocation uuid;
  effective_input jsonb:=p_input; existing_task jsonb;
  task_call boolean:=p_input ? 'task'; capability text;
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
    perform atum.cloud_admission_settle(v_reservation,'complete:'||v_invocation::text,receipts,(p_input->'usage'->>'computeSeconds')::integer);
    insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
      values(v_invocation,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer)
      on conflict(invocation) do nothing;
    return (r-'capability') || jsonb_build_object('capability',capability,'outcome',p_input->>'outcome');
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
end $$;

commit;
