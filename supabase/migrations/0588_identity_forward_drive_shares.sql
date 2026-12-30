begin;

create table atum_private.drive_share_grants (
  id uuid primary key default gen_random_uuid(),
  grantor uuid not null references atum.principals(id),
  recipient uuid not null references atum.principals(id),
  resource jsonb not null check (atum_private.company_drive_resource_valid(resource)),
  item_name text not null check (length(item_name) between 1 and 255 and item_name !~ '[[:cntrl:]/\\]'),
  kind text not null default 'file' check (kind = 'file'),
  request_id uuid not null,
  request_hash text not null,
  state text not null default 'prepared' check (state in ('prepared','active','revoked','cancelled')),
  revision bigint not null default 1 check (revision > 0),
  room text not null,
  grantor_mxid text not null,
  recipient_mxid text not null,
  event text,
  matrix_transaction text not null,
  created_at timestamptz not null default clock_timestamp(),
  activated_at timestamptz,
  ended_at timestamptz,
  end_reason text check (end_reason in ('grantor_revoked','grantor_cancelled','system_revoked','orphan_reconciled')),
  unique (grantor, request_id),
  check (grantor <> recipient),
  check ((state in ('active','revoked')) = (event is not null)),
  check ((event is not null) = (activated_at is not null)),
  check ((state in ('revoked','cancelled')) = (ended_at is not null)),
  check ((ended_at is not null) = (end_reason is not null))
);
create unique index drive_share_one_live on atum_private.drive_share_grants(grantor, recipient, resource)
  where state in ('prepared','active');
create unique index drive_share_one_delivery on atum_private.drive_share_grants(room, event) where event is not null;
create index drive_share_grantor_list on atum_private.drive_share_grants(grantor, created_at desc, id desc);
create index drive_share_recipient_list on atum_private.drive_share_grants(recipient, created_at desc, id desc);
create index drive_share_prepared_expiry on atum_private.drive_share_grants(created_at) where state = 'prepared';

create table atum_private.drive_share_stream_grants (
  id uuid primary key default gen_random_uuid(),
  grant_id uuid not null references atum_private.drive_share_grants(id) on delete cascade,
  actor uuid not null references atum.principals(id),
  revision bigint not null,
  token_digest text not null unique check (token_digest ~ '^[a-f0-9]{64}$'),
  session_digest text not null check (session_digest ~ '^[a-f0-9]{64}$'),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '120 seconds')
);
create index drive_share_stream_live on atum_private.drive_share_stream_grants(grant_id, actor, expires_at);
create index drive_share_stream_expiry on atum_private.drive_share_stream_grants(expires_at);

alter table atum_private.drive_share_grants enable row level security;
alter table atum_private.drive_share_stream_grants enable row level security;
revoke all on atum_private.drive_share_grants, atum_private.drive_share_stream_grants
  from public, anon, authenticated, service_role, atum_drive_ingress;

-- Legacy blocks (atum.blocks, 0018) are keyed by Supabase Auth user; a principal is keyed by MAS issuer and subject
-- (0132). The only proven map between them is the deletion lane's link table (0573). An absent link never falls back
-- to email or UUID equality. 0573 is gated separately from this migration, so the table is looked up at call time and
-- is optional: while it does not exist no link can have been proven, so no legacy block is attributable to a principal.
-- The seam below is the only place that names the table. Plain plpgsql plans a statement on first execution, so the
-- reference is never resolved while the guard returns first.
create function atum_private.drive_share_legacy_user(p_principal uuid) returns uuid
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare v_user uuid;
begin
  if to_regclass('atum_private.account_deletion_legacy_identity_links') is null then return null; end if;
  select l.auth_user into v_user from atum.principal_identities i
    join atum_private.account_deletion_legacy_identity_links l using (issuer, subject)
    where i.principal = p_principal;
  return v_user;
end
$$;

create function atum_private.drive_share_legacy_principal(p_user uuid) returns uuid
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare v_principal uuid;
begin
  if to_regclass('atum_private.account_deletion_legacy_identity_links') is null then return null; end if;
  select i.principal into v_principal from atum.principal_identities i
    join atum_private.account_deletion_legacy_identity_links l using (issuer, subject)
    where l.auth_user = p_user;
  return v_principal;
