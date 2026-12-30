-- P2.9 provider: durable access episodes, access-mode session rotation and the
-- four additive agent-home status codes frozen by atum.agent-home/1.4.
--
-- Canonical allocation 0240 follows the merged Sprint R chain through 0239.
-- Rollback: supabase/rollbacks/0240_cloud_access_status_provider.down.sql.
begin;

-- Refuse to replace a body that moved after the C1 provider baseline. A missing
-- function hashes to null and refuses as well.
do $$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)')))
      is distinct from '0d311f849d3d41737117b11cdbd6d6a1'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_controller_session_begin_cloud(uuid,uuid,text,text)')))
      is distinct from '1a4534c8dbf6aec380e419e04e6b4fdb'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_controller_session_finish(uuid,uuid,text,uuid,text,timestamptz)')))
      is distinct from '60d66e828d5710196faee5369747b245'
  then raise exception '0240 refused: P2.9 predecessor bodies changed'; end if;
end $$;

alter table atum_private.cloud_agent_outbox
  drop constraint cloud_agent_outbox_status_code_check,
  add constraint cloud_agent_outbox_status_code_check check (status_code in (
    'stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full',
    'memory_not_saved','couldnt_verify_mac','resuming_on_device','attachment_unsupported',
    'thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable',
    'turn_limit','reminder_missed','stuck','access_final'));

create or replace function atum_private.cloud_agent_outbox_ref_valid(
  p jsonb,p_owner uuid,p_agent uuid) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case p->>'kind'
      when 'answer' then atum_private.json_keys_exact(
          p,array['outboxId','kind','bodySha256','bodyKey'],array['statusCode'])
        and (not p ? 'statusCode' or p->>'statusCode' in
          ('memory_not_saved','saved_to_drive','saved_as_copy','save_unconfirmed'))
      when 'status' then atum_private.json_keys_exact(
          p,array['outboxId','kind','statusCode','bodySha256','bodyKey'])
        and p->>'statusCode' in (
          'stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full',
          'memory_not_saved','couldnt_verify_mac','resuming_on_device','attachment_unsupported',
          'thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable',
          'turn_limit','reminder_missed','stuck','access_final')
      when 'file' then atum_private.json_keys_exact(
          p,array['outboxId','kind','bodySha256','bodyKey'])
      else false end
    and atum_private.json_uuid(p->'outboxId')
    and atum_private.json_text(p->'bodySha256','^[a-f0-9]{64}$',64)
    and p->>'bodyKey'='v1/'||p_owner::text||'/'||p_agent::text
      ||'/outbox/'||(p->>'outboxId')
$$;

-- One row is one continuous server-observed access refusal. The episode UUID
-- gives consumers a deterministic idempotency seed across controller restarts;
-- the provider never claims publication itself. A changed reason begins a new
-- episode, and restored access removes it.
create table atum_private.cloud_access_episodes (
  agent uuid primary key references atum.principals(id) on delete restrict,
  owner uuid not null references atum.principals(id) on delete restrict,
  episode uuid not null unique default gen_random_uuid(),
  reason text not null check (reason in
    ('trial_expired','trial_not_accepted','paid_lapsed','no_offer','entitlement_required')),
  started_at timestamptz not null,
  seen_at timestamptz not null,
  check (seen_at>=started_at)
);
create index cloud_access_episodes_owner_agent
  on atum_private.cloud_access_episodes(owner,agent);
alter table atum_private.cloud_access_episodes enable row level security;
revoke all on atum_private.cloud_access_episodes
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Controller access-mode tick. Owner, agent, entitlement and clock are all
-- server-derived; the caller names only its authenticated executor. It stays
-- available without a lease so an unfunded agent can scan pending inbox work,
-- publish a bounded notice and keep its Matrix session alive until access_final.
create function atum.cloud_controller_access(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  e atum_private.cloud_enrollments;
  x atum.matrix_executors;
  access jsonb;
  row atum_private.cloud_access_episodes;
  v_now timestamptz:=clock_timestamp();
  v_reason text;
  v_status text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['executorId','operation','profile']::text[]
    or p_input->>'profile'<>'atum.agent-access/1'
    or p_input->>'operation'<>'tick'
    or p_input->>'executorId' is distinct from p_executor::text
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=p_executor and controller=p_controller))
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller for share;
  select * into x from atum.matrix_executors
    where id=p_executor and owner=e.owner for share;
  if e.id is null or e.kind<>'cloud' or e.agent is null
    or e.state<>'active' or e.trust<>'trusted'
    or x.id is null or x.state<>'active' or x.expires_at<=v_now
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;

  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'<>'none' then
    delete from atum_private.cloud_access_episodes
      where agent=e.agent and owner=e.owner;
    return jsonb_build_object('profile','atum.agent-access/1','state','available',
      'effective',access->>'effective','rotationAllowed',true,'asOf',
      floor(extract(epoch from v_now)*1000));
  end if;
  v_reason:=coalesce(access->>'reason','entitlement_required');
  if v_reason not in
      ('trial_expired','trial_not_accepted','paid_lapsed','no_offer','entitlement_required')
  then v_reason:='entitlement_required'; end if;
  insert into atum_private.cloud_access_episodes(
      agent,owner,episode,reason,started_at,seen_at)
    values(e.agent,e.owner,gen_random_uuid(),v_reason,v_now,v_now)
    on conflict(agent) do update set
      owner=excluded.owner,
      episode=case when atum_private.cloud_access_episodes.owner<>excluded.owner
          or atum_private.cloud_access_episodes.reason<>excluded.reason
        then excluded.episode else atum_private.cloud_access_episodes.episode end,
      reason=excluded.reason,
      started_at=case when atum_private.cloud_access_episodes.owner<>excluded.owner
          or atum_private.cloud_access_episodes.reason<>excluded.reason
        then excluded.started_at else atum_private.cloud_access_episodes.started_at end,
      seen_at=excluded.seen_at
    returning * into row;
  v_status:=case
    when v_now>=row.started_at+interval '30 days' then 'access_final'
    when v_now>=row.started_at+interval '5 minutes' then 'stuck'
  end;
  return jsonb_strip_nulls(jsonb_build_object(
    'profile','atum.agent-access/1','state','refused','effective','none',
    'reason',row.reason,'episodeId',row.episode,
    'startedAt',floor(extract(epoch from row.started_at)*1000),
    'stuckAt',floor(extract(epoch from row.started_at+interval '5 minutes')*1000),
    'finalAt',floor(extract(epoch from row.started_at+interval '30 days')*1000),
    'statusCode',v_status,
    'rotationAllowed',v_now<row.started_at+interval '30 days',
    'asOf',floor(extract(epoch from v_now)*1000)));
