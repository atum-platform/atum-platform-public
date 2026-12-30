-- 0244 one canonical room per app and per agent per owner (LA10, Contract 5:
-- spec/canonical-room/v1, vendored by atum-app #592; consumer compatibility is
-- atum-app issue #593). The owner-private lookup returns `room_id` in
-- atum.app_bot_status and `roomId` on every active top-level row of
-- atum.matrix_agents_projection (native and its mirrored browser read). Both are
-- the recorded canonical room or explicit null; null means no server-recorded
-- mapping and never triggers discovery, creation, or fallback. A missing field
-- is an incompatible response, not null.
--
-- Room values are exactly the contract's `^![!-9;-~]+:[!-~]+$`, 4..1,024 UTF-8
-- bytes. The legacy app-bot outcome input keeps its looser `min 3 + leading !`
-- check; only this canonical output requires a server-qualified room ID.
--
-- The authority enforces at most one canonical room per owner+app and per
-- owner+agent and nothing else. atum_private.canonical_room_record is the
-- internal record mechanism (service_role execute only; no HTTP route): who
-- records or moves a mapping, repair, backfill, cleanup, room creation, races,
-- retirement, and move behavior all remain deferred by Contract 5. The
-- controller/desktop record path is a later, separately gated change.
-- Rollback: supabase/rollbacks/0244_canonical_room_lookup.down.sql.
begin;

create table atum_private.canonical_rooms (
  owner uuid not null references atum.principals(id) on delete cascade,
  app_id uuid references atum_private.app_bots(app_id) on delete cascade,
  agent uuid references atum.principals(id) on delete cascade,
  room_id text not null,
  recorded_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  constraint canonical_rooms_one_key check ((app_id is null) <> (agent is null)),
  constraint canonical_rooms_room_id check (octet_length(room_id) between 4 and 1024
    and room_id ~ '^![!-9;-~]+:[!-~]+$')
);
create unique index canonical_rooms_owner_app on atum_private.canonical_rooms(owner,app_id) where app_id is not null;
create unique index canonical_rooms_owner_agent on atum_private.canonical_rooms(owner,agent) where agent is not null;
alter table atum_private.canonical_rooms enable row level security;
revoke all on atum_private.canonical_rooms from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- The internal record mechanism: validates the owner, the exact one-of key against
-- the owner's own binding, and the canonical room grammar, then upserts the single
-- row for that key. Callers own the policy; this function owns only the shape.
create function atum_private.canonical_room_record(p_owner uuid,p_app uuid,p_agent uuid,p_room text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_owner is null or (p_app is null)=(p_agent is null)
    or p_room is null or octet_length(p_room) not between 4 and 1024 or p_room !~ '^![!-9;-~]+:[!-~]+$' then
    raise exception 'canonical_room_invalid' using errcode='22023';
  end if;
  if not exists(select 1 from atum.principals p where p.id=p_owner and p.kind='human' and p.state='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  if p_app is not null then
    if not exists(select 1 from atum_private.app_bots b where b.app_id=p_app) then
      raise exception 'app_bot_unknown' using errcode='22023';
    end if;
    insert into atum_private.canonical_rooms(owner,app_id,agent,room_id) values(p_owner,p_app,null,p_room)
      on conflict (owner,app_id) where app_id is not null
      do update set room_id=excluded.room_id,updated_at=clock_timestamp();
  else
    if not exists(select 1 from atum.matrix_agents m
        where m.principal=p_agent and m.owner=p_owner and m.app_id is null) then
      raise exception 'matrix_denied' using errcode='42501';
    end if;
    insert into atum_private.canonical_rooms(owner,app_id,agent,room_id) values(p_owner,null,p_agent,p_room)
      on conflict (owner,agent) where agent is not null
      do update set room_id=excluded.room_id,updated_at=clock_timestamp();
  end if;
  return true;
end $$;
revoke all on function atum_private.canonical_room_record(uuid,uuid,uuid,text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum_private.canonical_room_record(uuid,uuid,uuid,text) to service_role;

-- 0223's body plus the canonical app mapping. The added value is the recorded
-- room or null; nothing else in the profile envelope changes.
create or replace function atum.app_bot_status(p_principal uuid,p_slug text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; bot jsonb; c atum_private.app_bot_consents; link jsonb;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active')
    then raise exception 'matrix_denied' using errcode='42501'; end if;
  select x into bot from jsonb_array_elements(atum.app_bot_catalog(p_principal)) x where x->>'slug'=p_slug;
  select * into c from atum_private.app_bot_consents where principal=p_principal and app_id=b.app_id;
  link:=atum.matrix_app_connection_state(p_principal,b.app_id);
  return jsonb_build_object('profile','atum.app-bot-status/1','bot',bot,
    'consent',jsonb_build_object(
      'state',case
        when c.principal is null or c.disclosure_version<>b.disclosure_version then 'required'
        when c.revoked_at is not null then 'revoked' else 'accepted' end,
      'disclosure_version',b.disclosure_version,
      'locale',case when c.revoked_at is null and c.disclosure_version=b.disclosure_version then c.locale else null end,
      'accepted_at',case when c.disclosure_version=b.disclosure_version then c.accepted_at else null end),
    'link',jsonb_build_object('state',coalesce(link->>'state','never_linked'),
      'ready',coalesce(link->>'readiness'='ready',false),
      'available',coalesce((link->>'available')::boolean,false)),
    'room_id',(select r.room_id from atum_private.canonical_rooms r where r.owner=p_principal and r.app_id=b.app_id));
end $$;
revoke all on function atum.app_bot_status(uuid,text) from public,anon,authenticated;
grant execute on function atum.app_bot_status(uuid,text) to service_role;

-- 0179's body plus the canonical agent mapping on every active top-level row.
-- Nested retired_agents tombstones stay untouched: they never gain a mapping
-- and are never active targets.
create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; result jsonb := '[]'; tombstones jsonb; item jsonb; binding atum.matrix_agents;
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(atum_private.assistant_owner_projection(s)
      || jsonb_build_object('principal',s.principal,'matrixUser',m.matrix_user)
      order by s.created_at,s.id),'[]'::jsonb)
    into tombstones
    from atum.assistants s join atum.matrix_agents m on m.principal=s.principal
      and m.owner=p_owner and m.app_id is null
    where s.owner_principal=p_owner and s.status='retired' and not s.is_default;
  for a in select s.* from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
    where s.owner_principal=p_owner and s.status='active' order by s.is_default desc,s.created_at,s.id loop
    a := atum_private.matrix_owned_assistant(p_owner,a.id);
    select * into binding from atum.matrix_agents where principal=a.principal and owner=p_owner;
    item := atum_private.assistant_owner_projection(a)
      || jsonb_build_object('principal',a.principal,'matrixUser',binding.matrix_user,
        'agentPrincipal',a.principal,'answering',coalesce(binding.answering_mode,'local'),
        'answeringChangedAt',case when binding.answering_mode_changed_at is null then null
          else floor(extract(epoch from binding.answering_mode_changed_at)*1000) end,
        'roomId',(select r.room_id from atum_private.canonical_rooms r where r.owner=p_owner and r.agent=a.principal));
    if a.is_default then item := item || jsonb_build_object('retired_agents',tombstones); end if;
    result := result || jsonb_build_array(item);
  end loop;
  return result;
end $$;
revoke all on function atum.matrix_agents_projection(uuid) from public,anon,authenticated;
grant execute on function atum.matrix_agents_projection(uuid) to service_role;

commit;
