begin;

-- A reader's first Matrix session advances its enrollment to awaiting_trust.
-- The controller must still be able to rotate that durable session while the
-- owner completes cross-signing, including after an ordinary controller restart.
create or replace function atum.cloud_controller_session_begin(p_controller uuid,p_executor uuid,p_credential_digest text,p_operation text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; b atum_private.cloud_owner_reader_bindings; access jsonb; op uuid:=gen_random_uuid();
begin
  if p_operation not in ('create','rotate') or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  if e.kind='cloud' then return atum_private.cloud_controller_session_begin_cloud(p_controller,p_executor,p_credential_digest,p_operation); end if;
  if e.state not in ('provisioning','awaiting_trust','active') or (p_operation='rotate' and e.state not in ('awaiting_trust','active')) then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,'owner_reader',e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for update;
  select * into b from atum_private.cloud_owner_reader_bindings where enrollment=e.id;
  if x.id is null or b.enrollment is null then raise exception 'matrix_denied'; end if;
  if p_operation='create' then
    update atum_private.cloud_enrollments set session_attempted_at=clock_timestamp(),updated_at=clock_timestamp()
      where id=e.id and session_attempted_at is null and state='provisioning';
    if not found then raise exception 'matrix_pending'; end if;
    return jsonb_build_object('kind','owner_reader','action','create','operationId',x.operation_id,'deviceId',x.device,'masUser',b.subject,'issuer',b.issuer);
  end if;
  if x.state<>'active' or x.session_id is null then raise exception 'matrix_pending'; end if;
  perform atum_private.matrix_owner_bound(e.owner,'rotate');
  update atum.matrix_executors set state='rotating',operation_id=op,updated_at=clock_timestamp() where id=x.id;
  return jsonb_build_object('kind','owner_reader','action','rotate','operationId',op,'sessionId',x.session_id,'deviceId',x.device,'masUser',b.subject,'issuer',b.issuer);
end $$;

create or replace function atum.cloud_controller_session_finish(p_controller uuid,p_executor uuid,p_credential_digest text,p_operation uuid,p_session text,p_expires timestamptz) returns boolean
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
  -- Creation alone advances to awaiting_trust. Rotation preserves whichever
  -- nonterminal trust state the reader already held.
  if e.state='provisioning' then update atum_private.cloud_enrollments set state='awaiting_trust',updated_at=clock_timestamp() where id=e.id; end if;
  return true;
end $$;

commit;
