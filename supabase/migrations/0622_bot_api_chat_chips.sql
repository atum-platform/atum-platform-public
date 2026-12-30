-- 0622: Atum Bot API v1.3 plug-and-play composer nudge chips authority.
--
-- Authenticated, revisioned Shell current-state store for per-chat dynamic chips
-- with digest-verified app-version fencing, monotonic CAS revisions evaluated
-- against the active binding, canonical-room + per-user binding_revision
-- invalidation (including atomic unlink & room-replacement triggers), isolated
-- rate-limit bucket ('chat_chips'), authoritative cross-device dismissal, and
-- explicit webhook opt-in ('chip_dismiss' in allowed_updates) with strict FIFO
-- & pause isolation from ordinary message deliveries.
--
-- Zero Matrix room state writes, zero m.room.power_levels mutations, zero app
-- hardcoding. All tables are service-only (RLS enabled, zero direct grants);
-- RPCs in `atum` schema are granted exclusively to `service_role`.
--
-- Rollback: supabase/rollbacks/0622_bot_api_chat_chips.down.sql.
begin;
set local lock_timeout = '5s';

do $$ begin
  if to_regclass('atum_private.bot_api_apps') is null
    or to_regclass('atum_private.bot_api_webhooks') is null
    or to_regclass('atum_private.bot_api_admissions') is null
    or to_regclass('atum_private.bot_api_deliveries') is null
    or to_regclass('atum_private.bot_api_rate_limits') is null
    or to_regclass('atum_private.bot_api_pairwise_ids') is null
    or to_regclass('atum_private.bot_panel_bindings') is null
    or to_regclass('atum_private.canonical_rooms') is null
    or to_regprocedure('atum_private.bot_api_person_ref(uuid)') is null
    or to_regprocedure('atum_private.require_app_owner(uuid,uuid)') is null
    or to_regprocedure('atum_private.bot_api_webhook_allowed_hosts(uuid)') is null then
    raise exception '0622 refused: Bot API, canonical-room, or panel identity predecessors are absent';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1. Service-only current-state and idempotent-dismissal tables
-- ---------------------------------------------------------------------------
create table atum_private.bot_api_chat_chips (
  app_id uuid not null references atum_private.bot_api_apps(app_id) on delete cascade,
  chat_id bigint not null check (chat_id > 0 and chat_id <= 4503599627370495),
  app_version_id uuid not null references atum.app_versions(id) on delete cascade,
  access_epoch bigint not null check (access_epoch > 0),
  binding_revision bigint not null default 0 check (binding_revision >= 0),
  room_ref text not null check (octet_length(room_ref) between 1 and 255),
  revision bigint not null default 0 check (revision between 0 and 9007199254740991),
  invalidated boolean not null default false,
  cleared boolean not null default false,
  chips jsonb not null default '[]'::jsonb
    check (jsonb_typeof(chips) = 'array' and jsonb_array_length(chips) <= 4),
  content_sha256 text not null check (content_sha256 ~ '^[a-f0-9]{64}$'),
  expires_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (app_id, chat_id)
);

create table atum_private.bot_api_chat_chip_dismissals (
  app_id uuid not null references atum_private.bot_api_apps(app_id) on delete cascade,
  chat_id bigint not null check (chat_id > 0 and chat_id <= 4503599627370495),
  instance_id text not null check (instance_id ~ '^chip_[A-Za-z0-9_-]{16,96}$'),
  chip_id text not null check (chip_id ~ '^[A-Za-z0-9_:.~-]{1,64}$'),
  access_epoch bigint not null check (access_epoch > 0),
  dismissed_revision bigint not null check (dismissed_revision between 1 and 9007199254740991),
  update_id bigint check (update_id is null or update_id between 1 and 9007199254740991),
  dismissed_at timestamptz not null default clock_timestamp(),
  primary key (app_id, chat_id, instance_id)
);

create index bot_api_chat_chip_dismissals_recent
  on atum_private.bot_api_chat_chip_dismissals (app_id, chat_id, dismissed_at desc);

do $$ declare n text; begin
  foreach n in array array['bot_api_chat_chips', 'bot_api_chat_chip_dismissals'] loop
    execute format('alter table atum_private.%I enable row level security', n);
    execute format(
      'revoke all on atum_private.%I from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress',
      n
    );
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- 2. Atomic invalidation triggers on per-user binding change & room change
-- ---------------------------------------------------------------------------
create function atum_private.bot_api_chat_chips_invalidate_principal(p_app uuid, p_principal uuid)
returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_ref text;
  v_chat_id bigint;
begin
  if p_app is null or p_principal is null then
    return;
  end if;
  v_ref := atum_private.bot_api_person_ref(p_principal);
  if v_ref is null then
    return;
  end if;
  select p.numeric_id into v_chat_id
  from atum_private.bot_api_pairwise_ids p
  where p.app_id = p_app and p.kind = 'person' and p.principal_ref = v_ref;
  if v_chat_id is null then
    return;
  end if;
  -- Preserve the monotonic revision high-water mark across invalidation while
  -- erasing chip payloads so a post-relink publish never reuses a pre-unlink revision.
  update atum_private.bot_api_chat_chips c
  set invalidated = true,
      cleared = false,
      chips = '[]'::jsonb,
      content_sha256 = repeat('0', 64),
      expires_at = null,
      updated_at = clock_timestamp()
  where c.app_id = p_app and c.chat_id = v_chat_id;
  delete from atum_private.bot_api_chat_chip_dismissals d
  where d.app_id = p_app and d.chat_id = v_chat_id;
end $$;

create function atum_private.bot_api_chat_chips_on_binding_change()
returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.revision <> old.revision or new.linked is distinct from old.linked then
    perform atum_private.bot_api_chat_chips_invalidate_principal(new.app_id, new.principal);
  end if;
  return new;
end $$;

create function atum_private.bot_api_chat_chips_on_room_change()
returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.app_id is not null and new.room_id is distinct from old.room_id then
    perform atum_private.bot_api_chat_chips_invalidate_principal(new.app_id, new.owner);
  end if;
  return new;
end $$;

