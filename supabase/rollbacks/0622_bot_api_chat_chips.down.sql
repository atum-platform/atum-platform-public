-- Rollback for 0622_bot_api_chat_chips.sql.
-- Safe to run after 1.3 data exists: drops triggers, 1.3 RPCs & tables, removes
-- chip_dismiss admissions/deliveries, normalizes webhook subscriptions to ['message'],
-- removes chat_chips rate-limit rows, and restores 0315/0319/0350 constraints & functions.
begin;
set local lock_timeout = '5s';

drop trigger if exists bot_api_chat_chips_binding_invalidate on atum_private.bot_panel_bindings;
drop trigger if exists bot_api_chat_chips_canonical_room_invalidate on atum_private.canonical_rooms;
drop function if exists atum_private.bot_api_chat_chips_on_binding_change();
drop function if exists atum_private.bot_api_chat_chips_on_room_change();
drop function if exists atum_private.bot_api_chat_chips_invalidate_principal(uuid, uuid);

drop function if exists atum.matrix_app_bot_chat_chips_dismiss(uuid, uuid, uuid, text, text, bigint);
drop function if exists atum.matrix_app_bot_chat_chips_read(uuid, uuid, uuid, text);
drop function if exists atum.bot_api_chat_chips_set(uuid, uuid, bigint, jsonb, text, bigint, timestamptz);

drop table if exists atum_private.bot_api_chat_chip_dismissals;
drop table if exists atum_private.bot_api_chat_chips;

-- Clean 1.3-only data before narrowing CHECK constraints back to v1.1/1.2.
delete from atum_private.bot_api_admissions where source_kind = 'chip_dismiss' or source_transport = 'shell_native';
delete from atum_private.bot_api_rate_limits where bucket = 'chat_chips';
update atum_private.bot_api_webhooks set allowed_updates = array['message']::text[]
  where allowed_updates is distinct from array['message']::text[];

alter table atum_private.bot_api_webhooks drop constraint if exists bot_api_webhooks_allowed_updates_check;
alter table atum_private.bot_api_webhooks add check (allowed_updates = array['message']::text[]);

alter table atum_private.bot_api_admissions drop constraint if exists bot_api_admissions_source_transport_check;
alter table atum_private.bot_api_admissions drop constraint if exists bot_api_admissions_source_kind_check;
alter table atum_private.bot_api_admissions add check (source_transport = 'client_sync');
alter table atum_private.bot_api_admissions add check (source_kind in ('message', 'start'));

alter table atum_private.bot_api_rate_limits drop constraint if exists bot_api_rate_limits_bucket_check;
alter table atum_private.bot_api_rate_limits add check (bucket in ('token_api','webhook_config','chat_send_bot','chat_send_second','chat_send_minute','chat_action'));

