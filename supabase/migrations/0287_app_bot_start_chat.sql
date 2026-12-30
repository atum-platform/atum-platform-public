-- Generic app Start chat (spec/canonical-room/v1.1). The native client may
-- propose one already-created plain DM, but only the Shell may call this RPC,
-- and only after it has verified the candidate through Synapse. The database
-- resolves the app and published bot, freezes request replay, inserts when no
-- winner exists, and compare-and-swaps an exact dead mapping only after the
-- Shell has proved the old room invalid and the candidate valid.
-- Rollback: supabase/rollbacks/0287_app_bot_start_chat.down.sql.
begin;

create table atum_private.app_bot_start_requests (
  owner uuid not null references atum.principals(id) on delete cascade,
  request_id uuid not null,
  slug text not null check (slug ~ '^[a-z][a-z0-9_-]{0,63}$'),
  app_id uuid references atum.apps(id) on delete restrict,
  state text not null check (state in ('create','ready','unavailable')),
  reason text check (reason in ('app_unavailable','bot_unavailable','not_published')),
  bot_user_id text,
  candidate_room_id text,
  resolved_room_id text,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner,request_id),
  constraint app_bot_start_requests_bot_user_shape check (
    bot_user_id is null or (
      octet_length(bot_user_id) between 4 and 1024
      and bot_user_id ~ '^@[!-9;-~]+:[!-~]+$'
    )
  ),
  constraint app_bot_start_requests_candidate_shape check (
    candidate_room_id is null or (
      octet_length(candidate_room_id) between 4 and 1024
      and candidate_room_id ~ '^![!-9;-~]+:[!-~]+$'
    )
  ),
  constraint app_bot_start_requests_resolved_shape check (
    resolved_room_id is null or (
      octet_length(resolved_room_id) between 4 and 1024
      and resolved_room_id ~ '^![!-9;-~]+:[!-~]+$'
    )
  ),
  constraint app_bot_start_requests_state_shape check (
    (state='unavailable' and reason is not null and bot_user_id is null
      and candidate_room_id is null and resolved_room_id is null)
    or (state='create' and reason is null and app_id is not null and bot_user_id is not null
      and candidate_room_id is null and resolved_room_id is null)
    or (state='ready' and reason is null and app_id is not null and bot_user_id is not null
      and resolved_room_id is not null)
  )
);
create index app_bot_start_requests_retention_idx
  on atum_private.app_bot_start_requests(updated_at,owner,request_id);
