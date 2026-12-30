begin;
drop function atum.agent_runtime_agent_profiles(text,jsonb);
drop function atum.agent_runtime_google_confirm(text,bigint);
drop function atum.agent_runtime_google_prepare(text);
drop function atum.agent_runtime_file_operation(text,jsonb);
drop function atum_private.agent_runtime_google_confirm(text,bigint);
drop function atum_private.agent_runtime_google_prepare(text);
drop function atum_private.agent_runtime_google_refusal(uuid,uuid);
drop function atum_private.agent_runtime_file_operation(text,jsonb);
drop function atum_private.agent_runtime_host_term(text);
-- Restore exact predecessor bodies; CREATE OR REPLACE retains ACLs.
create or replace function atum_private.cloud_controller_assistant(p_controller uuid,p_executor uuid,p_credential_digest text)
returns atum.assistants language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; v_owner uuid; v_agent uuid; v_id uuid; a atum.assistants;
begin
  -- Lock order: the owner serial first, as every controller function since 0159 (advisory
  -- lock, then the owner principal FOR SHARE), then the assistant row, and only then the
  -- binding's enrollment and executor share locks. Retire (0146: assistant, then executors)
  -- and owner suspension (0153: principal, then executors) take them in that order, so an
  -- agent reading or writing its instructions can never deadlock either. A controller that
  -- does not hold the executor finds no enrollment and is refused before any row lock.
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=p_executor and controller=p_controller))
  then raise exception 'matrix_denied'; end if;
  select owner,agent into v_owner,v_agent from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud';
  if v_agent is null then raise exception 'matrix_denied'; end if;
  select id into v_id from atum.assistants where owner_principal=v_owner and principal=v_agent;
  if v_id is null then raise exception 'matrix_not_found'; end if;
  -- matrix_not_found for a retired assistant, checked before the executor retiring stopped.
  a := atum_private.matrix_owned_assistant(v_owner,v_id);
  b := atum.cloud_controller_mas_binding(p_controller,p_executor,p_credential_digest);
  if b->>'kind' is distinct from 'cloud' or (b->>'ownerPrincipal')::uuid is distinct from v_owner
    or (b->>'agentPrincipal')::uuid is distinct from v_agent then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor and x.owner=e.owner
    where e.executor=p_executor and e.controller=p_controller and e.kind='cloud' and e.agent=v_agent
      and e.state='active' and e.trust='trusted' and x.state='active' and x.expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  return a;
end $$;