create or replace function atum.bot_api_webhook_info(p_app uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum_private.bot_api_apps; w atum_private.bot_api_webhooks; info jsonb;
begin
  a := atum_private.bot_api_app(p_app);
  select * into w from atum_private.bot_api_webhooks where app_id = p_app;
  info := jsonb_build_object(
    'url', coalesce(w.url, ''),
    'has_custom_certificate', false,
    'pending_update_count', (select least(10000, count(*)) from atum_private.bot_api_deliveries where app_id = p_app and state in ('pending','retry','leased','paused')),
    'allowed_updates', array['message']::text[],
    'max_connections', coalesce(w.max_connections, 8)
  );
  if w.last_error_at is not null then info := info || jsonb_build_object('last_error_date', floor(extract(epoch from w.last_error_at))::bigint); end if;
  if w.last_error is not null then info := info || jsonb_build_object('last_error_message', w.last_error); end if;
  return jsonb_build_object('config_epoch', a.config_epoch, 'info', info);
end $$;

create or replace function atum.bot_api_webhook_set(
  p_app uuid, p_expected_epoch bigint, p_url text, p_secret_token text,
  p_allowed_updates text[], p_drop_pending boolean default false, p_max_connections integer default 8
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum_private.bot_api_apps; dropped bigint := 0; resumed boolean := false; new_epoch bigint; endpoint_host text; allowed_hosts text[];
begin
  a := atum_private.bot_api_app(p_app);
  if a.config_epoch <> p_expected_epoch then raise exception 'bot_api_stale_epoch' using errcode = 'PT409'; end if;
  if (p_url is null) <> (p_secret_token is null) or p_allowed_updates is distinct from array['message']::text[] or p_max_connections is null
    or p_max_connections not between 1 and 8 or p_drop_pending is null then raise exception 'bot_api_invalid' using errcode = '22023'; end if;
  if p_url is not null then
    if p_url !~ '^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?:/[^#]*)?$'
      or p_secret_token !~ '^[A-Za-z0-9_-]+$' or char_length(p_secret_token) not between 1 and 256 then raise exception 'bot_api_invalid' using errcode = '22023'; end if;
    endpoint_host := lower(split_part(split_part(p_url, '://', 2), '/', 1));
    allowed_hosts := atum_private.bot_api_webhook_allowed_hosts(p_app);
    if endpoint_host <> all(allowed_hosts) then raise exception 'bot_api_webhook_url_denied' using errcode = '22023'; end if;
  end if;
  resumed := exists(select 1 from atum_private.bot_api_webhooks where app_id = p_app and paused_at is not null);
  new_epoch := a.config_epoch + 1;
  if p_drop_pending then
    update atum_private.bot_api_deliveries set state = 'dead_letter', terminal_reason = 'dropped_by_config', terminal_at = clock_timestamp(), lease_owner = null, lease_expires_at = null, updated_at = clock_timestamp() where app_id = p_app and state in ('pending','retry','leased','paused');
    get diagnostics dropped = row_count;
    if dropped > 0 then perform atum_private.bot_api_audit(p_app, 'drop_pending', null, 'dropped_by_config', jsonb_build_object('count', dropped)); end if;
  else
    update atum_private.bot_api_deliveries set state = 'retry', config_epoch = new_epoch, next_attempt_at = clock_timestamp(), failure_started_at = null, lease_owner = null, lease_expires_at = null, terminal_reason = null, terminal_at = null, updated_at = clock_timestamp() where app_id = p_app and state in ('pending','retry','leased','paused');
  end if;
  insert into atum_private.bot_api_webhooks(app_id, url, secret_token, allowed_updates, max_connections, paused_at, pause_reason)
  values (p_app, p_url, p_secret_token, p_allowed_updates, p_max_connections, null, null)
  on conflict (app_id) do update set url = excluded.url, secret_token = excluded.secret_token, allowed_updates = excluded.allowed_updates, max_connections = excluded.max_connections, paused_at = null, pause_reason = null, updated_at = clock_timestamp();
  update atum_private.bot_api_apps set config_epoch = new_epoch, updated_at = clock_timestamp() where app_id = p_app;
  return jsonb_build_object('config_epoch', new_epoch, 'dropped', dropped, 'resumed', resumed);
end $$;

create or replace function atum.bot_api_webhook_claim(p_app uuid, p_lease_owner text, p_limit integer default 8) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum_private.bot_api_apps; w atum_private.bot_api_webhooks; r atum_private.bot_api_deliveries; items jsonb := '[]'; effective_limit integer; allowed_hosts text[];
begin
  a := atum_private.bot_api_app(p_app);
  if coalesce(octet_length(p_lease_owner), 0) not between 1 and 128 or p_limit not between 1 and 8 then raise exception 'bot_api_invalid' using errcode = '22023'; end if;
  allowed_hosts := atum_private.bot_api_webhook_allowed_hosts(p_app);
  if cardinality(allowed_hosts) = 0 then return items; end if;
  select * into w from atum_private.bot_api_webhooks where app_id = p_app;
  if not found or w.url is null or w.paused_at is not null then return items; end if;
  effective_limit := least(p_limit, w.max_connections);
  update atum_private.bot_api_deliveries set state = 'retry', lease_owner = null, lease_expires_at = null, next_attempt_at = clock_timestamp(), updated_at = clock_timestamp() where app_id = p_app and state = 'leased' and lease_expires_at <= clock_timestamp();
  for r in select d.* from atum_private.bot_api_deliveries d where d.app_id = p_app and d.state in ('pending','retry') and d.next_attempt_at <= clock_timestamp()
    and not exists(select 1 from atum_private.bot_api_deliveries h where h.app_id = d.app_id and h.chat_id = d.chat_id and h.update_id < d.update_id and h.state in ('pending','retry','leased','paused'))
    order by d.update_id for update skip locked limit effective_limit loop
    update atum_private.bot_api_deliveries set state = 'leased', attempt = attempt + 1, failure_started_at = coalesce(failure_started_at, clock_timestamp()), lease_owner = p_lease_owner, lease_fence = lease_fence + 1, lease_expires_at = clock_timestamp() + interval '30 seconds', updated_at = clock_timestamp() where delivery_id = r.delivery_id returning * into r;
    items := items || jsonb_build_array(jsonb_build_object('delivery_id', r.delivery_id, 'app_id', r.app_id, 'bot_id', a.bot_id, 'chat_id', r.chat_id, 'update_id', r.update_id, 'config_epoch', r.config_epoch, 'lease_owner', r.lease_owner, 'lease_fence', r.lease_fence, 'lease_expires_at', r.lease_expires_at, 'attempt', r.attempt, 'endpoint', w.url, 'allowed_hosts', allowed_hosts, 'secret_token', w.secret_token, 'exact_body', r.exact_body, 'exact_body_sha256', r.exact_body_sha256));
  end loop;
  return items;
end $$;

create or replace function atum.bot_api_webhook_complete(
  p_app uuid, p_delivery uuid, p_lease_owner text, p_lease_fence bigint, p_config_epoch bigint,
  p_outcome text, p_retry_at timestamptz default null, p_reason text default null, p_http_status integer default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare d atum_private.bot_api_deliveries; effective text; elapsed interval; base_seconds numeric; cap_seconds numeric; next_at timestamptz; now_at timestamptz := clock_timestamp();
begin
  select * into d from atum_private.bot_api_deliveries where app_id = p_app and delivery_id = p_delivery for update;
  if not found or d.state <> 'leased' or d.lease_owner <> p_lease_owner or d.lease_fence <> p_lease_fence or d.lease_expires_at <= now_at or d.config_epoch <> p_config_epoch then raise exception 'bot_api_lease_lost' using errcode = 'PT409'; end if;
  if p_outcome not in ('accepted','retry','paused','dead_letter','terminal_not_received','quarantined') or (p_http_status is not null and p_http_status not between 100 and 599) then raise exception 'bot_api_invalid' using errcode = '22023'; end if;
  elapsed := now_at - d.failure_started_at;
  if p_outcome = 'quarantined' then effective := 'quarantined';
  elsif p_outcome = 'accepted' then if p_http_status is not null and p_http_status not between 200 and 299 then raise exception 'bot_api_invalid' using errcode = '22023'; end if; effective := 'accepted';
  elsif p_http_status between 200 and 299 then raise exception 'bot_api_invalid' using errcode = '22023';
  elsif p_http_status in (401, 403, 404, 405, 410) or p_http_status between 300 and 399 then effective := 'paused';
  elsif p_http_status in (400, 413, 415, 422) and d.attempt >= 5 and elapsed >= interval '10 minutes' then effective := 'dead_letter';
  elsif elapsed >= interval '2 hours' then effective := 'terminal_not_received';
  else effective := 'retry'; end if;
  if effective = 'retry' then
    base_seconds := case when d.attempt <= 1 then 1 when d.attempt = 2 then 5 when d.attempt = 3 then 30 when d.attempt = 4 then 120 else 600 end;
    cap_seconds := case when elapsed < interval '2 hours' then 600 else 1800 end;
    if p_retry_at is not null then next_at := greatest(now_at, least(p_retry_at, now_at + make_interval(secs => cap_seconds::double precision)));
    else next_at := now_at + make_interval(secs => least(cap_seconds, base_seconds * (0.8 + random() * 0.4))::double precision); end if;
    if d.attempt >= 5 and p_retry_at is not null then next_at := greatest(next_at, now_at + make_interval(secs => least(cap_seconds, base_seconds)::double precision)); end if;
  end if;
  update atum_private.bot_api_deliveries set state = effective, next_attempt_at = coalesce(next_at, next_attempt_at), terminal_reason = p_reason, terminal_at = case when effective in ('accepted','dead_letter','terminal_not_received','quarantined') then now_at end, lease_owner = null, lease_expires_at = null, updated_at = now_at where delivery_id = p_delivery;
  if effective = 'accepted' then
    update atum_private.bot_api_webhooks set paused_at = null, pause_reason = null, last_error_at = null, last_error = null, last_2xx_at = now_at, updated_at = now_at where app_id = p_app;
    update atum_private.bot_api_deliveries set state = 'retry', next_attempt_at = now_at, failure_started_at = null, terminal_reason = null, terminal_at = null, updated_at = now_at where app_id = p_app and delivery_id <> p_delivery and state in ('retry','paused');
  elsif effective = 'paused' then
    update atum_private.bot_api_webhooks set paused_at = coalesce(paused_at, now_at), pause_reason = coalesce(p_reason, 'http_' || p_http_status::text), last_error_at = now_at, last_error = p_reason, updated_at = now_at where app_id = p_app;
  elsif p_reason is not null then
    update atum_private.bot_api_webhooks set last_error_at = now_at, last_error = p_reason, updated_at = now_at where app_id = p_app;
  end if;
  return jsonb_build_object('state', effective, 'update_id', d.update_id);
end $$;

create or replace function atum.bot_api_operator_replay(p_app uuid, p_delivery uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum_private.bot_api_apps; d atum_private.bot_api_deliveries;
begin
  a := atum_private.bot_api_app(p_app);
  if coalesce(octet_length(p_reason), 0) not between 1 and 256 then raise exception 'bot_api_invalid' using errcode = '22023'; end if;
  select * into d from atum_private.bot_api_deliveries where app_id = p_app and delivery_id = p_delivery for update;
  if not found then raise exception 'bot_api_not_found' using errcode = '22023'; end if;
  if d.state not in ('accepted','dead_letter','terminal_not_received','quarantined') then raise exception 'bot_api_not_reservable' using errcode = 'PT409'; end if;
  update atum_private.bot_api_webhooks set paused_at = null, pause_reason = null, last_error_at = null, last_error = null, updated_at = clock_timestamp() where app_id = p_app;
  update atum_private.bot_api_deliveries set state = 'retry', failure_started_at = null, next_attempt_at = clock_timestamp(), terminal_reason = null, terminal_at = null, updated_at = clock_timestamp() where app_id = p_app and state in ('retry','paused');
  update atum_private.bot_api_deliveries set state = 'retry', attempt = 0, failure_started_at = null, next_attempt_at = clock_timestamp(), config_epoch = a.config_epoch, lease_owner = null, lease_expires_at = null, terminal_reason = null, terminal_at = null, updated_at = clock_timestamp() where delivery_id = p_delivery;
  perform atum_private.bot_api_audit(p_app, 'delivery_replay', p_delivery, p_reason);
  return jsonb_build_object('state', 'retry', 'update_id', d.update_id);
end $$;

create or replace function atum.bot_api_ratelimit_check(
  p_app uuid, p_bucket text, p_subject text, p_cost integer default 1
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare capacity numeric; refill numeric; r atum_private.bot_api_rate_limits;
  bot_row atum_private.bot_api_rate_limits; second_row atum_private.bot_api_rate_limits; minute_row atum_private.bot_api_rate_limits;
  now_at timestamptz := clock_timestamp(); available numeric; bot_available numeric; second_available numeric; minute_available numeric;
  allowed boolean; retry integer := 0; remaining integer;
begin
  perform atum_private.bot_api_app(p_app);
  if p_bucket not in ('token_api', 'chat_send', 'chat_action', 'webhook_config') or coalesce(octet_length(p_subject), 0) not between 1 and 255 or p_cost <= 0 then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;
  if p_bucket = 'chat_send' then
    if p_cost > 1 then raise exception 'bot_api_invalid' using errcode = '22023'; end if;
    insert into atum_private.bot_api_rate_limits(app_id, bucket, subject, tokens, updated_at)
    values (p_app, 'chat_send_bot', 'bot', 30, now_at), (p_app, 'chat_send_second', p_subject, 3, now_at), (p_app, 'chat_send_minute', p_subject, 20, now_at) on conflict do nothing;
    select * into bot_row from atum_private.bot_api_rate_limits where app_id = p_app and bucket = 'chat_send_bot' and subject = 'bot' for update;
    select * into second_row from atum_private.bot_api_rate_limits where app_id = p_app and bucket = 'chat_send_second' and subject = p_subject for update;
    select * into minute_row from atum_private.bot_api_rate_limits where app_id = p_app and bucket = 'chat_send_minute' and subject = p_subject for update;
    bot_available := least(30, bot_row.tokens + greatest(0, extract(epoch from now_at - bot_row.updated_at)) * 30);
    second_available := least(3, second_row.tokens + greatest(0, extract(epoch from now_at - second_row.updated_at)));
    minute_available := least(20, minute_row.tokens + greatest(0, extract(epoch from now_at - minute_row.updated_at)) / 3);
    allowed := least(bot_available, second_available, minute_available) >= p_cost;
    if allowed then bot_available := bot_available - p_cost; second_available := second_available - p_cost; minute_available := minute_available - p_cost;
    else retry := greatest(ceil(greatest(0, p_cost - bot_available) / 30), ceil(greatest(0, p_cost - second_available)), ceil(greatest(0, p_cost - minute_available) * 3))::integer; end if;
    update atum_private.bot_api_rate_limits set tokens = bot_available, updated_at = now_at where app_id = p_app and bucket = 'chat_send_bot' and subject = 'bot';
    update atum_private.bot_api_rate_limits set tokens = second_available, updated_at = now_at where app_id = p_app and bucket = 'chat_send_second' and subject = p_subject;
    update atum_private.bot_api_rate_limits set tokens = minute_available, updated_at = now_at where app_id = p_app and bucket = 'chat_send_minute' and subject = p_subject;
    remaining := floor(least(bot_available, second_available, minute_available))::integer;
  else
    select x.capacity, x.refill into capacity, refill from (values ('token_api', 60::numeric, 60::numeric), ('webhook_config', 10::numeric, 1::numeric / 6), ('chat_action', 1::numeric, 1::numeric / 3)) x(bucket, capacity, refill) where x.bucket = p_bucket;
    if p_cost > capacity then raise exception 'bot_api_invalid' using errcode = '22023'; end if;
    insert into atum_private.bot_api_rate_limits(app_id, bucket, subject, tokens, updated_at) values (p_app, p_bucket, p_subject, capacity, now_at) on conflict do nothing;
    select * into r from atum_private.bot_api_rate_limits where app_id = p_app and bucket = p_bucket and subject = p_subject for update;
    available := least(capacity, r.tokens + greatest(0, extract(epoch from now_at - r.updated_at)) * refill);
    allowed := available >= p_cost;
    if allowed then available := available - p_cost; else retry := greatest(1, ceil(greatest(0, p_cost - available) / refill))::integer; end if;
    update atum_private.bot_api_rate_limits set tokens = available, updated_at = now_at where app_id = p_app and bucket = p_bucket and subject = p_subject;
    remaining := floor(available)::integer;
  end if;
  return jsonb_build_object('allowed', allowed, 'retry_after', retry, 'remaining', remaining);
end $$;

revoke all on function
  atum.bot_api_webhook_info(uuid),
  atum.bot_api_webhook_set(uuid, bigint, text, text, text[], boolean, integer),
  atum.bot_api_webhook_claim(uuid, text, integer),
  atum.bot_api_webhook_complete(uuid, uuid, text, bigint, bigint, text, timestamptz, text, integer),
  atum.bot_api_operator_replay(uuid, uuid, text),
  atum.bot_api_ratelimit_check(uuid, text, text, integer)
  from public, anon, authenticated;
grant execute on function
  atum.bot_api_webhook_info(uuid),
  atum.bot_api_webhook_set(uuid, bigint, text, text, text[], boolean, integer),
  atum.bot_api_webhook_claim(uuid, text, integer),
  atum.bot_api_webhook_complete(uuid, uuid, text, bigint, bigint, text, timestamptz, text, integer),
  atum.bot_api_operator_replay(uuid, uuid, text),
  atum.bot_api_ratelimit_check(uuid, text, text, integer)
  to service_role;

commit;
