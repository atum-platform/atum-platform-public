-- Read-only recovery across executor/device replacement. No result plaintext,
-- credential, lease transfer, publication acknowledgement or dispatch authority.
create function atum.matrix_invocation_result(p_owner uuid, p_room text, p_event text, p_request_hash text)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;
begin
  if p_room is null or p_room !~ '^!.+' or length(p_room)>1024
    or p_event is null or p_event !~ '^\$.+' or length(p_event)>1024
    or p_request_hash is null or p_request_hash !~ '^[a-f0-9]{64}$'
    then raise exception 'matrix_invalid'; end if;
  if not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active')
    then raise exception 'matrix_denied'; end if;
  select jsonb_strip_nulls(jsonb_build_object(
    'state',i.state,'owner',i.owner,'roomId',i.room,'eventId',i.event,'requestHash',i.request_hash,
    'invocationId',i.fence,'senderDevice',i.sender_device,'agentUserId',a.matrix_user,
    'agentDevice',i.agent_device,'transactionId',i.transaction_id,'publishedEvent',i.published_event))
    into result from atum.matrix_invocations i join atum.matrix_agents a on a.principal=i.agent
    where i.owner=p_owner and a.owner=p_owner and i.room=p_room and i.event=p_event and i.request_hash=p_request_hash;
  return coalesce(result,'{"state":"unknown"}'::jsonb);
end $$;
revoke all on function atum.matrix_invocation_result(uuid,text,text,text) from public,anon,authenticated;
grant execute on function atum.matrix_invocation_result(uuid,text,text,text) to service_role;
