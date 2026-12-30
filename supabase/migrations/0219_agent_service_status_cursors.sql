-- Step B of the cloud-primary/Mac-standby plan: the owner can distinguish a silent
-- cloud service from an explicit refusal, and a replacement controller resumes each
-- room from the last complete scan rather than from its empty local disk.
--
-- The cloud lease body is exactly 0214's reviewed body. It moves behind a private
-- inner function so the public wrapper can record only classified, counted outcomes
-- after that body returns. Calls that raise roll back; not_eligible, local_answering,
-- and undeclared releases deliberately write no presence.
--
-- Rollback: supabase/rollbacks/0219_agent_service_status_cursors.down.sql.
begin;

do $$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_lease(uuid,jsonb)')))
      is distinct from 'a0a7ced681929f6ba7126f91ea8c7225' then
    raise exception '0219 refused: cloud_controller_lease is not 0214''s reviewed body';
  end if;
end $$;

create table atum_private.cloud_presence (
  agent uuid primary key references atum.principals(id) on delete restrict,
  owner uuid not null references atum.principals(id) on delete restrict,
  seen_at timestamptz not null,
  present_since timestamptz not null,
  outcome text not null check (outcome in ('granted','blocked','boundary_wait','stale_term','refused','released')),
  reason text check (reason is null or reason ~ '^[a-z][a-z0-9_]{0,63}$'),
  check ((outcome='refused' and reason is not null)
      or (outcome='released' and reason is not null and reason in ('deploy','migration'))
      or (outcome not in ('refused','released') and reason is null))
);
create index cloud_presence_owner_agent on atum_private.cloud_presence(owner,agent);
alter table atum_private.cloud_presence enable row level security;
revoke all on atum_private.cloud_presence from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create table atum_private.cloud_room_cursors (
  agent uuid not null references atum.principals(id) on delete restrict,
  owner uuid not null references atum.principals(id) on delete restrict,
  room text not null check (octet_length(room) between 2 and 1024 and room ~ '^![!-~]+$'),
  cursor bigint not null check (cursor between 0 and 9007199254740991),
  updated_at timestamptz not null,
  primary key (agent,room)
);
create index cloud_room_cursors_owner_agent on atum_private.cloud_room_cursors(owner,agent);
alter table atum_private.cloud_room_cursors enable row level security;
revoke all on atum_private.cloud_room_cursors from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- 0214's body, unchanged. Its prosrc hash remains the migration guard and moves with it.
create function atum_private.cloud_controller_lease_inner(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; r jsonb; access jsonb; old_token uuid; new_token uuid;
  v_generation bigint; readiness jsonb:=p_input->'readiness';
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('acquire','release')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or (p_input->>'operation'='acquire' and (readiness is null or jsonb_typeof(readiness)<>'object'
      or coalesce(readiness->>'runtimeRevision','') !~ '^[a-f0-9]{10,64}$'
      or jsonb_typeof(readiness->'capabilities')<>'array' or coalesce((readiness->>'definitionRevision')::integer,0)<1
      or (readiness ? 'agentConversation' and readiness->'agentConversation' is distinct from 'true'::jsonb)
      or exists(select 1 from jsonb_object_keys(readiness) k where k not in ('runtimeRevision','capabilities','definitionRevision','agentConversation'))))
    or (p_input->>'operation'='release' and coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F-]{36}$')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','readiness','leaseToken'))
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  -- 0214: one writer per answering mode. A cloud term exists only for an agent that answers in the cloud.
  if p_input->>'operation'='acquire' and not exists(select 1 from atum.matrix_agents m where m.principal=e.agent and m.answering_mode='cloud') then
    delete from atum_private.matrix_executor_leases l where l.agent=e.agent and l.executor=e.executor;
    delete from atum_private.cloud_file_lease_attestations a where a.agent=e.agent and a.executor=e.executor;
    return jsonb_build_object('held',false,'reason','local_answering');
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then return jsonb_build_object('held',false,'reason',coalesce(access->>'reason','entitlement_required')); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then return jsonb_build_object('held',false,'reason','consent_required'); end if;
  if p_input->>'operation'='acquire' and not exists(select 1 from atum_private.cloud_runtime_revisions v
      where v.active and v.revision=readiness->>'runtimeRevision' and v.capabilities=readiness->'capabilities'
        and v.definition_revision=(readiness->>'definitionRevision')::integer)
  then return jsonb_build_object('held',false,'reason','upgrade_required'); end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  if x.state<>'active' or x.expires_at<=clock_timestamp() then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select token into old_token from atum_private.matrix_executor_leases where agent=e.agent for share;
  r:=atum_private.matrix_executor_lease_selected(e.owner,jsonb_strip_nulls(jsonb_build_object('operation',p_input->>'operation','executorId',e.executor,'protocol',2,'leaseToken',p_input->>'leaseToken')),true,readiness);
  if p_input->>'operation'='release' then
    if not exists(select 1 from atum_private.matrix_executor_leases l where l.agent=e.agent and l.executor=e.executor
        and l.token=(p_input->>'leaseToken')::uuid) then
      delete from atum_private.cloud_file_lease_attestations a where a.agent=e.agent and a.executor=e.executor
        and a.lease_token=(p_input->>'leaseToken')::uuid;
    end if;
    return r;
  end if;
  if r->>'held'<>'true' then return r; end if;
  new_token:=(r->>'leaseToken')::uuid;
  insert into atum_private.cloud_file_lease_attestations(agent,executor,lease_token,runtime_revision,definition_revision,capabilities)
    values(e.agent,e.executor,new_token,readiness->>'runtimeRevision',(readiness->>'definitionRevision')::integer,readiness->'capabilities')
    on conflict(agent) do update set executor=excluded.executor,lease_token=excluded.lease_token,runtime_revision=excluded.runtime_revision,
      definition_revision=excluded.definition_revision,capabilities=excluded.capabilities,attested_at=clock_timestamp();
  return r;