create or replace function atum.cloud_controller_room_cursors(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; item jsonb; v_now timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'operation' not in ('read','write')
    or p_input->>'executorId' is distinct from p_executor::text
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','cursors'))
    or (p_input->>'operation'='read' and p_input ? 'cursors')
    or (p_input->>'operation'='write' and (not (p_input ? 'cursors') or jsonb_typeof(p_input->'cursors')<>'array'
      or jsonb_array_length(p_input->'cursors')>100)) then
    raise exception 'matrix_invalid';
  end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where controller=p_controller and executor=p_executor for share;
  select * into x from atum.matrix_executors where id=p_executor and owner=e.owner for share;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' or e.agent is null
    or not atum_private.matrix_executor_serving(x.state,x.session_id,x.expires_at,x.updated_at,v_now) then raise exception 'matrix_denied'; end if;

  if p_input->>'operation'='read' then
    return jsonb_build_object('profile','atum.cloud-room-cursors/1','cursors',coalesce((
      select jsonb_agg(jsonb_build_object('roomId',c.room,'cursor',c.cursor) order by c.room)
      from (select room,cursor from atum_private.cloud_room_cursors
        where owner=e.owner and agent=e.agent order by updated_at desc,room limit 1000) c),'[]'::jsonb));
  end if;
  if (select count(*)<>count(distinct value->>'roomId') from jsonb_array_elements(p_input->'cursors')) then
    raise exception 'matrix_invalid';
  end if;
  for item in select value from jsonb_array_elements(p_input->'cursors') loop
    if jsonb_typeof(item)<>'object' or exists(select 1 from jsonb_object_keys(item) k where k not in ('roomId','cursor'))
      or not (item ?& array['roomId','cursor']) or octet_length(coalesce(item->>'roomId','')) not between 2 and 1024
      or coalesce(item->>'roomId','') !~ '^![!-~]+$'
      or jsonb_typeof(item->'cursor')<>'number' or coalesce(item->>'cursor','') !~ '^(0|[1-9][0-9]{0,15})$'
      or (item->>'cursor')::numeric>9007199254740991 then raise exception 'matrix_invalid'; end if;
    insert into atum_private.cloud_room_cursors(agent,owner,room,cursor,updated_at)
      values(e.agent,e.owner,item->>'roomId',(item->>'cursor')::bigint,v_now)
      on conflict(agent,room) do update set cursor=excluded.cursor,updated_at=excluded.updated_at
        where atum_private.cloud_room_cursors.cursor<excluded.cursor;
  end loop;
  return jsonb_build_object('profile','atum.cloud-room-cursors/1','saved',true);
end $$;

create or replace function atum.cloud_controller_access(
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

create or replace function atum.cloud_controller_daily_cap_notice(
  p_controller uuid, p_credential_digest text, p_executor uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  e atum_private.cloud_enrollments;
  x atum.matrix_executors;
  a atum.matrix_agents;
  v_op text;
  v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' then raise exception 'matrix_invalid'; end if;
  v_op := p_input->>'operation';
  if p_input->>'profile' is distinct from 'atum.daily-cap-notice/1'
    or p_input->>'executorId' is distinct from p_executor::text then
    raise exception 'matrix_invalid';
  end if;
  if v_op = 'claim' then
    if not atum_private.json_keys_exact(p_input, array['executorId','operation','profile','claimToken'])
      or not atum_private.json_uuid(p_input->'claimToken') then
      raise exception 'matrix_invalid';
    end if;
  elsif v_op = 'published' then
    if not atum_private.json_keys_exact(p_input, array['executorId','operation','profile','claimToken','noticeKey','publishedEvent'])
      or not atum_private.json_uuid(p_input->'claimToken')
      or not atum_private.json_text(p_input->'noticeKey', '^daily-cap-notice:[0-9a-fA-F-]{36}:[0-9]{4}-[0-9]{2}-[0-9]{2}:eighty_percent$', 200)
      or not atum_private.json_text(p_input->'publishedEvent', '^\$[!-~]+$', 1024) then
      raise exception 'matrix_invalid';
    end if;
  else
    raise exception 'matrix_invalid';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor = p_executor and controller = p_controller)) then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;
  select * into e from atum_private.cloud_enrollments
    where executor = p_executor and controller = p_controller for share;
  select * into x from atum.matrix_executors
    where id = p_executor and owner = e.owner for share;
  if e.id is null or e.kind <> 'cloud' or e.agent is null
    or e.state <> 'active' or e.trust <> 'trusted'
    or x.id is null or x.state <> 'active' or x.expires_at <= clock_timestamp() then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;
  select * into a from atum.matrix_agents
    where principal = e.agent and owner = e.owner and app_id is null;
  if not found then raise exception 'matrix_denied' using detail = 'not_eligible'; end if;
  if v_op = 'claim' then
    v_result := atum_private.matrix_model_daily_notice_claim(e.owner, e.agent, (p_input->>'claimToken')::uuid);
  else
    v_result := atum_private.matrix_model_daily_notice_published(e.owner, e.agent,
      p_input->>'noticeKey', p_input->>'publishedEvent', (p_input->>'claimToken')::uuid);
  end if;
  return jsonb_build_object('profile', 'atum.daily-cap-notice/1') || v_result;
end
$$;
commit;