end
$$;

create function atum_private.drive_share_blocked(p_grantor uuid, p_recipient uuid) returns boolean
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  v_a uuid := atum_private.drive_share_legacy_user(p_grantor);
  v_b uuid := atum_private.drive_share_legacy_user(p_recipient);
begin
  return v_a is not null and v_b is not null and exists (
    select 1 from atum.blocks block
    where (block.blocker_user_id, block.blocked_user_id) in ((v_a, v_b), (v_b, v_a)));
end
$$;

-- Serialize block insertion and preparation for the same two people.
create function atum_private.drive_share_lock_pair(p_first uuid, p_second uuid) returns void
language sql set search_path = pg_catalog, pg_temp as $$
  select pg_advisory_xact_lock(hashtextextended(least(p_first,p_second)::text || greatest(p_first,p_second)::text,588))
$$;

create function atum_private.drive_share_people_live(p_grantor uuid, p_recipient uuid) returns boolean
language sql stable set search_path = pg_catalog, pg_temp as $$
  select (select count(*) from atum.principals where id in (p_grantor,p_recipient)
    and kind = 'human' and state = 'active') = 2
    and not atum_private.drive_share_blocked(p_grantor, p_recipient)
$$;

create function atum_private.drive_share_error(p_status integer, p_reason text default null) returns jsonb
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select jsonb_strip_nulls(jsonb_build_object('schemaVersion',1,'error','matrix_' || p_status,'reason',p_reason))
$$;

create function atum_private.drive_share_room_matches(p_evidence jsonb, p_room text, p_grantor text, p_recipient text)
returns boolean language sql immutable set search_path = pg_catalog, pg_temp as $$
  select coalesce(p_evidence->>'roomId' = p_room and p_evidence->'private' = 'true'::jsonb
    and p_evidence->'members' in (jsonb_build_array(p_grantor,p_recipient),jsonb_build_array(p_recipient,p_grantor)),false)
$$;

create function atum_private.drive_share_item_scope(p_actor uuid, p_resource jsonb) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('resource',p_resource,'userId',m.opencloud_user_id,'username',m.username)
  from atum_private.drive_mappings m join atum.principals p on p.id = m.principal
  where m.principal = p_actor and m.state = 'active' and p.state = 'active' and p.kind = 'human'
    and m.personal_space_id = (p_resource->>'storage') || '$' || (p_resource->>'space')
$$;

