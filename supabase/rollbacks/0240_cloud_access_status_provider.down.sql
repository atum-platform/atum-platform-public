-- Restore the pre-P2.9 status vocabulary and entitlement-gated cloud session
-- rotation. Refuse once any access episode or additive status is durable: those
-- facts must be consumed/repaired forward, never erased by a down migration.
begin;

do $$
begin
  if exists(select 1 from atum_private.cloud_access_episodes) then
    raise exception '0240 rollback refused: cloud access episode state exists';
  end if;
  if exists(select 1 from atum_private.cloud_agent_outbox
      where status_code in ('turn_limit','reminder_missed','stuck','access_final')) then
    raise exception '0240 rollback refused: additive status outbox state exists';
  end if;
end $$;

alter table atum_private.cloud_agent_outbox
  drop constraint cloud_agent_outbox_status_code_check,
  add constraint cloud_agent_outbox_status_code_check check (status_code in (
    'stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full',
    'memory_not_saved','couldnt_verify_mac','resuming_on_device','attachment_unsupported',
    'thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable'));

create or replace function atum_private.cloud_agent_outbox_ref_valid(
  p jsonb,p_owner uuid,p_agent uuid) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case p->>'kind'
      when 'answer' then atum_private.json_keys_exact(p,array['outboxId','kind','bodySha256','bodyKey'],array['statusCode'])
        and (not p ? 'statusCode' or p->>'statusCode' in ('memory_not_saved','saved_to_drive','saved_as_copy','save_unconfirmed'))
      when 'status' then atum_private.json_keys_exact(p,array['outboxId','kind','statusCode','bodySha256','bodyKey'])
        and p->>'statusCode' in ('stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full','memory_not_saved',
          'couldnt_verify_mac','resuming_on_device','attachment_unsupported','thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable')
      when 'file' then atum_private.json_keys_exact(p,array['outboxId','kind','bodySha256','bodyKey'])
      else false end
    and atum_private.json_uuid(p->'outboxId') and atum_private.json_text(p->'bodySha256','^[a-f0-9]{64}$',64)
    and p->>'bodyKey'='v1/'||p_owner::text||'/'||p_agent::text||'/outbox/'||(p->>'outboxId')
$$;

create or replace function atum_private.cloud_controller_session_begin_cloud(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_operation text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; b jsonb; access jsonb;
begin
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state not in ('provisioning','awaiting_trust','active') then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner); if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if p_operation='create' then
    update atum_private.cloud_enrollments set session_attempted_at=clock_timestamp(),updated_at=clock_timestamp() where id=e.id and session_attempted_at is null and state='provisioning';
    if not found then raise exception 'matrix_pending'; end if;
    select jsonb_build_object('kind','cloud','action','create','operationId',x.operation_id,'sessionId',x.session_id,'deviceId',x.device,'agentPrincipal',m.principal,'masUser',m.mas_user,'userId',m.matrix_user,'issuer',m.issuer) into b from atum.matrix_executors x join atum.matrix_agents m on m.owner=x.owner and m.principal=x.agent where x.id=e.executor and x.owner=e.owner and x.state='creating' for share;
    if b is null then raise exception 'matrix_pending'; end if; return b;
  end if;
  b:=atum_private.matrix_executor_begin(e.owner,e.executor,'enroll',null,null,e.agent); if b->>'action'<>'rotate' then raise exception 'matrix_denied'; end if;
  return b || jsonb_build_object('kind','cloud');
end $$;

create or replace function atum.cloud_controller_session_finish(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_operation uuid,
  p_session text,p_expires timestamptz) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; access jsonb;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]+$' or length(p_session)>255 or p_expires is null or p_expires<=clock_timestamp() or p_expires>clock_timestamp()+interval '3605 seconds'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if e.kind='cloud' then
    if atum.matrix_executor_finish(e.owner,e.executor,p_operation,p_session,p_expires) then
      update atum_private.cloud_enrollments set state='awaiting_trust',updated_at=clock_timestamp() where id=e.id and state='provisioning';
      return true;
    end if;
    return false;
  end if;
  if p_expires>clock_timestamp()+interval '3600 seconds' then raise exception 'matrix_invalid'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for update;
  if not found or e.session_attempted_at is null or x.operation_id<>p_operation or x.state='revoked' then raise exception 'matrix_denied'; end if;
  if (x.state='creating' and e.state<>'provisioning') or
    (x.state='rotating' and e.state not in ('awaiting_trust','active')) or
    x.state not in ('creating','rotating') then raise exception 'matrix_denied'; end if;
  if x.session_id is not null and x.session_id<>p_session then raise exception 'matrix_conflict'; end if;
  if x.state in ('creating','rotating') then update atum.matrix_executors set state='active',session_id=p_session,expires_at=p_expires,updated_at=clock_timestamp() where id=x.id; end if;
  -- 0.20: the reader's first session makes it active. Trust only adds keys for
  -- encrypted rooms, so there is no number-comparison wait. Rotation preserves
  -- whichever nonterminal state the reader already held.
  if e.state='provisioning' then update atum_private.cloud_enrollments set state='active',updated_at=clock_timestamp() where id=e.id; end if;
  return true;
end $$;

drop function atum.cloud_controller_access(uuid,text,uuid,jsonb);
drop table atum_private.cloud_access_episodes;

revoke all on function atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid),
  atum_private.cloud_controller_session_begin_cloud(uuid,uuid,text,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