alter table atum_private.app_bot_start_requests enable row level security;
revoke all on atum_private.app_bot_start_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create table atum_private.canonical_room_replacements (
  owner uuid not null,
  app_id uuid not null references atum.apps(id) on delete restrict,
  request_id uuid not null,
  prior_room_id text not null check (octet_length(prior_room_id) between 4 and 1024
    and prior_room_id ~ '^![!-9;-~]+:[!-~]+$'),
  replacement_room_id text not null check (octet_length(replacement_room_id) between 4 and 1024
    and replacement_room_id ~ '^![!-9;-~]+:[!-~]+$'),
  replaced_at timestamptz not null default clock_timestamp(),
  primary key(owner,app_id,request_id),
  constraint canonical_room_replacements_request_fk foreign key(owner,request_id)
    references atum_private.app_bot_start_requests(owner,request_id) on delete cascade,
  constraint canonical_room_replacements_changed check (prior_room_id<>replacement_room_id)
);
alter table atum_private.canonical_room_replacements enable row level security;
revoke all on atum_private.canonical_room_replacements
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- One private source of current app/version/bot availability. A second-phase
-- candidate commit calls it again; the first response never authorizes a later
-- write after the app or bot becomes unavailable.
create function atum_private.app_bot_start_availability(p_principal uuid,p_slug text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare app_row atum.apps; bot_row atum_private.app_bots; device_row atum_private.app_bot_devices;
begin
  select * into app_row from atum.apps a where a.slug=p_slug;
  if not found then return jsonb_build_object('state','unavailable','reason','not_published'); end if;
  if app_row.status<>'active' then
    return jsonb_build_object('state','unavailable','reason','app_unavailable');
  end if;
  if app_row.active_version_id is null or not exists (
    select 1 from atum.app_versions v where v.id=app_row.active_version_id and v.app_id=app_row.id
      and v.status='approved' and v.conformance_status='passed'
  ) then return jsonb_build_object('state','unavailable','reason','not_published'); end if;
  select * into bot_row from atum_private.app_bots b where b.app_id=app_row.id and b.slug=p_slug;
  if not found or bot_row.matrix_user is null
    or octet_length(bot_row.matrix_user) not between 4 and 1024
    or bot_row.matrix_user !~ '^@[!-9;-~]+:[!-~]+$' then
    return jsonb_build_object('state','unavailable','reason','not_published');
  end if;
  if bot_row.state='acceptance' and not p_principal=any(bot_row.acceptance_principals) then
    return jsonb_build_object('state','unavailable','reason','app_unavailable');
  end if;
  select * into device_row from atum_private.app_bot_devices d
  where d.app_id=bot_row.app_id and d.generation=bot_row.device_generation;
  if bot_row.state not in ('active','acceptance') or not found or device_row.published_at is null
    or bot_row.lease_expires_at is null or bot_row.lease_expires_at<=clock_timestamp()
    or bot_row.session_state='reconciling' then
    return jsonb_build_object('state','unavailable','reason','bot_unavailable');
  end if;
  return jsonb_build_object('state','available','appId',app_row.id,'botUserId',bot_row.matrix_user);
end $$;
revoke all on function atum_private.app_bot_start_availability(uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum.app_bot_start(
  p_principal uuid,
  p_slug text,
  p_request uuid,
  p_room text default null,
  p_replace_room text default null
)
returns jsonb
language plpgsql
security definer
set search_path=pg_catalog,pg_temp
as $$
declare
  request_row atum_private.app_bot_start_requests;
  availability jsonb;
  resolved_app uuid;
  resolved_bot text;
  canonical_room text;
  replaced integer:=0;
begin
  if p_principal is null or p_request is null or p_slug is null
    or p_slug !~ '^[a-z][a-z0-9_-]{0,63}$'
    or p_room is not null and (
      octet_length(p_room) not between 4 and 1024
      or p_room !~ '^![!-9;-~]+:[!-~]+$'
    ) or p_replace_room is not null and (
      p_room is null or p_replace_room=p_room
      or octet_length(p_replace_room) not between 4 and 1024
      or p_replace_room !~ '^![!-9;-~]+:[!-~]+$'
    ) then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  if not exists (
    select 1 from atum.principals p
    where p.id=p_principal and p.kind='human' and p.state='active'
  ) then
    raise exception 'matrix_denied' using errcode='42501';
  end if;

  -- Unavailable is terminal for one request UUID. Create/ready always re-read
  -- current app and bot availability, including the verified second phase.
  select * into request_row
  from atum_private.app_bot_start_requests r
  where r.owner=p_principal and r.request_id=p_request
  for update;
  if found and request_row.slug<>p_slug then
    raise exception 'app_bot_start_request_conflict' using errcode='PT409';
  end if;
  if found then
    if request_row.state='unavailable' then
      return jsonb_build_object('state','unavailable','reason',request_row.reason);
    end if;
  else
    availability:=atum_private.app_bot_start_availability(p_principal,p_slug);
    if availability->>'state'='unavailable' then
      insert into atum_private.app_bot_start_requests(
        owner,request_id,slug,app_id,state,reason
      ) values(
        p_principal,p_request,p_slug,null,'unavailable',availability->>'reason'
      ) on conflict(owner,request_id) do nothing;
    else
      resolved_app:=(availability->>'appId')::uuid;
      resolved_bot:=availability->>'botUserId';
      select r.room_id into canonical_room from atum_private.canonical_rooms r
      where r.owner=p_principal and r.app_id=resolved_app;
      insert into atum_private.app_bot_start_requests(
        owner,request_id,slug,app_id,state,bot_user_id,resolved_room_id
      ) values(
        p_principal,p_request,p_slug,resolved_app,
        case when canonical_room is null then 'create' else 'ready' end,
        resolved_bot,canonical_room
      ) on conflict(owner,request_id) do nothing;
    end if;

    select * into request_row
    from atum_private.app_bot_start_requests r
    where r.owner=p_principal and r.request_id=p_request
    for update;
    if request_row.slug<>p_slug then
      raise exception 'app_bot_start_request_conflict' using errcode='PT409';
    end if;
    if request_row.state='unavailable' then return jsonb_build_object(
      'state','unavailable','reason',request_row.reason); end if;
  end if;

  availability:=atum_private.app_bot_start_availability(p_principal,p_slug);
  if availability->>'state'='unavailable' then return availability; end if;
  resolved_app:=(availability->>'appId')::uuid;
  resolved_bot:=availability->>'botUserId';
  if resolved_app<>request_row.app_id or resolved_bot<>request_row.bot_user_id then
    raise exception 'app_bot_start_request_conflict' using errcode='PT409';
  end if;
  select r.room_id into canonical_room from atum_private.canonical_rooms r
  where r.owner=p_principal and r.app_id=request_row.app_id;

  if p_room is null then
    update atum_private.app_bot_start_requests set
      state=case when canonical_room is null then 'create' else 'ready' end,
      candidate_room_id=case when canonical_room is null then null else candidate_room_id end,
      resolved_room_id=canonical_room,updated_at=clock_timestamp()
    where owner=p_principal and request_id=p_request;
    return case when canonical_room is null
      then jsonb_build_object('state','create','botUserId',resolved_bot)
      else jsonb_build_object('state','ready','roomId',canonical_room,'botUserId',resolved_bot) end;
  end if;

  if request_row.candidate_room_id is not null and request_row.candidate_room_id<>p_room then
    raise exception 'app_bot_start_request_conflict' using errcode='PT409';
  end if;
  if p_replace_room is not null then
    if request_row.state<>'ready' or request_row.resolved_room_id<>p_replace_room then
      raise exception 'app_bot_start_request_conflict' using errcode='PT409';
    end if;
    update atum_private.canonical_rooms set room_id=p_room,updated_at=clock_timestamp()
    where owner=p_principal and app_id=request_row.app_id and room_id=p_replace_room;
    get diagnostics replaced=row_count;
    if replaced=1 then
      insert into atum_private.canonical_room_replacements(
        owner,app_id,request_id,prior_room_id,replacement_room_id
      ) values(p_principal,request_row.app_id,p_request,p_replace_room,p_room);
    end if;
  elsif canonical_room is null then
    insert into atum_private.canonical_rooms(owner,app_id,agent,room_id)
    values(p_principal,request_row.app_id,null,p_room)
    on conflict(owner,app_id) where app_id is not null do nothing;
  end if;
  select r.room_id into canonical_room from atum_private.canonical_rooms r
  where r.owner=p_principal and r.app_id=request_row.app_id;
  if canonical_room is null then
    raise exception 'app_bot_start_request_conflict' using errcode='PT409';
  end if;

  update atum_private.app_bot_start_requests
  set state='ready',candidate_room_id=p_room,resolved_room_id=canonical_room,
    updated_at=clock_timestamp()
  where owner=p_principal and request_id=p_request;
  return jsonb_build_object('state','ready','roomId',canonical_room,
    'botUserId',resolved_bot);
end $$;
revoke all on function atum.app_bot_start(uuid,text,uuid,text,text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.app_bot_start(uuid,text,uuid,text,text) to service_role;

create function atum.prune_app_bot_start_requests(
  p_retention interval default interval '30 days',p_limit integer default 500
) returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare purged integer;
begin
  if p_retention<interval '1 day' or p_retention>interval '365 days'
    or p_limit not between 1 and 5000 then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  with doomed as (
    select r.owner,r.request_id from atum_private.app_bot_start_requests r
    where r.updated_at<clock_timestamp()-p_retention
    order by r.updated_at,r.owner,r.request_id limit p_limit for update skip locked
  ),gone as (
    delete from atum_private.app_bot_start_requests r using doomed d
    where r.owner=d.owner and r.request_id=d.request_id returning 1
  ) select count(*)::integer into purged from gone;
  return purged;
end $$;
revoke all on function atum.prune_app_bot_start_requests(interval,integer)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.prune_app_bot_start_requests(interval,integer) to service_role;

commit;
