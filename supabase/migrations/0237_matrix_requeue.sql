-- 0237: a dispatched Mac invocation can be queued again (reliability program R3, platform half).
--
-- A turn that is dispatched and then ends without an answer (a quit, a crash, a lost host, a Hermes
-- failure) used to stay `dispatched` for ever: nobody could run it again and nobody said anything.
-- The desktop (atum-app `fix/r3-resume-instead-of-refuse`) now decides, from what the run is known to
-- have done, to run it again silently, run it again with the facts of what already ran, or tell the
-- owner once. The first two need this one ledger operation:
--
--   {operation:"requeue", ...binding, invocationId:<the spent fence>, effect, tools[]}
--
-- It moves a `dispatched` row back to `claimed` under a NEW fence, so the spent run can never
-- complete or publish, and the next claim (any executor, any admission) takes it. Bounded: two
-- requeues per message. `effect` is one of none | read_only | side_effect_possible and `tools` is at
-- most 12 tool NAMES (^[A-Za-z0-9_.:/-]{1,64}$); no arguments, no content. The next claim and
-- `recover` return them as `resume: {attempt, effect, tools}`. Contract: spec/agent-turns/v1.2.
--
-- Authority is unchanged. `requeue` runs after the existing common checks of
-- atum.matrix_participant_invocation (row, owner, request_hash, executor = caller, sender and agent
-- device, invocationId = fence), so only the executor that holds the spent fence can use it. It does
-- NOT need the executor lease, and atum_private.matrix_invocation_selected needs no change for that:
-- its `mutation` set stays ('claim','dispatch') and the 0224 policy guard only acts on those two.
-- It is refused for a cloud executor, an app proxy, a task or a group turn (money and routing stay
-- where they were), for a row with a transaction or a published answer, and a third time.
-- atum.matrix_invocation's cloud fence keeps denying every operation for an agent that answers in
-- the cloud, requeue included.
--
-- ORDER WITH 0235 (R2, rotation-safe leases). 0235 also replaces atum.matrix_participant_invocation
-- (one line: a rotating executor may record complete/published). This migration is written for BOTH
-- states of that function, so it applies whether 0235 is already in production or not: it recognises
-- the 0146 body (md5 ad765d51...) or the 0235 body (md5 5ab973df...), replaces it with the matching
-- reviewed body below, and refuses anything else. If 0235 is applied AFTER 0237, 0235 must be rebased
-- onto the 0237 body (its own guard refuses otherwise).
--
-- Rollback: supabase/rollbacks/0237_matrix_requeue.down.sql restores whichever predecessor was there,
-- verbatim. Runbook: docs/operations/2026-10-17-r3-requeue-ledger.md.
begin;

do $$
declare cur text;
begin
  if exists(select 1 from pg_attribute where attrelid='atum.matrix_invocations'::regclass
      and attname in ('requeues','resume_effect','resume_tools') and not attisdropped)
    then raise exception '0237 refused: the requeue columns already exist';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_invocation_result(uuid,text,text,text,uuid,uuid)')))
      is distinct from 'a3cc6e42bff2aad149a043866aa91b1a'
  then
    raise exception '0237 apply refused: atum_private.matrix_invocation_result changed after review';
  end if;
  cur:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)')));
  if cur not in ('ad765d515dd6853ff6afb4ef2293797d','5ab973df9044cae1aca92cd51d5d9df6') then
    raise exception '0237 apply refused: atum.matrix_participant_invocation is neither the 0146 nor the 0235 body';
  end if;
end $$;

alter table atum.matrix_invocations
  add column requeues smallint not null default 0 check (requeues between 0 and 2),
  add column resume_effect text check (resume_effect in ('none','read_only','side_effect_possible')),
  add column resume_tools text[] not null default '{}' check (cardinality(resume_tools) <= 12),
  add constraint matrix_invocation_resume_shape check (
    (requeues=0 and resume_effect is null and cardinality(resume_tools)=0) or (requeues>0 and resume_effect is not null)
  );