create trigger bot_api_chat_chips_binding_invalidate
  after update of revision, linked on atum_private.bot_panel_bindings
  for each row execute function atum_private.bot_api_chat_chips_on_binding_change();

create trigger bot_api_chat_chips_canonical_room_invalidate
  after update of room_id on atum_private.canonical_rooms
  for each row execute function atum_private.bot_api_chat_chips_on_room_change();

revoke all on function
  atum_private.bot_api_chat_chips_invalidate_principal(uuid, uuid),
  atum_private.bot_api_chat_chips_on_binding_change(),
  atum_private.bot_api_chat_chips_on_room_change()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- ---------------------------------------------------------------------------
-- 3. Widen existing CHECK constraints (resolved via pg_get_constraintdef)
-- ---------------------------------------------------------------------------
do $$
declare
  c record;
begin
  -- 3a. bot_api_webhooks.allowed_updates: ['message'] or ['message','chip_dismiss']
  for c in
    select conname
    from pg_constraint
    where conrelid = 'atum_private.bot_api_webhooks'::regclass
      and contype = 'c'
      and pg_get_constraintdef(oid) ilike '%allowed_updates%'
  loop
    execute format('alter table atum_private.bot_api_webhooks drop constraint %I', c.conname);
  end loop;
  alter table atum_private.bot_api_webhooks
    add constraint bot_api_webhooks_allowed_updates_check
    check (allowed_updates in (array['message']::text[], array['message','chip_dismiss']::text[]));

  -- 3b. bot_api_admissions.source_transport & source_kind
  for c in
    select conname
    from pg_constraint
    where conrelid = 'atum_private.bot_api_admissions'::regclass
      and contype = 'c'
      and (
        pg_get_constraintdef(oid) ilike '%source_transport%'
        or pg_get_constraintdef(oid) ilike '%source_kind%'
      )
  loop
    execute format('alter table atum_private.bot_api_admissions drop constraint %I', c.conname);
  end loop;
  alter table atum_private.bot_api_admissions
    add constraint bot_api_admissions_source_transport_check
    check (source_transport in ('client_sync', 'shell_native'));
  alter table atum_private.bot_api_admissions
    add constraint bot_api_admissions_source_kind_check
    check (source_kind in ('message', 'start', 'chip_dismiss'));

  -- 3c. bot_api_rate_limits.bucket: add isolated 'chat_chips' bucket
  for c in
    select conname
    from pg_constraint
    where conrelid = 'atum_private.bot_api_rate_limits'::regclass
      and contype = 'c'
      and pg_get_constraintdef(oid) ilike '%bucket%'
  loop
    execute format('alter table atum_private.bot_api_rate_limits drop constraint %I', c.conname);
  end loop;
  alter table atum_private.bot_api_rate_limits
    add constraint bot_api_rate_limits_bucket_check
    check (bucket in ('token_api','webhook_config','chat_send_bot','chat_send_second','chat_send_minute','chat_action','chat_chips'));
end $$;