end $$;

create function atum_private.cloud_presence_record(p_owner uuid,p_agent uuid,p_outcome text,p_reason text) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_now timestamptz:=clock_timestamp();
begin
  if p_owner is null or p_agent is null or p_outcome not in ('granted','blocked','boundary_wait','stale_term','refused','released')
    or p_reason is not null and p_reason !~ '^[a-z][a-z0-9_]{0,63}$'
    or (p_outcome='refused' and p_reason is null)
    or (p_outcome='released' and coalesce(p_reason not in ('deploy','migration'),true))
    or (p_outcome not in ('refused','released') and p_reason is not null) then
    raise exception 'matrix_invalid';
  end if;
  insert into atum_private.cloud_presence(agent,owner,seen_at,present_since,outcome,reason)
    values(p_agent,p_owner,v_now,v_now,p_outcome,p_reason)
    on conflict(agent) do update set
      owner=excluded.owner,
      present_since=case when atum_private.cloud_presence.seen_at
          + case when atum_private.cloud_presence.outcome='released' then interval '10 minutes' else interval '150 seconds' end
          < excluded.seen_at
        then excluded.seen_at else atum_private.cloud_presence.present_since end,
      seen_at=excluded.seen_at,outcome=excluded.outcome,reason=excluded.reason;
end $$;

