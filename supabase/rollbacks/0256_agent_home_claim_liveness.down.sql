-- Roll back 0256 only after every 1.5 controller is stopped and no durable home exceeds
-- 512 MiB. Repeating this file is a no-op in behavior; a mixed or unreviewed body is refused.
begin;

do $$
declare home_hash text; participant_hash text;
begin
  home_hash:=md5((select prosrc from pg_proc where oid=to_regprocedure(
    'atum_private.cloud_agent_home_ref_valid(jsonb,uuid,uuid,bigint)')));
  participant_hash:=md5((select prosrc from pg_proc where oid=to_regprocedure(
    'atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)')));
  if (home_hash,participant_hash) not in (
    ('e1d27e7e5300c43560ae8b19676c2e1b','fe2b37f2d67fab875c4300c7cda9eef5'),
    ('aacbb2ab6af8cd12843f3128ceb84dd9','cfe6f279b071248adc44b9410191ea9f'))
  then raise exception 'unsafe_0256_rollback: authority body changed after review'; end if;
  if exists(select 1 from atum_private.cloud_agent_home where size_bytes>536870912)
    or exists(select 1 from atum_private.cloud_agent_home_history where size_bytes>536870912)
  then raise exception '0256 rollback refused: a durable home exceeds 512 MiB'; end if;
end $$;

do $$
declare target regclass; name text;
begin
  foreach target in array array['atum_private.cloud_agent_home'::regclass,'atum_private.cloud_agent_home_history'::regclass] loop
    select conname into name from pg_constraint where conrelid=target and contype='c'
      and pg_get_constraintdef(oid) ~ 'size_bytes.*(536870912|2147483648)';
    if name is null then raise exception 'unsafe_0256_rollback: home size constraint missing'; end if;
    execute format('alter table %s drop constraint %I',target,name);
  end loop;
end $$;
alter table atum_private.cloud_agent_home add constraint cloud_agent_home_size_bytes_check
  check (size_bytes between 0 and 536870912);
alter table atum_private.cloud_agent_home_history add constraint cloud_agent_home_history_size_bytes_check
  check (size_bytes between 0 and 536870912);

create or replace function atum_private.cloud_agent_home_ref_valid(p jsonb,p_owner uuid,p_agent uuid,p_generation bigint) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select atum_private.json_keys_exact(p,array['generation','manifestKey','manifestSha256','sizeBytes','imageDigest','configDigest','quiesced'])
    and atum_private.json_int(p->'generation',1,9007199254740991)=p_generation
    and p->>'manifestKey'='v1/'||p_owner::text||'/'||p_agent::text||'/generations/'||p_generation::text||'.manifest'
    and atum_private.json_text(p->'manifestSha256','^[a-f0-9]{64}$',64)
    and atum_private.json_int(p->'sizeBytes',0,536870912) is not null
    and atum_private.json_text(p->'imageDigest','^sha256:[a-f0-9]{64}$',71)
    and atum_private.json_text(p->'configDigest','^sha256:[a-f0-9]{64}$',71)
    and jsonb_typeof(p->'quiesced')='boolean'
$$;

create or replace function atum.matrix_participant_invocation(p_owner uuid,p_input jsonb,p_app uuid,p_version uuid) returns jsonb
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
end $$;

do $$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_agent_home_ref_valid(jsonb,uuid,uuid,bigint)'))) is distinct from 'aacbb2ab6af8cd12843f3128ceb84dd9'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)'))) is distinct from 'cfe6f279b071248adc44b9410191ea9f'
  then raise exception 'unsafe_0256_rollback: predecessor bodies were not restored'; end if;
end $$;

commit;
