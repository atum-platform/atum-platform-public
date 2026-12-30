-- Rollback for 0237_matrix_requeue.sql: restores, verbatim, whichever predecessor body was replaced
-- (the 0146 body md5 ad765d515dd6853ff6afb4ef2293797d, or the 0235 body md5 5ab973df9044cae1aca92cd51d5d9df6) of
-- atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid), and the 0146 body of
-- atum_private.matrix_invocation_result(uuid,text,text,text,uuid,uuid) (md5 a3cc6e42bff2aad149a043866aa91b1a), then drops the
-- three requeue columns.
--
-- Loss-averse: it refuses while a requeued message is still in flight (state claimed or dispatched with
-- requeues>0), because dropping the columns would forget what its next run must be told and how many
-- reruns it has left. Wait for those to finish (a turn is at most 30 minutes) or fix forward. Rows that
-- are completed keep their meaning; only the resume facts and the counter are discarded. It also refuses
-- when either function is not a reviewed 0237 body, so a later migration's change is never overwritten.
-- A desktop that still sends `requeue` after this gets matrix_invalid, which it treats as "not queued":
-- the owner is then told once, never silence.
begin;
set local lock_timeout='5s';

do $$
begin
  if not exists(select 1 from pg_attribute where attrelid='atum.matrix_invocations'::regclass
      and attname='requeues' and not attisdropped) then
    raise exception '0237 rollback refused: 0237 is not applied (already rolled back?)';
  end if;
  if exists(select 1 from atum.matrix_invocations where requeues>0 and state in ('claimed','dispatched')) then
    raise exception '0237 rollback refused: a requeued message is still in flight; wait for it or fix forward';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)')))
      not in ('0c9019791440e1fd6fb852374c8166ad','cfe6f279b071248adc44b9410191ea9f')
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_invocation_result(uuid,text,text,text,uuid,uuid)')))
      is distinct from 'c4d75a7d1d256e48faefac54b4b24c6f'
  then
    raise exception '0237 rollback refused: an invocation authority function is not the reviewed 0237 body';
  end if;
end $$;