create or replace function atum.cloud_controller_lease(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; e atum_private.cloud_enrollments; v_outcome text; v_reason text; access jsonb; v_owner uuid;
  v_declared_release_matches boolean:=false;
begin
  if p_input ? 'reason' and (p_input->>'operation'<>'release' or jsonb_typeof(p_input->'reason')<>'string'
      or p_input->>'reason' not in ('deploy','migration')) then
    raise exception 'matrix_invalid';
  end if;
  -- matrix_executor_lease_selected deliberately returns {held:false} for every release, including
  -- a stale token. Capture current ownership before the byte-frozen inner function deletes it so
  -- only the actual holder can extend the declared deploy/migration grace. Take the same owner
  -- transaction lock as the inner function first: without it, a replacement acquire could commit
  -- between this check and the release and turn an erstwhile-current token into a stale one.
  if p_input->>'operation'='release' and p_input ? 'reason'
      and coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F-]{36}$'
      and coalesce(p_input->>'leaseToken','') ~ '^[0-9a-fA-F-]{36}$' then
    select ce.owner into v_owner from atum_private.cloud_enrollments ce
      where ce.controller=p_controller and ce.executor=(p_input->>'executorId')::uuid;
    if v_owner is not null then
      perform atum_private.cloud_owner_serial(v_owner);
      select exists(
        select 1 from atum_private.cloud_enrollments ce
      join atum_private.matrix_executor_leases l on l.agent=ce.agent and l.executor=ce.executor
      where ce.controller=p_controller and ce.executor=(p_input->>'executorId')::uuid
        and l.token=(p_input->>'leaseToken')::uuid
      ) into v_declared_release_matches;
    end if;
  end if;
  r:=atum_private.cloud_controller_lease_inner(p_controller,p_input-'reason');
  select * into e from atum_private.cloud_enrollments
    where executor=case when coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F-]{36}$' then (p_input->>'executorId')::uuid end
      and controller=p_controller;
  if not found or e.kind<>'cloud' then return r; end if;

  if p_input->>'operation'='release' and p_input ? 'reason' and v_declared_release_matches
      and r='{"held":false}'::jsonb then
    v_outcome:='released'; v_reason:=p_input->>'reason';
  elsif p_input->>'operation'='acquire' and r->>'held'='true' then
    v_outcome:='granted';
  elsif p_input->>'operation'='acquire' and r->>'reason'='stale_term' then
    v_outcome:='stale_term';
  elsif p_input->>'operation'='acquire' and not (r ? 'reason') and r ? 'until' then
    if exists(select 1 from atum.matrix_agents m where m.principal=e.agent and m.answering_boundary>clock_timestamp())
      then v_outcome:='boundary_wait'; else v_outcome:='blocked'; end if;
  elsif p_input->>'operation'='acquire' and r->>'reason' in ('consent_required','upgrade_required','entitlement_required') then
    v_outcome:='refused'; v_reason:=r->>'reason';
  elsif p_input->>'operation'='acquire' and r ? 'reason' then
    access:=atum.cloud_entitlement(e.owner);
    if access->>'effective'='none' and access->>'reason'=r->>'reason' then
      v_outcome:='refused'; v_reason:=r->>'reason';
    end if;
  end if;
  if v_outcome is not null then perform atum_private.cloud_presence_record(e.owner,e.agent,v_outcome,v_reason); end if;
  return r;
end $$;

-- The owner read and a later failover admission use this same deadline definition.
create function atum_private.cloud_presence_deadline(p_agent uuid) returns timestamptz
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select p.seen_at + case when p.outcome='released' then interval '10 minutes' else interval '150 seconds' end
  from atum_private.cloud_presence p where p.agent=p_agent;
$$;

create function atum.agent_service_status(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; p atum_private.cloud_presence; access jsonb; v_now timestamptz;
  v_deadline timestamptz; v_anchor timestamptz; v_state text; v_reason text;
begin
  if p_owner is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner and principal=p_agent and app_id is null for share;
  if not found or a.answering_mode<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  access:=atum.cloud_entitlement(p_owner);
  v_now:=clock_timestamp();
  select * into p from atum_private.cloud_presence where agent=p_agent and owner=p_owner;
  select coalesce(a.answering_mode_changed_at,min(e.updated_at),v_now) into v_anchor
    from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent and e.kind='cloud';
  v_deadline:=coalesce(atum_private.cloud_presence_deadline(p_agent),v_anchor+interval '150 seconds');

  if access->>'effective'='none' then
    v_state:='refused'; v_reason:=coalesce(access->>'reason','entitlement_required');
  elsif v_now>v_deadline then
    v_state:='server_down';
  elsif p.outcome='refused' then
    v_state:='refused'; v_reason:=p.reason;
  else
    v_state:='working';
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'profile','atum.agent-service-status/1','agentPrincipal',p_agent,'state',v_state,
    'asOf',floor(extract(epoch from v_now)*1000),
    'presentSince',case when p.present_since is null then null else floor(extract(epoch from p.present_since)*1000) end,
    'serverDownSince',case when v_state='server_down' then floor(extract(epoch from v_deadline)*1000) end,
    'reason',v_reason));
end $$;

create function atum.cloud_controller_room_cursors(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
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
    or x.state<>'active' or x.expires_at<=v_now then raise exception 'matrix_denied'; end if;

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

revoke all on function atum_private.cloud_controller_lease_inner(uuid,jsonb),
  atum_private.cloud_presence_record(uuid,uuid,text,text),atum_private.cloud_presence_deadline(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_lease(uuid,jsonb),atum.agent_service_status(uuid,uuid),
  atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_lease(uuid,jsonb),atum.agent_service_status(uuid,uuid),
  atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb) to service_role;

commit;