end $$;

-- P2.9 T1: an already enrolled cloud agent keeps or rotates its Matrix session
-- while access is none so T2 can scan and publish access notices. Enrollment,
-- active-controller, consent and MAS state remain mandatory. Owner-reader
-- sessions retain their entitlement gate in the public wrapper below.
create or replace function atum_private.cloud_controller_session_begin_cloud(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_operation text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; b jsonb;
begin
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud'
    or e.state not in ('provisioning','awaiting_trust','active')
  then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version)
  then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if p_operation='create' then
    update atum_private.cloud_enrollments
      set session_attempted_at=clock_timestamp(),updated_at=clock_timestamp()
      where id=e.id and session_attempted_at is null and state='provisioning';
    if not found then raise exception 'matrix_pending'; end if;
    select jsonb_build_object('kind','cloud','action','create',
      'operationId',x.operation_id,'sessionId',x.session_id,'deviceId',x.device,
      'agentPrincipal',m.principal,'masUser',m.mas_user,'userId',m.matrix_user,
      'issuer',m.issuer) into b
      from atum.matrix_executors x
      join atum.matrix_agents m on m.owner=x.owner and m.principal=x.agent
      where x.id=e.executor and x.owner=e.owner and x.state='creating' for share;
    if b is null then raise exception 'matrix_pending'; end if;
    return b;
  end if;
  b:=atum_private.matrix_executor_begin(e.owner,e.executor,'enroll',null,null,e.agent);
  if b->>'action'<>'rotate' then raise exception 'matrix_denied'; end if;
  return b || jsonb_build_object('kind','cloud');
end $$;

create or replace function atum.cloud_controller_session_finish(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_operation uuid,
  p_session text,p_expires timestamptz) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; access jsonb;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]+$' or length(p_session)>255
    or p_expires is null or p_expires<=clock_timestamp()
    or p_expires>clock_timestamp()+interval '3605 seconds'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
  then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=p_executor and controller=p_controller))
  then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  -- Owner readers remain an entitlement-bearing capability. Only cloud-agent
  -- access-mode sessions are exempt so they can explain and recover access.
  if e.kind='owner_reader' then
    access:=atum.cloud_entitlement(e.owner);
    if access->>'effective'='none' then raise exception 'matrix_denied'
      using detail=coalesce(access->>'reason','entitlement_required'); end if;
  end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version)
  then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if e.kind='cloud' then
    if atum.matrix_executor_finish(
        e.owner,e.executor,p_operation,p_session,p_expires) then
      update atum_private.cloud_enrollments
        set state='awaiting_trust',updated_at=clock_timestamp()
        where id=e.id and state='provisioning';
      return true;
    end if;
    return false;
  end if;
  if p_expires>clock_timestamp()+interval '3600 seconds'
  then raise exception 'matrix_invalid'; end if;
  select * into x from atum.matrix_executors
    where id=e.executor and owner=e.owner for update;
  if not found or e.session_attempted_at is null
    or x.operation_id<>p_operation or x.state='revoked'
  then raise exception 'matrix_denied'; end if;
  if (x.state='creating' and e.state<>'provisioning')
    or (x.state='rotating' and e.state<>'active')
    or x.state not in ('creating','rotating')
  then raise exception 'matrix_denied'; end if;
  if x.session_id is not null and x.session_id<>p_session
  then raise exception 'matrix_conflict'; end if;
  if x.state in ('creating','rotating') then
    update atum.matrix_executors
      set state='active',session_id=p_session,expires_at=p_expires,
        updated_at=clock_timestamp() where id=x.id;
  end if;
  if e.state='provisioning' then
    update atum_private.cloud_enrollments
      set state='active',updated_at=clock_timestamp() where id=e.id;
  end if;
  return true;
end $$;

revoke all on function atum.cloud_controller_access(uuid,text,uuid,jsonb)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_access(uuid,text,uuid,jsonb)
  to service_role;
revoke all on function atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid),
  atum_private.cloud_controller_session_begin_cloud(uuid,uuid,text,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