-- Null evidence is a service-only preflight. It checks ownership and idempotency
-- before Shell calls either provider. The write repeats the same checks.
create function atum.drive_share_prepare(p_actor uuid, p_input jsonb, p_evidence jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  g atum_private.drive_share_grants;
  v_request uuid := (p_input->>'requestId')::uuid;
  v_hash text := encode(extensions.digest(p_input::text,'sha256'),'hex');
  v_room text := p_input->>'roomId';
  v_recipient_mxid text := p_input->>'recipientMatrixUser';
  v_item text := p_input->>'itemId';
  v_id text[];
  v_grantor_mxid text;
  v_recipient uuid;
  v_resource jsonb;
  v_scope jsonb;
  v_name text;
  v_replayed boolean := true;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_actor::text,588));
  select * into g from atum_private.drive_share_grants where grantor = p_actor and request_id = v_request;
  if found then
    if g.request_hash <> v_hash then return atum_private.drive_share_error(409); end if;
    if g.state not in ('prepared','active') then return atum_private.drive_share_error(409,'grant_state_conflict'); end if;
  else
    v_id := regexp_match(v_item,'^([^$!]+)\$([^$!]+)!([a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12})$');
    if v_id is null then return atum_private.drive_share_error(403,'item_not_owned'); end if;
    v_resource := jsonb_build_object('storage',v_id[1],'space',v_id[2],'opaque',v_id[3]);
    v_scope := atum_private.drive_share_item_scope(p_actor,v_resource);
    if v_scope is null or not atum_private.company_drive_resource_valid(v_resource) then
      return atum_private.drive_share_error(403,'item_not_owned');
    end if;
    select matrix_user into v_grantor_mxid from atum_private.human_matrix_users where principal = p_actor;
    select principal into v_recipient from atum_private.human_matrix_users where matrix_user = v_recipient_mxid;
    if p_evidence is not null then
      -- Principal state changes fence new rows as well as existing shares.
      perform 1 from atum.principals where id in (p_actor,v_recipient) order by id for share;
      perform atum_private.drive_share_lock_pair(p_actor,v_recipient);
    end if;
    if not atum_private.drive_share_people_live(p_actor,v_recipient) then
      return atum_private.drive_share_error(404,'recipient_unavailable');
    end if;
    select * into g from atum_private.drive_share_grants where grantor = p_actor and recipient = v_recipient
      and resource = v_resource and state in ('prepared','active');
    if found then return atum_private.drive_share_error(409,'grant_exists') || jsonb_build_object('grantId',g.id); end if;
    if (select count(*) from atum_private.drive_share_grants where grantor = p_actor and state = 'prepared') >= 20
      or (select count(*) from atum_private.drive_share_grants where grantor = p_actor
          and created_at > clock_timestamp() - interval '1 day') >= 200 then
      return atum_private.drive_share_error(429,'rate_limited') || jsonb_build_object('retryAfterSeconds',86400);
    end if;
    if p_evidence is null then return jsonb_build_object('storageScope',v_scope); end if;
    if not atum_private.drive_share_room_matches(p_evidence,v_room,v_grantor_mxid,v_recipient_mxid) then
      return atum_private.drive_share_error(403,'room_not_direct');
    end if;
    v_name := p_evidence->>'name';
    if v_name is null or length(v_name) not between 1 and 255 or v_name ~ '[[:cntrl:]/\\]' then
      return atum_private.drive_share_error(404,'item_unavailable');
    end if;
    insert into atum_private.drive_share_grants(grantor,recipient,resource,item_name,request_id,request_hash,
      room,grantor_mxid,recipient_mxid,matrix_transaction)
    values (p_actor,v_recipient,v_resource,v_name,v_request,v_hash,v_room,v_grantor_mxid,v_recipient_mxid,'atum-ds-' || v_request)
    returning * into g;
    v_replayed := false;
  end if;
  return jsonb_build_object('schemaVersion',1,'state',g.state,'grantId',g.id,'requestId',g.request_id,
    'revision',g.revision,'kind',g.kind,'matrixTransactionId',g.matrix_transaction,'replayed',v_replayed,
    'event',jsonb_build_object('msgtype','m.text','body','Shared a Drive item with you in Atum.',
      'io.atum.drive_share',jsonb_build_object('v',1,'grant_id',g.id,'kind',g.kind)));
end
$$;

