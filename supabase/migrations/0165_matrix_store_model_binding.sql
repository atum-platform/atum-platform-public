-- G2-18: resolve execution from existing live executor/lease/invocation records.
-- No new execution authority or client-selected principal. Native MAS has already
-- resolved p_owner; the gateway independently resolves the same bearer principal.
begin;
create function atum.matrix_store_model_binding(p_owner uuid,p_assistant uuid,p_executor uuid,p_room text,p_lease uuid default null,p_invocation uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum.assistants; e atum.matrix_executors;
begin
  if p_room is null or octet_length(p_room)>512 or p_room !~ '^![^[:space:]]+:[^[:space:]]+$'
    or (p_lease is null and p_invocation is null) or (p_lease is not null and p_invocation is not null)
    then raise exception 'matrix_denied' using errcode='42501'; end if;
  begin
    a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  exception when sqlstate 'P0001' then
    raise exception 'matrix_denied' using errcode='42501';
  end;
  select * into e from atum.matrix_executors where id=p_executor and owner=p_owner and agent=a.principal
    and state='active' and expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied' using errcode='42501'; end if;
  if p_lease is not null then
    perform 1 from atum_private.matrix_executor_leases where owner=p_owner and agent=a.principal
      and executor=p_executor and token=p_lease and expires_at>clock_timestamp();
  else
    perform 1 from atum.matrix_invocations where owner=p_owner and agent=a.principal and executor=p_executor
      and room=p_room and fence=p_invocation and state='dispatched' and expires_at>clock_timestamp();
  end if;
  if not found then raise exception 'matrix_denied' using errcode='42501'; end if;
  return jsonb_build_object('assistantId',a.id,'agentPrincipal',a.principal,'executorId',e.id,'conversationId',p_room);
end $$;
revoke all on function atum.matrix_store_model_binding(uuid,uuid,uuid,text,uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_store_model_binding(uuid,uuid,uuid,text,uuid,uuid) to service_role,ledger_service;
create function atum.matrix_store_cloud_model_binding(p_token_digest text,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare admitted jsonb; result jsonb;
begin
  admitted:=atum.cloud_model_grant_check(p_token_digest,p_controller,p_credential_digest);
  if admitted->>'state' is distinct from 'active' then raise exception 'matrix_denied' using errcode='42501'; end if;
  select jsonb_build_object('owner',g.owner,'assistantId',a.id,'executorId',g.executor,'conversationId',i.room) into result
    from atum_private.cloud_model_grants g join atum.matrix_invocations i on i.fence=g.invocation
    join atum.assistants a on a.principal=g.agent and a.owner_principal=g.owner and a.status='active'
    where g.token_digest=p_token_digest and g.controller=p_controller and g.owner=(admitted->>'owner')::uuid;
  if result is null then raise exception 'matrix_denied' using errcode='42501'; end if;
  return result;
end $$;
revoke all on function atum.matrix_store_cloud_model_binding(text,uuid,text) from public,anon,authenticated;
grant execute on function atum.matrix_store_cloud_model_binding(text,uuid,text) to ledger_service;
commit;
