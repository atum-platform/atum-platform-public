-- Free room/day publication reservation on the existing 0200 policy row.
-- Matrix retries remain pinned to one actual device; no TTL steal of an ambiguous send.
begin;
alter table atum_private.matrix_group_room_policies
  add column notice_day date,
  add column notice_id uuid,
  add column notice_executor uuid,
  add column notice_agent uuid,
  add column notice_device text,
  add column notice_event text,
  add constraint matrix_group_notice_shape check (
    (notice_day is null and notice_id is null and notice_executor is null and
      notice_agent is null and notice_device is null and notice_event is null) or
    (notice_day is not null and notice_id is not null and notice_executor is not null and
      notice_agent is not null and notice_device is not null and length(notice_device) between 1 and 255 and
      (notice_event is null or (notice_event ~ '^\$[!-~]+$' and length(notice_event)<=1024)))
  );

create function atum.matrix_group_notice(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  op text:=p_input->>'operation'; ex uuid; today date; cap integer; used bigint;
  e atum.matrix_executors; a atum.matrix_agents; l atum_private.matrix_executor_leases;
  p atum_private.matrix_group_room_policies;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or op is null or op not in ('claim','published')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or coalesce(p_input->>'roomId','') !~ '^![!-~]+$' or length(p_input->>'roomId')>1024
    or coalesce(p_input->>'day','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','executorId','leaseToken','roomId','day','dailyTurns','publishedEvent'))
    or (op='claim' and (p_input ? 'publishedEvent' or jsonb_typeof(p_input->'dailyTurns') is distinct from 'number'
      or p_input->>'dailyTurns' !~ '^[0-9]{1,3}$'))
    or (op='published' and (p_input ? 'dailyTurns' or coalesce(p_input->>'publishedEvent','') !~ '^\$[!-~]+$'
      or length(p_input->>'publishedEvent')>1024))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner and kind='local'
    and state='active' and expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where principal=e.agent and owner=p_owner and app_id is null;
  if not found or atum_private.matrix_answering_fenced(a.principal) then raise exception 'matrix_denied'; end if;
  perform 1 from atum.assistants where principal=a.principal and owner_principal=p_owner and status='active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind='agent' and state='active';
  if not found then raise exception 'matrix_denied'; end if;
  today:=(clock_timestamp() at time zone 'UTC')::date;
  if p_input->>'day'<>today::text then return '{"version":1,"state":"not_paused"}'::jsonb; end if;

  -- Match 0200's lock order: policy before selected agent/lease before cap lock.
  if op='claim' then
    cap:=(p_input->>'dailyTurns')::integer;
    if cap not between 1 and 200 then raise exception 'matrix_invalid'; end if;
    -- Free requests must not fabricate unlimited policy rows for arbitrary rooms.
    if not exists(select 1 from atum.matrix_invocations where owner=p_owner and room=p_input->>'roomId') then
      return '{"version":1,"state":"not_paused"}'::jsonb;
    end if;
    insert into atum_private.matrix_group_room_policies(owner,room,daily_turns)
      values(p_owner,p_input->>'roomId',cap) on conflict(owner,room) do update set daily_turns=excluded.daily_turns;
  end if;
  select * into p from atum_private.matrix_group_room_policies
    where owner=p_owner and room=p_input->>'roomId' for update;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where principal=e.agent and owner=p_owner for update;
  select * into l from atum_private.matrix_executor_leases where agent=a.principal for update;
  if l.executor is distinct from ex or l.device is distinct from e.device or
    l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=clock_timestamp()
    then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.room-cap:'||p_owner::text||':'||p.room,0));
  -- Midnight may have passed while waiting for another transaction.
  if (clock_timestamp() at time zone 'UTC')::date<>today then
    return '{"version":1,"state":"not_paused"}'::jsonb;
  end if;
  if p.notice_day=today and p.notice_event is not null then
    if op='published' and p.notice_event is distinct from p_input->>'publishedEvent' then
      raise exception 'publication_conflict' using errcode='PT409';
    end if;
    return jsonb_build_object('version',1,'state','published','day',today,'eventId',p.notice_event);
  end if;
  if op='published' then
    if p.notice_day is distinct from today or p.notice_executor is distinct from ex or
      p.notice_agent is distinct from a.principal or p.notice_device is distinct from e.device
      then raise exception 'matrix_denied'; end if;
    update atum_private.matrix_group_room_policies set notice_event=p_input->>'publishedEvent'
      where owner=p_owner and room=p.room;
    return jsonb_build_object('version',1,'state','published','day',today,'eventId',p_input->>'publishedEvent');
  end if;
  select count(*) into used from atum.matrix_invocations where owner=p_owner and room=p.room and
    (group_budget_day=today or (group_budget_day is null and
      created_at>=today::timestamp at time zone 'UTC' and created_at<(today+1)::timestamp at time zone 'UTC'));
  if used<cap then return '{"version":1,"state":"not_paused"}'::jsonb; end if;
  if p.notice_day=today then
    if p.notice_executor is distinct from ex or p.notice_agent is distinct from a.principal or
      p.notice_device is distinct from e.device then return '{"version":1,"state":"busy"}'::jsonb; end if;
  else
    update atum_private.matrix_group_room_policies set notice_day=today,notice_id=gen_random_uuid(),
      notice_executor=ex,notice_agent=a.principal,notice_device=e.device,notice_event=null
      where owner=p_owner and room=p.room returning * into p;
  end if;
  return jsonb_build_object('version',1,'state','publish','owner',p_owner,'roomId',p.room,'day',today,'cap',cap,
    'executorId',ex,'agentPrincipal',a.principal,'agentUserId',a.matrix_user,'deviceId',e.device,
    'transactionId','atum-gd-'||encode(extensions.digest(p.notice_id::text,'sha256'),'hex'));
end $$;
revoke all on function atum.matrix_group_notice(uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_group_notice(uuid,jsonb) to service_role;
commit;