create function atum.drive_share_confirm(p_actor uuid, p_grant uuid, p_input jsonb, p_evidence jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  g atum_private.drive_share_grants;
  v_event text := p_input->>'eventId';
  v_replayed boolean;
begin
  if p_input->>'grantId' is distinct from p_grant::text then return atum_private.drive_share_error(400); end if;
  select * into g from atum_private.drive_share_grants where id = p_grant and grantor = p_actor for update;
  if not found then return atum_private.drive_share_error(404,'share_unavailable'); end if;
  if g.state not in ('prepared','active') or not atum_private.drive_share_people_live(g.grantor,g.recipient)
    or (g.state = 'prepared' and g.created_at <= clock_timestamp() - interval '24 hours') then
    return atum_private.drive_share_error(409,'grant_state_conflict');
  end if;
  v_replayed := g.state = 'active';
  if g.room is distinct from p_input->>'roomId' or g.matrix_transaction is distinct from p_input->>'matrixTransactionId'
    or (v_replayed and g.event is distinct from v_event) then
    return atum_private.drive_share_error(409,'delivery_unconfirmed');
  end if;
  if not v_replayed then
    if p_evidence is null then return jsonb_build_object('verifyDelivery',true); end if;
    if p_evidence->>'eventId' is distinct from v_event or v_event is null
      or p_evidence->>'sender' is distinct from g.grantor_mxid
      or not atum_private.drive_share_room_matches(p_evidence,g.room,g.grantor_mxid,g.recipient_mxid) then
      return atum_private.drive_share_error(409,'delivery_unconfirmed');
    end if;
    begin
      update atum_private.drive_share_grants set state = 'active', revision = revision + 1,
        event = v_event, activated_at = clock_timestamp() where id = g.id returning * into g;
    exception when unique_violation then
      return atum_private.drive_share_error(409,'delivery_unconfirmed');
    end;
  end if;
  return jsonb_build_object('schemaVersion',1,'state',g.state,'grantId',g.id,'revision',g.revision,'replayed',v_replayed);
end
$$;

create function atum.drive_share_open(p_actor uuid, p_grant uuid, p_token_digest text,
  p_session_digest text, p_item jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  g atum_private.drive_share_grants;
  s atum_private.drive_share_stream_grants;
  v_scope jsonb;
  v_now timestamptz;
begin
  select * into g from atum_private.drive_share_grants where id = p_grant and recipient = p_actor for update;
  if not found or g.state in ('prepared','cancelled') then return atum_private.drive_share_error(404,'share_unavailable'); end if;
  if g.state = 'revoked' or not atum_private.drive_share_people_live(g.grantor,g.recipient) then
    return atum_private.drive_share_error(410,'share_revoked');
  end if;
  v_scope := atum_private.drive_share_item_scope(g.grantor,g.resource);
  if v_scope is null then return atum_private.drive_share_error(404,'item_unavailable'); end if;
  if p_token_digest is null then return jsonb_build_object('storageScope',v_scope); end if;
  if p_session_digest is null or not coalesce(jsonb_typeof(p_item->'name') = 'string'
      and length(p_item->>'name') between 1 and 255 and (p_item->>'name') !~ '[[:cntrl:]/\\]'
      and atum_private.json_int(p_item->'size',0,9007199254740991) is not null,false) then
    return atum_private.drive_share_error(404,'item_unavailable');
  end if;
  v_now := clock_timestamp();
  if (select count(*) from atum_private.drive_share_stream_grants
      where grant_id = g.id and actor = p_actor and expires_at > v_now) >= 20 then
    return atum_private.drive_share_error(429,'rate_limited') || jsonb_build_object('retryAfterSeconds',120);
  end if;
  insert into atum_private.drive_share_stream_grants(grant_id,actor,revision,token_digest,session_digest,created_at,expires_at)
  values (g.id,p_actor,g.revision,p_token_digest,p_session_digest,v_now,v_now + interval '120 seconds') returning * into s;
  return jsonb_build_object('schemaVersion',1,'state','ready','grantId',g.id,'revision',g.revision,
    'item',p_item || jsonb_build_object('kind',g.kind),
    'issuedAtMs',floor(extract(epoch from s.created_at)*1000),'expiresAtMs',floor(extract(epoch from s.expires_at)*1000));
end
$$;

create function atum_private.drive_share_end(p_grant uuid, p_reason text) returns atum_private.drive_share_grants
language sql set search_path = pg_catalog, pg_temp as $$
  update atum_private.drive_share_grants set state = case when state = 'active' then 'revoked' else 'cancelled' end,
    revision = revision + 1, ended_at = clock_timestamp(),
    end_reason = case when p_reason = 'grantor_revoked' and state = 'prepared' then 'grantor_cancelled' else p_reason end
  where id = p_grant and state in ('prepared','active') returning *
$$;

create function atum.drive_share_revoke(p_actor uuid, p_grant uuid, p_request uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  g atum_private.drive_share_grants;
  v_replayed boolean;
begin
  if p_request is null then return atum_private.drive_share_error(400); end if;
  select * into g from atum_private.drive_share_grants where id = p_grant and grantor = p_actor for update;
  if not found then return atum_private.drive_share_error(404,'share_unavailable'); end if;
  v_replayed := g.state in ('revoked','cancelled');
  if not v_replayed then g := atum_private.drive_share_end(g.id,'grantor_revoked'); end if;
  return jsonb_build_object('schemaVersion',1,'state',g.state,'grantId',g.id,'revision',g.revision,'replayed',v_replayed);
end
$$;

create function atum.drive_share_cancel_orphans(p_limit integer) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  g atum_private.drive_share_grants;
  v_count integer := 0;
begin
  for g in select * from atum_private.drive_share_grants where state = 'prepared'
      and created_at <= clock_timestamp() - interval '24 hours'
    order by created_at limit least(greatest(p_limit,1),1000) for update skip locked
  loop
    perform atum_private.drive_share_end(g.id,'orphan_reconciled');
    v_count := v_count + 1;
  end loop;
  delete from atum_private.drive_share_stream_grants where id in (
    select id from atum_private.drive_share_stream_grants where expires_at <= clock_timestamp()
    order by expires_at limit 10000 for update skip locked
  );
  return v_count;
end
$$;

create function atum_private.drive_share_principal_fence() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_id uuid;
begin
  for v_id in select id from atum_private.drive_share_grants where new.id in (grantor,recipient)
      and state in ('prepared','active') order by id
  loop
    perform atum_private.drive_share_end(v_id,'system_revoked');
  end loop;
  return null;
end
$$;
create trigger drive_share_principal_fence after update of state on atum.principals for each row
  when (new.kind = 'human' and old.state = 'active' and new.state <> 'active')
  execute function atum_private.drive_share_principal_fence();

create function atum_private.drive_share_block_fence() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_id uuid;
  v_blocker uuid;
  v_blocked uuid;
begin
  v_blocker := atum_private.drive_share_legacy_principal(new.blocker_user_id);
  v_blocked := atum_private.drive_share_legacy_principal(new.blocked_user_id);
  if v_blocker is null or v_blocked is null or v_blocker = v_blocked then return null; end if;
  perform atum_private.drive_share_lock_pair(v_blocker,v_blocked);
  for v_id in select id from atum_private.drive_share_grants
    where state in ('prepared','active')
      and (grantor,recipient) in ((v_blocker,v_blocked),(v_blocked,v_blocker))
    order by id
  loop
    perform atum_private.drive_share_end(v_id,'system_revoked');
  end loop;
  return null;
end
$$;
create trigger drive_share_block_fence after insert on atum.blocks for each row
  execute function atum_private.drive_share_block_fence();

create function atum_private.drive_share_receipt(g atum_private.drive_share_grants, p_actor uuid) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select jsonb_strip_nulls(jsonb_build_object('schemaVersion',1,'grantId',g.id,'state',g.state,'revision',g.revision,
    'role',case when g.grantor = p_actor then 'grantor' else 'recipient' end,
    'kind',g.kind,'counterpartMatrixUser',case when g.grantor = p_actor then g.recipient_mxid else g.grantor_mxid end,
    'name',case when g.grantor = p_actor or g.state = 'active' and atum_private.drive_share_people_live(g.grantor,g.recipient)
      then g.item_name end,'createdAtMs',floor(extract(epoch from g.created_at)*1000),
    'activatedAtMs',floor(extract(epoch from g.activated_at)*1000),'endedAtMs',floor(extract(epoch from g.ended_at)*1000)))
$$;

create function atum.drive_share_read(p_actor uuid, p_grant uuid) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce((select atum_private.drive_share_receipt(g,p_actor) from atum_private.drive_share_grants g
    where g.id = p_grant and (g.grantor = p_actor or g.recipient = p_actor and g.state in ('active','revoked'))),
    atum_private.drive_share_error(404,'share_unavailable'))
$$;

create function atum.drive_share_list(p_actor uuid, p_role text, p_limit integer, p_cursor uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare v_at timestamptz;
begin
  if p_role is null or p_role not in ('grantor','recipient') or p_limit is null or p_limit not between 1 and 100 then
    return atum_private.drive_share_error(400);
  end if;
  if p_cursor is not null then
    select created_at into v_at from atum_private.drive_share_grants where id = p_cursor and
      (p_role = 'grantor' and grantor = p_actor or p_role = 'recipient' and recipient = p_actor and state in ('active','revoked'));
    if not found then return atum_private.drive_share_error(400); end if;
  end if;
  return (
    with page as (
      select g, row_number() over (order by created_at desc,id desc) as n, id
      from atum_private.drive_share_grants g
      where (p_role = 'grantor' and grantor = p_actor or p_role = 'recipient' and recipient = p_actor and state in ('active','revoked'))
        and (p_cursor is null or (created_at,id) < (v_at,p_cursor))
      order by created_at desc,id desc limit p_limit + 1
    )
    select jsonb_build_object('schemaVersion',1,'items',coalesce(jsonb_agg(atum_private.drive_share_receipt(g,p_actor)
      order by n) filter (where n <= p_limit),'[]'::jsonb),
      'nextCursor',case when count(*) > p_limit then (array_agg(id order by n))[p_limit] end) from page
  );
end
$$;

create function atum.drive_share_ingress_check(p_token_digest text, p_grant uuid, p_session_digest text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  s atum_private.drive_share_stream_grants;
  g atum_private.drive_share_grants;
begin
  select * into s from atum_private.drive_share_stream_grants
    where token_digest = p_token_digest and session_digest = p_session_digest and grant_id = p_grant;
  if not found or s.expires_at <= clock_timestamp() then return atum_private.drive_share_error(403,'stream_grant_expired'); end if;
  select * into g from atum_private.drive_share_grants where id = p_grant and recipient = s.actor;
  if not found or g.state <> 'active' or not atum_private.drive_share_people_live(g.grantor,g.recipient) then
    return atum_private.drive_share_error(403,'share_revoked');
  end if;
  if g.revision <> s.revision then return atum_private.drive_share_error(403,'revision_stale'); end if;
  if atum_private.drive_share_item_scope(g.grantor,g.resource) is null then
    return atum_private.drive_share_error(403,'share_revoked');
  end if;
  return jsonb_build_object('schemaVersion',1,'operation','read','grantId',g.id,'revision',g.revision,'resource',g.resource,'name',g.item_name);
end
$$;

-- This separate private transport response carries the provider login binding needed
-- for the existing machine-auth read. No platform principal or provider token leaves SQL.
create function atum.drive_share_ingress_storage(p_token_digest text, p_grant uuid, p_session_digest text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_check jsonb;
begin
  v_check := atum.drive_share_ingress_check(p_token_digest,p_grant,p_session_digest);
  if v_check ? 'error' then return v_check; end if;
  return v_check || jsonb_build_object('storageScope',(
    select atum_private.drive_share_item_scope(grantor,resource) from atum_private.drive_share_grants where id = p_grant));
end
$$;

revoke all on function
  atum_private.drive_share_legacy_user(uuid), atum_private.drive_share_legacy_principal(uuid),
  atum_private.drive_share_blocked(uuid,uuid), atum_private.drive_share_lock_pair(uuid,uuid),
  atum_private.drive_share_people_live(uuid,uuid),
  atum_private.drive_share_error(integer,text), atum_private.drive_share_room_matches(jsonb,text,text,text),
  atum_private.drive_share_item_scope(uuid,jsonb), atum_private.drive_share_end(uuid,text),
  atum_private.drive_share_principal_fence(), atum_private.drive_share_block_fence(),
  atum_private.drive_share_receipt(atum_private.drive_share_grants,uuid),
  atum.drive_share_prepare(uuid,jsonb,jsonb), atum.drive_share_confirm(uuid,uuid,jsonb,jsonb),
  atum.drive_share_open(uuid,uuid,text,text,jsonb), atum.drive_share_revoke(uuid,uuid,uuid),
  atum.drive_share_cancel_orphans(integer), atum.drive_share_read(uuid,uuid), atum.drive_share_list(uuid,text,integer,uuid),
  atum.drive_share_ingress_check(text,uuid,text), atum.drive_share_ingress_storage(text,uuid,text)
  from public, anon, authenticated, service_role, atum_drive_ingress;
grant execute on function
  atum.drive_share_prepare(uuid,jsonb,jsonb), atum.drive_share_confirm(uuid,uuid,jsonb,jsonb),
  atum.drive_share_open(uuid,uuid,text,text,jsonb), atum.drive_share_revoke(uuid,uuid,uuid),
  atum.drive_share_cancel_orphans(integer), atum.drive_share_read(uuid,uuid), atum.drive_share_list(uuid,text,integer,uuid)
  to service_role;
grant execute on function atum.drive_share_ingress_check(text,uuid,text),
  atum.drive_share_ingress_storage(text,uuid,text) to atum_drive_ingress;

do $$
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    perform cron.schedule('atum-drive-share-expiry','*/5 * * * *','select atum.drive_share_cancel_orphans(1000)');
  end if;
end
$$;

commit;