-- ---------------------------------------------------------------------------
-- 4. Update webhook_info, webhook_set (0350), webhook_claim (0350),
--    webhook_complete (0319), operator_replay (0315), and ratelimit_check (0319)
-- ---------------------------------------------------------------------------
create or replace function atum.bot_api_webhook_info(p_app uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  w atum_private.bot_api_webhooks;
  info jsonb;
begin
  a := atum_private.bot_api_app(p_app);
  select * into w from atum_private.bot_api_webhooks where app_id = p_app;
  info := jsonb_build_object(
    'url', coalesce(w.url, ''),
    'has_custom_certificate', false,
    'pending_update_count', (
      select least(10000, count(*))
      from atum_private.bot_api_deliveries
      where app_id = p_app and state in ('pending','retry','leased','paused')
    ),
    'allowed_updates', coalesce(w.allowed_updates, array['message']::text[]),
    'max_connections', coalesce(w.max_connections, 8)
  );
  if w.last_error_at is not null then
    info := info || jsonb_build_object('last_error_date', floor(extract(epoch from w.last_error_at))::bigint);
  end if;
  if w.last_error is not null then
    info := info || jsonb_build_object('last_error_message', w.last_error);
  end if;
  return jsonb_build_object('config_epoch', a.config_epoch, 'info', info);
end $$;

create or replace function atum.bot_api_webhook_set(
  p_app uuid,
  p_expected_epoch bigint,
  p_url text,
  p_secret_token text,
  p_allowed_updates text[],
  p_drop_pending boolean default false,
  p_max_connections integer default 8
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  dropped bigint := 0;
  dropped_unsubscribed bigint := 0;
  resumed boolean := false;
  new_epoch bigint;
  endpoint_host text;
  allowed_hosts text[];
begin
  a := atum_private.bot_api_app(p_app);
  if a.config_epoch <> p_expected_epoch then
    raise exception 'bot_api_stale_epoch' using errcode = 'PT409';
  end if;
  if (p_url is null) <> (p_secret_token is null)
    or p_allowed_updates is null
    or p_allowed_updates not in (array['message']::text[], array['message','chip_dismiss']::text[])
    or p_max_connections is null
    or p_max_connections not between 1 and 8
    or p_drop_pending is null then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;
  if p_url is not null then
    if p_url !~ '^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?:/[^#]*)?$'
      or p_secret_token !~ '^[A-Za-z0-9_-]+$'
      or char_length(p_secret_token) not between 1 and 256 then
      raise exception 'bot_api_invalid' using errcode = '22023';
    end if;
    endpoint_host := lower(split_part(split_part(p_url, '://', 2), '/', 1));
    allowed_hosts := atum_private.bot_api_webhook_allowed_hosts(p_app);
    if endpoint_host <> all(allowed_hosts) then
      raise exception 'bot_api_webhook_url_denied' using errcode = '22023';
    end if;
  end if;

  resumed := exists(select 1 from atum_private.bot_api_webhooks where app_id = p_app and paused_at is not null);
  new_epoch := a.config_epoch + 1;

  if p_drop_pending then
    update atum_private.bot_api_deliveries
    set state = 'dead_letter', terminal_reason = 'dropped_by_config', terminal_at = clock_timestamp(),
        lease_owner = null, lease_expires_at = null, updated_at = clock_timestamp()
    where app_id = p_app and state in ('pending','retry','leased','paused');
    get diagnostics dropped = row_count;
    if dropped > 0 then
      perform atum_private.bot_api_audit(p_app, 'drop_pending', null, 'dropped_by_config', jsonb_build_object('count', dropped));
    end if;
  else
    if not ('chip_dismiss' = any(p_allowed_updates)) then
      update atum_private.bot_api_deliveries d
      set state = 'dead_letter', terminal_reason = 'dropped_by_allowed_updates', terminal_at = clock_timestamp(),
          lease_owner = null, lease_expires_at = null, updated_at = clock_timestamp()
      from atum_private.bot_api_admissions adm
      where d.admission_id = adm.id
        and d.app_id = p_app
        and adm.source_kind = 'chip_dismiss'
        and d.state in ('pending','retry','leased','paused');
      get diagnostics dropped_unsubscribed = row_count;
      dropped := dropped + dropped_unsubscribed;
    end if;
    update atum_private.bot_api_deliveries
    set state = 'retry', config_epoch = new_epoch, next_attempt_at = clock_timestamp(),
        failure_started_at = null, lease_owner = null, lease_expires_at = null,
        terminal_reason = null, terminal_at = null, updated_at = clock_timestamp()
    where app_id = p_app and state in ('pending','retry','leased','paused');
  end if;

  insert into atum_private.bot_api_webhooks(app_id, url, secret_token, allowed_updates, max_connections, paused_at, pause_reason)
  values (p_app, p_url, p_secret_token, p_allowed_updates, p_max_connections, null, null)
  on conflict (app_id) do update
  set url = excluded.url, secret_token = excluded.secret_token, allowed_updates = excluded.allowed_updates,
      max_connections = excluded.max_connections, paused_at = null, pause_reason = null,
      updated_at = clock_timestamp();

  update atum_private.bot_api_apps set config_epoch = new_epoch, updated_at = clock_timestamp() where app_id = p_app;
  return jsonb_build_object('config_epoch', new_epoch, 'dropped', dropped, 'resumed', resumed);
end $$;

-- Enforce allowed_updates at claim time AND isolate message FIFO from chip_dismiss retries.
create or replace function atum.bot_api_webhook_claim(
  p_app uuid,
  p_lease_owner text,
  p_limit integer default 8
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  w atum_private.bot_api_webhooks;
  r atum_private.bot_api_deliveries;
  items jsonb := '[]';
  effective_limit integer;
  allowed_hosts text[];
begin
  a := atum_private.bot_api_app(p_app);
  if coalesce(octet_length(p_lease_owner), 0) not between 1 and 128 or p_limit not between 1 and 8 then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;
  allowed_hosts := atum_private.bot_api_webhook_allowed_hosts(p_app);
  if cardinality(allowed_hosts) = 0 then return items; end if;
  select * into w from atum_private.bot_api_webhooks where app_id = p_app;
  if not found or w.url is null or w.paused_at is not null then return items; end if;
  effective_limit := least(p_limit, w.max_connections);

  update atum_private.bot_api_deliveries
  set state = 'retry', lease_owner = null, lease_expires_at = null,
      next_attempt_at = clock_timestamp(), updated_at = clock_timestamp()
  where app_id = p_app and state = 'leased' and lease_expires_at <= clock_timestamp();

  for r in
    select d.*
    from atum_private.bot_api_deliveries d
    join atum_private.bot_api_admissions adm on adm.id = d.admission_id
    where d.app_id = p_app
      and d.state in ('pending', 'retry')
      and d.next_attempt_at <= clock_timestamp()
      and (adm.source_kind <> 'chip_dismiss' or 'chip_dismiss' = any(w.allowed_updates))
      and not exists (
        select 1
        from atum_private.bot_api_deliveries h
        join atum_private.bot_api_admissions hadm on hadm.id = h.admission_id
        where h.app_id = d.app_id
          and h.chat_id = d.chat_id
          and h.update_id < d.update_id
          and h.state in ('pending', 'retry', 'leased', 'paused')
          -- Message FIFO and chip_dismiss FIFO are strictly isolated per chat.
          and ((adm.source_kind = 'chip_dismiss') = (hadm.source_kind = 'chip_dismiss'))
      )
    order by d.update_id
    for update of d skip locked
    limit effective_limit
  loop
    update atum_private.bot_api_deliveries
    set state = 'leased',
        attempt = attempt + 1,
        failure_started_at = coalesce(failure_started_at, clock_timestamp()),
        lease_owner = p_lease_owner,
        lease_fence = lease_fence + 1,
        lease_expires_at = clock_timestamp() + interval '30 seconds',
        updated_at = clock_timestamp()
    where delivery_id = r.delivery_id
    returning * into r;
    items := items || jsonb_build_array(jsonb_build_object(
      'delivery_id', r.delivery_id,
      'app_id', r.app_id,
      'bot_id', a.bot_id,
      'chat_id', r.chat_id,
      'update_id', r.update_id,
      'config_epoch', r.config_epoch,
      'lease_owner', r.lease_owner,
      'lease_fence', r.lease_fence,
      'lease_expires_at', r.lease_expires_at,
      'attempt', r.attempt,
      'endpoint', w.url,
      'allowed_hosts', allowed_hosts,
      'secret_token', w.secret_token,
      'exact_body', r.exact_body,
      'exact_body_sha256', r.exact_body_sha256
    ));
  end loop;
  return items;
end $$;

-- Isolate chip_dismiss failures so a failing dismissal endpoint never pauses the message webhook.
create or replace function atum.bot_api_webhook_complete(
  p_app uuid,
  p_delivery uuid,
  p_lease_owner text,
  p_lease_fence bigint,
  p_config_epoch bigint,
  p_outcome text,
  p_retry_at timestamptz default null,
  p_reason text default null,
  p_http_status integer default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.bot_api_deliveries;
  v_source_kind text;
  effective text;
  elapsed interval;
  base_seconds numeric;
  cap_seconds numeric;
  next_at timestamptz;
  now_at timestamptz := clock_timestamp();
begin
  select * into d
  from atum_private.bot_api_deliveries
  where app_id = p_app and delivery_id = p_delivery
  for update;

  if not found
    or d.state <> 'leased'
    or d.lease_owner <> p_lease_owner
    or d.lease_fence <> p_lease_fence
    or d.lease_expires_at <= now_at
    or d.config_epoch <> p_config_epoch then
    raise exception 'bot_api_lease_lost' using errcode = 'PT409';
  end if;

  if p_outcome not in ('accepted', 'retry', 'paused', 'dead_letter', 'terminal_not_received', 'quarantined')
    or (p_http_status is not null and p_http_status not between 100 and 599) then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;

  select adm.source_kind into v_source_kind
  from atum_private.bot_api_admissions adm
  where adm.id = d.admission_id;

  elapsed := now_at - d.failure_started_at;
  if p_outcome = 'quarantined' then
    effective := 'quarantined';
  elsif p_outcome = 'accepted' then
    if p_http_status is not null and p_http_status not between 200 and 299 then
      raise exception 'bot_api_invalid' using errcode = '22023';
    end if;
    effective := 'accepted';
  elsif p_http_status between 200 and 299 then
    raise exception 'bot_api_invalid' using errcode = '22023';
  elsif p_http_status in (401, 403, 404, 405, 410) or p_http_status between 300 and 399 then
    -- Dismissal failures never pause the whole webhook endpoint.
    effective := case when v_source_kind = 'chip_dismiss' then 'dead_letter' else 'paused' end;
  elsif p_http_status in (400, 413, 415, 422) and d.attempt >= 5 and elapsed >= interval '10 minutes' then
    effective := 'dead_letter';
  elsif elapsed >= interval '2 hours' then
    effective := 'terminal_not_received';
  else
    effective := 'retry';
  end if;

  if effective = 'retry' then
    base_seconds := case
      when d.attempt <= 1 then 1
      when d.attempt = 2 then 5
      when d.attempt = 3 then 30
      when d.attempt = 4 then 120
      else 600
    end;
    cap_seconds := case when elapsed < interval '2 hours' then 600 else 1800 end;
    if p_retry_at is not null then
      next_at := greatest(now_at, least(
        p_retry_at,
        now_at + make_interval(secs => cap_seconds::double precision)
      ));
    else
      next_at := now_at + make_interval(
        secs => least(cap_seconds, base_seconds * (0.8 + random() * 0.4))::double precision
      );
    end if;
    if d.attempt >= 5 and p_retry_at is not null then
      next_at := greatest(
        next_at,
        now_at + make_interval(secs => least(cap_seconds, base_seconds)::double precision)
      );
    end if;
  end if;

  update atum_private.bot_api_deliveries
  set state = effective,
      next_attempt_at = coalesce(next_at, next_attempt_at),
      terminal_reason = p_reason,
      terminal_at = case when effective in ('accepted', 'dead_letter', 'terminal_not_received', 'quarantined') then now_at end,
      lease_owner = null,
      lease_expires_at = null,
      updated_at = now_at
  where delivery_id = p_delivery;

  if v_source_kind <> 'chip_dismiss' then
    if effective = 'accepted' then
      update atum_private.bot_api_webhooks
      set paused_at = null, pause_reason = null, last_error_at = null, last_error = null,
          last_2xx_at = now_at, updated_at = now_at
      where app_id = p_app;
      update atum_private.bot_api_deliveries
      set state = 'retry', next_attempt_at = now_at, failure_started_at = null,
          terminal_reason = null, terminal_at = null, updated_at = now_at
      where app_id = p_app and delivery_id <> p_delivery and state in ('retry', 'paused');
    elsif effective = 'paused' then
      update atum_private.bot_api_webhooks
      set paused_at = coalesce(paused_at, now_at),
          pause_reason = coalesce(p_reason, 'http_' || p_http_status::text),
          last_error_at = now_at, last_error = p_reason, updated_at = now_at
      where app_id = p_app;
    elsif p_reason is not null then
      update atum_private.bot_api_webhooks
      set last_error_at = now_at, last_error = p_reason, updated_at = now_at
      where app_id = p_app;
    end if;
  elsif effective = 'accepted' then
    update atum_private.bot_api_webhooks
    set last_2xx_at = now_at, updated_at = now_at
    where app_id = p_app;
  end if;

  return jsonb_build_object('state', effective, 'update_id', d.update_id);
end $$;

-- Enforce current allowed_updates on operator replay so downgraded apps cannot replay chip_dismiss.
create or replace function atum.bot_api_operator_replay(
  p_app uuid,
  p_delivery uuid,
  p_reason text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  d atum_private.bot_api_deliveries;
  w atum_private.bot_api_webhooks;
  v_source_kind text;
begin
  a := atum_private.bot_api_app(p_app);
  if coalesce(octet_length(p_reason), 0) not between 1 and 256 then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;
  select * into d from atum_private.bot_api_deliveries where app_id = p_app and delivery_id = p_delivery for update;
  if not found then
    raise exception 'bot_api_not_found' using errcode = '22023';
  end if;
  if d.state not in ('accepted', 'dead_letter', 'terminal_not_received', 'quarantined') then
    raise exception 'bot_api_not_reservable' using errcode = 'PT409';
  end if;
  select adm.source_kind into v_source_kind from atum_private.bot_api_admissions adm where adm.id = d.admission_id;
  if v_source_kind = 'chip_dismiss' then
    select * into w from atum_private.bot_api_webhooks where app_id = p_app;
    if not found or not ('chip_dismiss' = any(w.allowed_updates)) then
      raise exception 'bot_api_invalid' using errcode = '22023';
    end if;
  end if;

  update atum_private.bot_api_webhooks
  set paused_at = null, pause_reason = null, last_error_at = null, last_error = null, updated_at = clock_timestamp()
  where app_id = p_app;
  update atum_private.bot_api_deliveries
  set state = 'retry', failure_started_at = null, next_attempt_at = clock_timestamp(),
      terminal_reason = null, terminal_at = null, updated_at = clock_timestamp()
  where app_id = p_app and state in ('retry', 'paused');
  update atum_private.bot_api_deliveries
  set state = 'retry', attempt = 0, failure_started_at = null, next_attempt_at = clock_timestamp(),
      config_epoch = a.config_epoch, lease_owner = null, lease_expires_at = null,
      terminal_reason = null, terminal_at = null, updated_at = clock_timestamp()
  where delivery_id = p_delivery;
  perform atum_private.bot_api_audit(p_app, 'delivery_replay', p_delivery, p_reason);
  return jsonb_build_object('state', 'retry', 'update_id', d.update_id);
end $$;

create or replace function atum.bot_api_ratelimit_check(
  p_app uuid,
  p_bucket text,
  p_subject text,
  p_cost integer default 1
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  capacity numeric;
  refill numeric;
  r atum_private.bot_api_rate_limits;
  bot_row atum_private.bot_api_rate_limits;
  second_row atum_private.bot_api_rate_limits;
  minute_row atum_private.bot_api_rate_limits;
  now_at timestamptz := clock_timestamp();
  available numeric;
  bot_available numeric;
  second_available numeric;
  minute_available numeric;
  allowed boolean;
  retry integer := 0;
  remaining integer;
begin
  perform atum_private.bot_api_app(p_app);
  if p_bucket not in ('token_api', 'chat_send', 'chat_action', 'chat_chips', 'webhook_config')
    or coalesce(octet_length(p_subject), 0) not between 1 and 255
    or p_cost <= 0 then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;

  if p_bucket = 'chat_send' then
    if p_cost > 1 then
      raise exception 'bot_api_invalid' using errcode = '22023';
    end if;
    insert into atum_private.bot_api_rate_limits(app_id, bucket, subject, tokens, updated_at)
    values
      (p_app, 'chat_send_bot', 'bot', 30, now_at),
      (p_app, 'chat_send_second', p_subject, 3, now_at),
      (p_app, 'chat_send_minute', p_subject, 20, now_at)
    on conflict do nothing;

    select * into bot_row from atum_private.bot_api_rate_limits
      where app_id = p_app and bucket = 'chat_send_bot' and subject = 'bot' for update;
    select * into second_row from atum_private.bot_api_rate_limits
      where app_id = p_app and bucket = 'chat_send_second' and subject = p_subject for update;
    select * into minute_row from atum_private.bot_api_rate_limits
      where app_id = p_app and bucket = 'chat_send_minute' and subject = p_subject for update;

    bot_available := least(30, bot_row.tokens + greatest(0, extract(epoch from now_at - bot_row.updated_at)) * 30);
    second_available := least(3, second_row.tokens + greatest(0, extract(epoch from now_at - second_row.updated_at)));
    minute_available := least(20, minute_row.tokens + greatest(0, extract(epoch from now_at - minute_row.updated_at)) / 3);
    allowed := least(bot_available, second_available, minute_available) >= p_cost;
    if allowed then
      bot_available := bot_available - p_cost;
      second_available := second_available - p_cost;
      minute_available := minute_available - p_cost;
    else
      retry := greatest(
        ceil(greatest(0, p_cost - bot_available) / 30),
        ceil(greatest(0, p_cost - second_available)),
        ceil(greatest(0, p_cost - minute_available) * 3)
      )::integer;
    end if;

    update atum_private.bot_api_rate_limits set tokens = bot_available, updated_at = now_at
      where app_id = p_app and bucket = 'chat_send_bot' and subject = 'bot';
    update atum_private.bot_api_rate_limits set tokens = second_available, updated_at = now_at
      where app_id = p_app and bucket = 'chat_send_second' and subject = p_subject;
    update atum_private.bot_api_rate_limits set tokens = minute_available, updated_at = now_at
      where app_id = p_app and bucket = 'chat_send_minute' and subject = p_subject;
    remaining := floor(least(bot_available, second_available, minute_available))::integer;
  else
    select x.capacity, x.refill into capacity, refill
    from (values
      ('token_api', 60::numeric, 60::numeric),
      ('webhook_config', 10::numeric, 1::numeric / 6),
      ('chat_action', 1::numeric, 1::numeric / 3),
      ('chat_chips', 6::numeric, 1::numeric / 5)
    ) x(bucket, capacity, refill)
    where x.bucket = p_bucket;
    if p_cost > capacity then
      raise exception 'bot_api_invalid' using errcode = '22023';
    end if;
    insert into atum_private.bot_api_rate_limits(app_id, bucket, subject, tokens, updated_at)
    values (p_app, p_bucket, p_subject, capacity, now_at)
    on conflict do nothing;
    select * into r from atum_private.bot_api_rate_limits
      where app_id = p_app and bucket = p_bucket and subject = p_subject for update;
    available := least(capacity, r.tokens + greatest(0, extract(epoch from now_at - r.updated_at)) * refill);
    allowed := available >= p_cost;
    if allowed then
      available := available - p_cost;
    else
      retry := greatest(1, ceil(greatest(0, p_cost - available) / refill))::integer;
    end if;
    update atum_private.bot_api_rate_limits set tokens = available, updated_at = now_at
      where app_id = p_app and bucket = p_bucket and subject = p_subject;
    remaining := floor(available)::integer;
  end if;

  return jsonb_build_object('allowed', allowed, 'retry_after', retry, 'remaining', remaining);
end $$;

-- ---------------------------------------------------------------------------
-- 5. Atomic Chat Chips Authority RPCs (version-fenced + binding-fenced)
-- ---------------------------------------------------------------------------

-- 5a. Bot-facing write: version fence + binding/canonical-room authority + CAS
create function atum.bot_api_chat_chips_set(
  p_app uuid,
  p_expected_app_version_id uuid,
  p_chat_id bigint,
  p_chips jsonb,
  p_content_sha256 text,
  p_expected_revision bigint default null,
  p_expires_at timestamptz default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  existing atum_private.bot_api_chat_chips;
  v_person_ref text;
  v_principal uuid;
  v_binding_rev bigint := 0;
  v_canonical_room text;
  v_room text;
  v_binding_matches boolean := false;
  v_exposed_rev bigint := 0;
  v_stored_rev bigint := 0;
  new_rev bigint;
  is_cleared boolean;
  stamped jsonb := '[]'::jsonb;
  elem jsonb;
  inst_id text;
  i integer;
  now_at timestamptz := clock_timestamp();
begin
  a := atum_private.bot_api_app(p_app);
  if a.transport_mode <> 'bot_api' or a.access_revoked_at is not null then
    raise exception 'bot_api_access_revoked' using errcode = '42501';
  end if;
  if p_expected_app_version_id is null
    or p_chat_id is null or p_chat_id <= 0 or p_chat_id > 4503599627370495
    or p_chips is null or jsonb_typeof(p_chips) <> 'array' or jsonb_array_length(p_chips) > 4
    or p_content_sha256 is null or p_content_sha256 !~ '^[a-f0-9]{64}$'
    or (p_expected_revision is not null and (p_expected_revision < 0 or p_expected_revision > 9007199254740991)) then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;

  -- Fence SQL commit to the exact approved, active app version.
  if not exists (
    select 1
    from atum.apps app
    join atum.app_versions ver on ver.id = app.active_version_id and ver.app_id = app.id
    where app.id = p_app
      and app.status = 'active'
      and app.active_version_id = p_expected_app_version_id
      and ver.status = 'approved'
      and ver.conformance_status = 'passed'
  ) then
    raise exception 'bot_api_access_revoked' using errcode = '42501';
  end if;

  select pw.principal_ref into v_person_ref
  from atum_private.bot_api_pairwise_ids pw
  where pw.app_id = p_app and pw.kind = 'person' and pw.numeric_id = p_chat_id;
  if v_person_ref is null then
    raise exception 'bot_api_not_found' using errcode = '22023';
  end if;

  select u.principal into v_principal
  from atum_private.human_matrix_users u
  join atum.principal_identities pi
    on pi.principal = u.principal and pi.issuer = u.issuer and pi.subject = u.mas_user
  where u.matrix_user = v_person_ref
  limit 1;

  if v_principal is not null then
    select coalesce(b.revision, 0) into v_binding_rev
    from atum_private.bot_panel_bindings b
    where b.app_id = p_app and b.principal = v_principal;
    if not found then
      v_binding_rev := 0;
    end if;

    select cr.room_id into v_canonical_room
    from atum_private.canonical_rooms cr
    where cr.owner = v_principal and cr.app_id = p_app;
  end if;

  -- Authoritative room: canonical room when recorded; fallback to latest admitted
  -- DM only before a canonical room has been recorded for this person+app.
  if v_canonical_room is not null then
    v_room := v_canonical_room;
  else
    select adm.admitted_room_ref into v_room
    from atum_private.bot_api_admissions adm
    where adm.app_id = p_app and adm.chat_id = p_chat_id and adm.mode = 'bot_api'
      and adm.source_kind in ('message', 'start')
    order by adm.admitted_at desc
    limit 1;
  end if;
  if v_room is null then
    raise exception 'bot_api_not_found' using errcode = '22023';
  end if;

  select * into existing
  from atum_private.bot_api_chat_chips c
  where c.app_id = p_app and c.chat_id = p_chat_id
  for update;

  if found then
    v_stored_rev := existing.revision;
    v_binding_matches := (
      not existing.invalidated
      and existing.access_epoch = a.access_epoch
      and existing.app_version_id = p_expected_app_version_id
      and existing.binding_revision = v_binding_rev
      and existing.room_ref = v_room
    );
    -- Compare CAS against the exact revision the CURRENT binding exposes (0 after any transition).
    v_exposed_rev := case when v_binding_matches then existing.revision else 0 end;
  end if;

  if p_expected_revision is not null and v_exposed_rev <> p_expected_revision then
    return jsonb_build_object('conflict', true, 'revision', v_exposed_rev, 'unchanged', false);
  end if;

  is_cleared := jsonb_array_length(p_chips) = 0;

  if found
    and v_binding_matches
    and existing.cleared = is_cleared
    and existing.content_sha256 = p_content_sha256
    and (existing.expires_at is null or existing.expires_at > now_at) then
    return jsonb_build_object('conflict', false, 'revision', existing.revision, 'unchanged', true);
  end if;

  if v_stored_rev >= 9007199254740991 then
    raise exception 'bot_api_id_exhausted' using errcode = '22023';
  end if;
  new_rev := v_stored_rev + 1;

  for i in 0..jsonb_array_length(p_chips) - 1 loop
    elem := p_chips -> i;
    if jsonb_typeof(elem) <> 'object' then
      raise exception 'bot_api_invalid' using errcode = '22023';
    end if;
    inst_id := 'chip_' || atum_private.bot_api_random_text(18);
    stamped := stamped || jsonb_build_array(elem || jsonb_build_object('instance_id', inst_id));
  end loop;

  insert into atum_private.bot_api_chat_chips(
    app_id, chat_id, app_version_id, access_epoch, binding_revision, room_ref,
    revision, invalidated, cleared, chips, content_sha256, expires_at, updated_at
  )
  values (
    p_app, p_chat_id, p_expected_app_version_id, a.access_epoch, v_binding_rev, v_room,
    new_rev, false, is_cleared, stamped, p_content_sha256,
    case when is_cleared then null else p_expires_at end, now_at
  )
  on conflict (app_id, chat_id) do update
  set app_version_id = excluded.app_version_id,
      access_epoch = excluded.access_epoch,
      binding_revision = excluded.binding_revision,
      room_ref = excluded.room_ref,
      revision = excluded.revision,
      invalidated = false,
      cleared = excluded.cleared,
      chips = excluded.chips,
      content_sha256 = excluded.content_sha256,
      expires_at = excluded.expires_at,
      updated_at = excluded.updated_at;

  return jsonb_build_object('conflict', false, 'revision', new_rev, 'unchanged', false);
end $$;

-- 5b. Native client authenticated read: principal + canonical room + binding + version + epoch gated
create function atum.matrix_app_bot_chat_chips_read(
  p_principal uuid,
  p_app uuid,
  p_expected_app_version_id uuid,
  p_room_ref text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  row_chips atum_private.bot_api_chat_chips;
  v_person_ref text;
  v_chat_id bigint;
  v_canonical_room text;
  v_binding_rev bigint := 0;
  now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
  filtered jsonb := '[]'::jsonb;
begin
  perform atum_private.require_app_owner(null::uuid, p_principal);
  if p_expected_app_version_id is null
    or p_room_ref is null or octet_length(p_room_ref) not between 1 and 255 or left(p_room_ref, 1) <> '!' then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;

  select * into a from atum_private.bot_api_apps ba where ba.app_id = p_app;
  if not found or a.transport_mode <> 'bot_api' or a.access_revoked_at is not null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  if not exists (
    select 1
    from atum.apps app
    join atum.app_versions ver on ver.id = app.active_version_id and ver.app_id = app.id
    where app.id = p_app
      and app.status = 'active'
      and app.active_version_id = p_expected_app_version_id
      and ver.status = 'approved'
      and ver.conformance_status = 'passed'
  ) then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  select cr.room_id into v_canonical_room
  from atum_private.canonical_rooms cr
  where cr.owner = p_principal and cr.app_id = p_app;
  if v_canonical_room is distinct from p_room_ref then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  v_person_ref := atum_private.bot_api_person_ref(p_principal);
  if v_person_ref is null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  select pw.numeric_id into v_chat_id
  from atum_private.bot_api_pairwise_ids pw
  where pw.app_id = p_app and pw.kind = 'person' and pw.principal_ref = v_person_ref;
  if v_chat_id is null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  select coalesce(b.revision, 0) into v_binding_rev
  from atum_private.bot_panel_bindings b
  where b.app_id = p_app and b.principal = p_principal;
  if not found then
    v_binding_rev := 0;
  end if;

  select * into row_chips
  from atum_private.bot_api_chat_chips c
  where c.app_id = p_app and c.chat_id = v_chat_id;

  if not found
    or row_chips.invalidated
    or row_chips.access_epoch <> a.access_epoch
    or row_chips.app_version_id <> p_expected_app_version_id
    or row_chips.binding_revision <> v_binding_rev
    or row_chips.room_ref <> p_room_ref then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'cleared', false, 'chips', '[]'::jsonb);
  end if;

  select coalesce(jsonb_agg(c.val order by c.ord), '[]'::jsonb) into filtered
  from jsonb_array_elements(row_chips.chips) with ordinality as c(val, ord)
  where (c.val ->> 'expires_at') ~ '^[0-9]+$'
    and (c.val ->> 'expires_at')::bigint > now_ms
    and not exists (
      select 1 from atum_private.bot_api_chat_chip_dismissals d
      where d.app_id = p_app and d.chat_id = v_chat_id and d.instance_id = (c.val ->> 'instance_id')
    );

  return jsonb_build_object(
    'profile', 'atum.chat-chips/1',
    'revision', row_chips.revision,
    'cleared', row_chips.cleared,
    'chips', filtered
  );
end $$;

-- 5c. Native client authenticated dismiss: idempotent across devices, isolated webhook enqueue
create function atum.matrix_app_bot_chat_chips_dismiss(
  p_principal uuid,
  p_app uuid,
  p_expected_app_version_id uuid,
  p_room_ref text,
  p_instance_id text,
  p_expected_revision bigint
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  w atum_private.bot_api_webhooks;
  row_chips atum_private.bot_api_chat_chips;
  adm atum_private.bot_api_admissions;
  v_person_ref text;
  v_chat_id bigint;
  v_canonical_room text;
  v_binding_rev bigint := 0;
  v_display_name text := 'Atum user';
  now_at timestamptz := clock_timestamp();
  now_ms bigint := floor(extract(epoch from now_at) * 1000)::bigint;
  now_sec bigint := floor(extract(epoch from now_at))::bigint;
  target_chip jsonb;
  remaining_chips jsonb := '[]'::jsonb;
  new_rev bigint;
  u bigint := null;
  update_body jsonb;
  exact_body text;
begin
  perform atum_private.require_app_owner(null::uuid, p_principal);
  if p_expected_app_version_id is null
    or p_room_ref is null or octet_length(p_room_ref) not between 1 and 255 or left(p_room_ref, 1) <> '!'
    or p_instance_id is null or p_instance_id !~ '^chip_[A-Za-z0-9_-]{16,96}$'
    or p_expected_revision is null or p_expected_revision < 1 or p_expected_revision > 9007199254740991 then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;

  a := atum_private.bot_api_app(p_app);
  if a.transport_mode <> 'bot_api' or a.access_revoked_at is not null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'dismissed', false, 'duplicate', false);
  end if;

  if not exists (
    select 1
    from atum.apps app
    join atum.app_versions ver on ver.id = app.active_version_id and ver.app_id = app.id
    where app.id = p_app
      and app.status = 'active'
      and app.active_version_id = p_expected_app_version_id
      and ver.status = 'approved'
      and ver.conformance_status = 'passed'
  ) then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'dismissed', false, 'duplicate', false);
  end if;

  select cr.room_id into v_canonical_room
  from atum_private.canonical_rooms cr
  where cr.owner = p_principal and cr.app_id = p_app;
  if v_canonical_room is distinct from p_room_ref then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'dismissed', false, 'duplicate', false);
  end if;

  v_person_ref := atum_private.bot_api_person_ref(p_principal);
  if v_person_ref is null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'dismissed', false, 'duplicate', false);
  end if;

  select pw.numeric_id into v_chat_id
  from atum_private.bot_api_pairwise_ids pw
  where pw.app_id = p_app and pw.kind = 'person' and pw.principal_ref = v_person_ref;
  if v_chat_id is null then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'dismissed', false, 'duplicate', false);
  end if;

  select coalesce(b.revision, 0) into v_binding_rev
  from atum_private.bot_panel_bindings b
  where b.app_id = p_app and b.principal = p_principal;
  if not found then
    v_binding_rev := 0;
  end if;

  select coalesce(nullif(prev.public_update -> 'message' -> 'from' ->> 'first_name', ''), 'Atum user')
    into v_display_name
  from atum_private.bot_api_admissions prev
  where prev.app_id = p_app and prev.chat_id = v_chat_id and prev.mode = 'bot_api'
    and prev.source_kind in ('message', 'start')
  order by prev.admitted_at desc
  limit 1;
  if v_display_name is null then
    v_display_name := 'Atum user';
  end if;

  select * into row_chips
  from atum_private.bot_api_chat_chips c
  where c.app_id = p_app and c.chat_id = v_chat_id
  for update;

  if not found
    or row_chips.invalidated
    or row_chips.access_epoch <> a.access_epoch
    or row_chips.app_version_id <> p_expected_app_version_id
    or row_chips.binding_revision <> v_binding_rev
    or row_chips.room_ref <> p_room_ref then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', 0, 'dismissed', false, 'duplicate', false);
  end if;

  -- Idempotent replay / second device dismissing the same instance produces zero new effects.
  if exists (
    select 1 from atum_private.bot_api_chat_chip_dismissals d
    where d.app_id = p_app and d.chat_id = v_chat_id and d.instance_id = p_instance_id
  ) then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', row_chips.revision, 'dismissed', true, 'duplicate', true);
  end if;

  if row_chips.revision <> p_expected_revision then
    return jsonb_build_object('conflict', true, 'revision', row_chips.revision);
  end if;

  select c.val into target_chip
  from jsonb_array_elements(row_chips.chips) as c(val)
  where c.val ->> 'instance_id' = p_instance_id
  limit 1;

  if target_chip is null
    or coalesce((target_chip ->> 'dismissible')::boolean, false) = false
    or coalesce(target_chip ->> 'expires_at', '') !~ '^[0-9]+$'
    or (target_chip ->> 'expires_at')::bigint <= now_ms then
    return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', row_chips.revision, 'dismissed', false, 'duplicate', false);
  end if;

  if row_chips.revision >= 9007199254740991 then
    raise exception 'bot_api_id_exhausted' using errcode = '22023';
  end if;
  new_rev := row_chips.revision + 1;

  select coalesce(jsonb_agg(c.val order by c.ord), '[]'::jsonb) into remaining_chips
  from jsonb_array_elements(row_chips.chips) with ordinality as c(val, ord)
  where c.val ->> 'instance_id' <> p_instance_id;

  update atum_private.bot_api_chat_chips c
  set revision = new_rev,
      chips = remaining_chips,
      content_sha256 = encode(extensions.digest(convert_to('dismissed:' || new_rev::text, 'UTF8'), 'sha256'), 'hex'),
      updated_at = now_at
  where c.app_id = p_app and c.chat_id = v_chat_id;

  select * into w from atum_private.bot_api_webhooks wh where wh.app_id = p_app;
  if found and w.url is not null and 'chip_dismiss' = any(w.allowed_updates) then
    u := a.next_update_id;
    if u > 9007199254740991 then
      raise exception 'bot_api_id_exhausted' using errcode = '22023';
    end if;
    update atum_private.bot_api_apps ba set next_update_id = u + 1, updated_at = now_at where ba.app_id = p_app;

    update_body := jsonb_build_object(
      'update_id', u,
      'chip_dismiss', jsonb_build_object(
        'chat', jsonb_build_object('id', v_chat_id, 'type', 'private', 'first_name', v_display_name),
        'from', jsonb_build_object('id', v_chat_id, 'is_bot', false, 'first_name', v_display_name),
        'date', now_sec,
        'chip_id', target_chip ->> 'id',
        'instance_id', p_instance_id,
        'revision', new_rev
      )
    );
    exact_body := update_body::text;

    insert into atum_private.bot_api_admissions(
      app_id, source_transport, room_ref, event_ref, source_kind, mode,
      admitted_room_ref, chat_id, update_id, public_update, access_epoch
    )
    values (
      p_app, 'shell_native', p_room_ref, 'chip_dismiss:' || p_instance_id, 'chip_dismiss', 'bot_api',
      p_room_ref, v_chat_id, u, update_body, a.access_epoch
    )
    returning * into adm;

    insert into atum_private.bot_api_deliveries(
      admission_id, app_id, chat_id, update_id, config_epoch, exact_body, exact_body_sha256
    )
    values (
      adm.id, p_app, v_chat_id, u, a.config_epoch, exact_body,
      encode(extensions.digest(convert_to(exact_body, 'UTF8'), 'sha256'), 'hex')
    );
  end if;

  insert into atum_private.bot_api_chat_chip_dismissals(
    app_id, chat_id, instance_id, chip_id, access_epoch, dismissed_revision, update_id, dismissed_at
  )
  values (
    p_app, v_chat_id, p_instance_id, target_chip ->> 'id', a.access_epoch, new_rev, u, now_at
  );

  return jsonb_build_object('profile', 'atum.chat-chips/1', 'revision', new_rev, 'dismissed', true, 'duplicate', false);
end $$;

-- ---------------------------------------------------------------------------
-- 6. Strict service_role-only EXECUTE grants
-- ---------------------------------------------------------------------------
revoke all on function
  atum.bot_api_webhook_info(uuid),
  atum.bot_api_webhook_set(uuid, bigint, text, text, text[], boolean, integer),
  atum.bot_api_webhook_claim(uuid, text, integer),
  atum.bot_api_webhook_complete(uuid, uuid, text, bigint, bigint, text, timestamptz, text, integer),
  atum.bot_api_operator_replay(uuid, uuid, text),
  atum.bot_api_ratelimit_check(uuid, text, text, integer),
  atum.bot_api_chat_chips_set(uuid, uuid, bigint, jsonb, text, bigint, timestamptz),
  atum.matrix_app_bot_chat_chips_read(uuid, uuid, uuid, text),
  atum.matrix_app_bot_chat_chips_dismiss(uuid, uuid, uuid, text, text, bigint)
  from public, anon, authenticated;

grant execute on function
  atum.bot_api_webhook_info(uuid),
  atum.bot_api_webhook_set(uuid, bigint, text, text, text[], boolean, integer),
  atum.bot_api_webhook_claim(uuid, text, integer),
  atum.bot_api_webhook_complete(uuid, uuid, text, bigint, bigint, text, timestamptz, text, integer),
  atum.bot_api_operator_replay(uuid, uuid, text),
  atum.bot_api_ratelimit_check(uuid, text, text, integer),
  atum.bot_api_chat_chips_set(uuid, uuid, bigint, jsonb, text, bigint, timestamptz),
  atum.matrix_app_bot_chat_chips_read(uuid, uuid, uuid, text),
  atum.matrix_app_bot_chat_chips_dismiss(uuid, uuid, uuid, text, text, bigint)
  to service_role;

commit;