-- Replaced from the 0146 body (no 0235): md5 0c9019791440e1fd6fb852374c8166ad.
-- Replaced from the 0235 body: md5 cfe6f279b071248adc44b9410191ea9f.
do $migration$
declare cur text:=md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)')));
begin
  if cur='ad765d515dd6853ff6afb4ef2293797d' then
    execute $fn$create or replace function atum.matrix_participant_invocation(p_owner uuid,p_input jsonb,p_app uuid,p_version uuid) returns jsonb
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; i atum.matrix_invocations;
  op text:=p_input->>'operation'; rid text:=p_input->>'roomId'; eid text:=p_input->>'eventId';
  h text:=p_input->>'requestHash'; sender text:=p_input->>'senderDevice'; ex uuid; c jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('claim','dispatch','complete','published','requeue')
    or rid is null or rid !~ '^!.+' or length(rid)>1024 or eid is null or eid !~ '^\$.+' or length(eid)>1024
    or h is null or h !~ '^[a-f0-9]{64}$' or sender is null or length(sender) not between 1 and 255
    or p_input->>'executorId' is null
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','roomId','eventId','requestHash','senderDevice','executorId','invocationId','publishedEvent','effect','tools'))
    -- requeue (0237) alone carries what the spent run is known to have done: a closed effect and at
    -- most 12 tool names. Names only, never arguments or content. No other operation may carry them.
    or (op='requeue' and (coalesce(p_input->>'effect','') not in ('none','read_only','side_effect_possible')
      or case when jsonb_typeof(p_input->'tools')='array' then jsonb_array_length(p_input->'tools')>12
        or exists(select 1 from jsonb_array_elements(p_input->'tools') t
          where jsonb_typeof(t)<>'string' or (t#>>'{}') !~ '^[A-Za-z0-9_.:/-]{1,64}$')
        else true end))
    or (op<>'requeue' and (p_input ? 'effect' or p_input ? 'tools'))
    then raise exception 'matrix_invalid'; end if;
  -- A run is queued again only for a person's own local agent: never an app proxy.
  if op='requeue' and p_app is not null then raise exception 'matrix_denied'; end if;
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
  elsif op='requeue' then
    -- The common checks above already proved the caller is the executor that holds the spent fence
    -- (row, owner, request hash, executor, sender and agent device, invocationId = fence). A requeue
    -- does not need the executor lease (the usual reason for it is a lost lease), only an active,
    -- unexpired executor. It never touches money: a cloud executor, an app proxy, a task or a group
    -- turn is refused, so a cloud reservation or model grant is never orphaned by a state change here.
    if i.state<>'dispatched' or i.requeues>=2 or i.published_event is not null or i.transaction_id is not null
      or e.kind<>'local' or i.app_version is not null or i.provider_dispatched_at is not null
      or i.task_id is not null or i.group_mode is not null then raise exception 'matrix_denied'; end if;
    -- Queued again under a new fence: the claim that follows renews the lapsed claim (any executor,
    -- any admission). The spent fence can never complete or publish.
    update atum.matrix_invocations set state='claimed',fence=gen_random_uuid(),expires_at=clock_timestamp(),
      requeues=requeues+1,resume_effect=p_input->>'effect',
      resume_tools=array(select jsonb_array_elements_text(p_input->'tools')),
      admission=null,lease_token=null
      where room=rid and event=eid and agent=a.principal;
  end if;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal;
  return jsonb_strip_nulls(jsonb_build_object('invocationId',i.fence,'state',i.state,'expiresAt',floor(extract(epoch from i.expires_at)*1000),
    'owner',p_owner,'payer',p_owner,'capability',case when p_app is null then 'local-hermes-turn' else 'app-turn' end,'executorId',ex,'agentPrincipal',a.principal,
    'agentDevice',e.device,'roomId',rid,'eventId',eid,'requestHash',h,'senderDevice',sender,
    'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when i.requeues>0 then jsonb_build_object('resume',jsonb_build_object('attempt',i.requeues,
      'effect',i.resume_effect,'tools',to_jsonb(i.resume_tools))) else '{}'::jsonb end ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end;
end $$$fn$;
  elsif cur='5ab973df9044cae1aca92cd51d5d9df6' then
    execute $fn$create or replace function atum.matrix_participant_invocation(p_owner uuid,p_input jsonb,p_app uuid,p_version uuid) returns jsonb
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; i atum.matrix_invocations;
  op text:=p_input->>'operation'; rid text:=p_input->>'roomId'; eid text:=p_input->>'eventId';
  h text:=p_input->>'requestHash'; sender text:=p_input->>'senderDevice'; ex uuid; c jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('claim','dispatch','complete','published','requeue')
    or rid is null or rid !~ '^!.+' or length(rid)>1024 or eid is null or eid !~ '^\$.+' or length(eid)>1024
    or h is null or h !~ '^[a-f0-9]{64}$' or sender is null or length(sender) not between 1 and 255
    or p_input->>'executorId' is null
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','roomId','eventId','requestHash','senderDevice','executorId','invocationId','publishedEvent','effect','tools'))
    -- requeue (0237) alone carries what the spent run is known to have done: a closed effect and at
    -- most 12 tool names. Names only, never arguments or content. No other operation may carry them.
    or (op='requeue' and (coalesce(p_input->>'effect','') not in ('none','read_only','side_effect_possible')
      or case when jsonb_typeof(p_input->'tools')='array' then jsonb_array_length(p_input->'tools')>12
        or exists(select 1 from jsonb_array_elements(p_input->'tools') t
          where jsonb_typeof(t)<>'string' or (t#>>'{}') !~ '^[A-Za-z0-9_.:/-]{1,64}$')
        else true end))
    or (op<>'requeue' and (p_input ? 'effect' or p_input ? 'tools'))
    then raise exception 'matrix_invalid'; end if;
  -- A run is queued again only for a person's own local agent: never an app proxy.
  if op='requeue' and p_app is not null then raise exception 'matrix_denied'; end if;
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
  elsif op='requeue' then
    -- The common checks above already proved the caller is the executor that holds the spent fence
    -- (row, owner, request hash, executor, sender and agent device, invocationId = fence). A requeue
    -- does not need the executor lease (the usual reason for it is a lost lease), only an active,
    -- unexpired executor. It never touches money: a cloud executor, an app proxy, a task or a group
    -- turn is refused, so a cloud reservation or model grant is never orphaned by a state change here.
    if i.state<>'dispatched' or i.requeues>=2 or i.published_event is not null or i.transaction_id is not null
      or e.kind<>'local' or i.app_version is not null or i.provider_dispatched_at is not null
      or i.task_id is not null or i.group_mode is not null then raise exception 'matrix_denied'; end if;
    -- Queued again under a new fence: the claim that follows renews the lapsed claim (any executor,
    -- any admission). The spent fence can never complete or publish.
    update atum.matrix_invocations set state='claimed',fence=gen_random_uuid(),expires_at=clock_timestamp(),
      requeues=requeues+1,resume_effect=p_input->>'effect',
      resume_tools=array(select jsonb_array_elements_text(p_input->'tools')),
      admission=null,lease_token=null
      where room=rid and event=eid and agent=a.principal;
  end if;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal;
  return jsonb_strip_nulls(jsonb_build_object('invocationId',i.fence,'state',i.state,'expiresAt',floor(extract(epoch from i.expires_at)*1000),
    'owner',p_owner,'payer',p_owner,'capability',case when p_app is null then 'local-hermes-turn' else 'app-turn' end,'executorId',ex,'agentPrincipal',a.principal,
    'agentDevice',e.device,'roomId',rid,'eventId',eid,'requestHash',h,'senderDevice',sender,
    'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when i.requeues>0 then jsonb_build_object('resume',jsonb_build_object('attempt',i.requeues,
      'effect',i.resume_effect,'tools',to_jsonb(i.resume_tools))) else '{}'::jsonb end ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end;
end $$$fn$;
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)')))
      not in ('0c9019791440e1fd6fb852374c8166ad','cfe6f279b071248adc44b9410191ea9f') then
    raise exception '0237 internal: the replaced participant body is not a reviewed one';
  end if;
end $migration$;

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
    case when i.requeues>0 then jsonb_build_object('resume',jsonb_build_object('attempt',i.requeues,
      'effect',i.resume_effect,'tools',to_jsonb(i.resume_tools))) else '{}'::jsonb end ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('capability','app-turn','appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end
    into result from atum.matrix_invocations i join atum.matrix_agents a on a.principal=i.agent
    where i.owner=p_owner and a.owner=p_owner and i.room=p_room and i.event=p_event and i.request_hash=p_request_hash
      and case when p_app is null then a.app_id is null and a.principal=v_agent else a.app_id=p_app end;
  return coalesce(result,'{"state":"unknown"}'::jsonb);
end $$;

commit;