do $rollback$
declare cur text:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)')));
begin
  if cur='0c9019791440e1fd6fb852374c8166ad' then
    execute $fn$create or replace function atum.matrix_participant_invocation(p_owner uuid,p_input jsonb,p_app uuid,p_version uuid) returns jsonb
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; i atum.matrix_invocations;
  op text:=p_input->>'operation'; rid text:=p_input->>'roomId'; eid text:=p_input->>'eventId';
  h text:=p_input->>'requestHash'; sender text:=p_input->>'senderDevice'; ex uuid; c jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('claim','dispatch','complete','published')
    or rid is null or rid !~ '^!.+' or length(rid)>1024 or eid is null or eid !~ '^\$.+' or length(eid)>1024
    or h is null or h !~ '^[a-f0-9]{64}$' or sender is null or length(sender) not between 1 and 255
    or p_input->>'executorId' is null
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','roomId','eventId','requestHash','senderDevice','executorId','invocationId','publishedEvent'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  if p_app is not null then
    c:=atum.matrix_app_proxy_context(p_owner,p_app);
    if c is null or p_version is null or c->>'appVersionId'<>p_version::text then raise exception 'matrix_denied'; end if;
  end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is null then
    select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
      join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
      where x.id=ex and x.owner=p_owner and m.app_id is null for share of m;
  else
    select * into a from atum.matrix_agents where owner=p_owner and app_id=p_app for share;
  end if;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is not null and a.installation_id::text is distinct from c->>'installationId'
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind=case when p_app is null then 'agent' else 'app' end and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  if not found or e.state<>'active' or e.expires_at<=clock_timestamp() or e.expires_at is null then raise exception 'matrix_denied'; end if;
  if e.agent<>a.principal
    or (p_app is not null and (e.app_version::text is distinct from c->>'appVersionId'
      or e.link_epoch::text is distinct from c->>'linkEpoch')) then raise exception 'matrix_denied'; end if;
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,app_version,link_epoch)
    select rid,eid,a.principal,p_owner,ex,h,sender,e.device,gen_random_uuid(),'claimed',least(e.expires_at,clock_timestamp()+interval '120 seconds'),e.app_version,e.link_epoch
    where op='claim' on conflict do nothing;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal for update;
  if not found or i.owner<>p_owner or i.request_hash<>h
    or i.app_version is distinct from e.app_version or i.link_epoch is distinct from e.link_epoch then raise exception 'matrix_denied'; end if;
  if op='claim' and i.state='claimed' and i.expires_at<=clock_timestamp() then
    update atum.matrix_invocations set executor=ex,sender_device=sender,agent_device=e.device,
      fence=gen_random_uuid(),expires_at=least(e.expires_at,clock_timestamp()+interval '120 seconds')
      where room=rid and event=eid and agent=a.principal returning * into i;
  end if;
  if i.executor<>ex or i.sender_device<>sender or i.agent_device<>e.device or
    (op<>'claim' and (p_input->>'invocationId' is null or p_input->>'invocationId'<>i.fence::text)) then raise exception 'matrix_denied'; end if;
  if op='dispatch' then
    if i.state<>'claimed' or i.expires_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set state='dispatched' where room=rid and event=eid and agent=a.principal;
  elsif op='complete' then
    if i.state not in ('dispatched','completed') then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid())
      where room=rid and event=eid and agent=a.principal;
  elsif op='published' then
    if i.state<>'completed' or i.transaction_id is null or p_input->>'publishedEvent' is null
      or p_input->>'publishedEvent' !~ '^\$.+' or length(p_input->>'publishedEvent')>1024
      or (i.published_event is not null and i.published_event<>p_input->>'publishedEvent') then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent' where room=rid and event=eid and agent=a.principal;
  end if;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal;
  return jsonb_strip_nulls(jsonb_build_object('invocationId',i.fence,'state',i.state,'expiresAt',floor(extract(epoch from i.expires_at)*1000),
    'owner',p_owner,'payer',p_owner,'capability',case when p_app is null then 'local-hermes-turn' else 'app-turn' end,'executorId',ex,'agentPrincipal',a.principal,
    'agentDevice',e.device,'roomId',rid,'eventId',eid,'requestHash',h,'senderDevice',sender,
    'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end;
end $$$fn$;
  else
    execute $fn$create or replace function atum.matrix_participant_invocation(p_owner uuid,p_input jsonb,p_app uuid,p_version uuid) returns jsonb
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; i atum.matrix_invocations;
  op text:=p_input->>'operation'; rid text:=p_input->>'roomId'; eid text:=p_input->>'eventId';
  h text:=p_input->>'requestHash'; sender text:=p_input->>'senderDevice'; ex uuid; c jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('claim','dispatch','complete','published')
    or rid is null or rid !~ '^!.+' or length(rid)>1024 or eid is null or eid !~ '^\$.+' or length(eid)>1024
    or h is null or h !~ '^[a-f0-9]{64}$' or sender is null or length(sender) not between 1 and 255
    or p_input->>'executorId' is null
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','roomId','eventId','requestHash','senderDevice','executorId','invocationId','publishedEvent'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  if p_app is not null then
    c:=atum.matrix_app_proxy_context(p_owner,p_app);
    if c is null or p_version is null or c->>'appVersionId'<>p_version::text then raise exception 'matrix_denied'; end if;
  end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is null then
    select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
      join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
      where x.id=ex and x.owner=p_owner and m.app_id is null for share of m;
  else
    select * into a from atum.matrix_agents where owner=p_owner and app_id=p_app for share;
  end if;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is not null and a.installation_id::text is distinct from c->>'installationId'
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind=case when p_app is null then 'agent' else 'app' end and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  -- 0235: an executor whose session is being rotated may still record the outcome of work it
  -- already holds (complete, published); it takes no new work (claim, dispatch) until finish.
  if not found or (e.state<>'active' and not (e.state='rotating' and op in ('complete','published')
      and atum_private.matrix_executor_serving(e.state,e.session_id,e.expires_at,e.updated_at,clock_timestamp())))
    or e.expires_at<=clock_timestamp() or e.expires_at is null then raise exception 'matrix_denied'; end if;
  if e.agent<>a.principal
    or (p_app is not null and (e.app_version::text is distinct from c->>'appVersionId'
      or e.link_epoch::text is distinct from c->>'linkEpoch')) then raise exception 'matrix_denied'; end if;
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,app_version,link_epoch)
    select rid,eid,a.principal,p_owner,ex,h,sender,e.device,gen_random_uuid(),'claimed',least(e.expires_at,clock_timestamp()+interval '120 seconds'),e.app_version,e.link_epoch
    where op='claim' on conflict do nothing;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal for update;
  if not found or i.owner<>p_owner or i.request_hash<>h
    or i.app_version is distinct from e.app_version or i.link_epoch is distinct from e.link_epoch then raise exception 'matrix_denied'; end if;
  if op='claim' and i.state='claimed' and i.expires_at<=clock_timestamp() then
    update atum.matrix_invocations set executor=ex,sender_device=sender,agent_device=e.device,
      fence=gen_random_uuid(),expires_at=least(e.expires_at,clock_timestamp()+interval '120 seconds')
      where room=rid and event=eid and agent=a.principal returning * into i;
  end if;
  if i.executor<>ex or i.sender_device<>sender or i.agent_device<>e.device or
    (op<>'claim' and (p_input->>'invocationId' is null or p_input->>'invocationId'<>i.fence::text)) then raise exception 'matrix_denied'; end if;
  if op='dispatch' then
    if i.state<>'claimed' or i.expires_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set state='dispatched' where room=rid and event=eid and agent=a.principal;
  elsif op='complete' then
    if i.state not in ('dispatched','completed') then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid())
      where room=rid and event=eid and agent=a.principal;
  elsif op='published' then
    if i.state<>'completed' or i.transaction_id is null or p_input->>'publishedEvent' is null
      or p_input->>'publishedEvent' !~ '^\$.+' or length(p_input->>'publishedEvent')>1024
      or (i.published_event is not null and i.published_event<>p_input->>'publishedEvent') then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent' where room=rid and event=eid and agent=a.principal;
  end if;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal;
  return jsonb_strip_nulls(jsonb_build_object('invocationId',i.fence,'state',i.state,'expiresAt',floor(extract(epoch from i.expires_at)*1000),
    'owner',p_owner,'payer',p_owner,'capability',case when p_app is null then 'local-hermes-turn' else 'app-turn' end,'executorId',ex,'agentPrincipal',a.principal,
    'agentDevice',e.device,'roomId',rid,'eventId',eid,'requestHash',h,'senderDevice',sender,
    'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end;
end $$$fn$;
  end if;
end $rollback$;

create or replace function atum_private.matrix_invocation_result(p_owner uuid, p_room text, p_event text, p_request_hash text,p_app uuid,
  p_agent uuid)
returns jsonb language plpgsql stable security invoker set search_path = pg_catalog, pg_temp as $$
declare result jsonb; v_agent uuid;
begin
  if p_room is null or p_room !~ '^!.+' or length(p_room)>1024
    or p_event is null or p_event !~ '^\$.+' or length(p_event)>1024
    or p_request_hash is null or p_request_hash !~ '^[a-f0-9]{64}$'
    or (p_app is not null and p_agent is not null)
    then raise exception 'matrix_invalid'; end if;
  if not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active')
    then raise exception 'matrix_denied'; end if;
  if p_app is null then
    v_agent:=coalesce(p_agent,(select m.principal from atum.matrix_agents m join atum.assistants s
      on s.principal=m.principal and s.owner_principal=m.owner
      where m.owner=p_owner and m.app_id is null and s.is_default));
  end if;
  select jsonb_strip_nulls(jsonb_build_object(
    'state',i.state,'owner',i.owner,'roomId',i.room,'eventId',i.event,'requestHash',i.request_hash,
    'invocationId',i.fence,'senderDevice',i.sender_device,'agentUserId',a.matrix_user,
    'agentDevice',i.agent_device,'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('capability','app-turn','appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end
    into result from atum.matrix_invocations i join atum.matrix_agents a on a.principal=i.agent
    where i.owner=p_owner and a.owner=p_owner and i.room=p_room and i.event=p_event and i.request_hash=p_request_hash
      and case when p_app is null then a.app_id is null and a.principal=v_agent else a.app_id=p_app end;
  return coalesce(result,'{"state":"unknown"}'::jsonb);
end $$;

alter table atum.matrix_invocations
  drop constraint matrix_invocation_resume_shape,
  drop column requeues,
  drop column resume_effect,
  drop column resume_tools;

commit;
