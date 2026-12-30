-- Bot API live-canary corrections: allow short multi-part replies and prevent
-- small Retry-After values from defeating the mature webhook retry ladder.
begin;
set local lock_timeout = '5s';

create or replace function atum.bot_api_ratelimit_check(
  p_app uuid,
  p_bucket text,
  p_subject text,
  p_cost integer default 1
) returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, pg_temp
as $$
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
  if p_bucket not in ('token_api', 'chat_send', 'chat_action', 'webhook_config')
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

    select * into bot_row
    from atum_private.bot_api_rate_limits
    where app_id = p_app and bucket = 'chat_send_bot' and subject = 'bot'
    for update;
    select * into second_row
    from atum_private.bot_api_rate_limits
    where app_id = p_app and bucket = 'chat_send_second' and subject = p_subject
    for update;
    select * into minute_row
    from atum_private.bot_api_rate_limits
    where app_id = p_app and bucket = 'chat_send_minute' and subject = p_subject
    for update;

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

    update atum_private.bot_api_rate_limits
    set tokens = bot_available, updated_at = now_at
    where app_id = p_app and bucket = 'chat_send_bot' and subject = 'bot';
    update atum_private.bot_api_rate_limits
    set tokens = second_available, updated_at = now_at
    where app_id = p_app and bucket = 'chat_send_second' and subject = p_subject;
    update atum_private.bot_api_rate_limits
    set tokens = minute_available, updated_at = now_at
    where app_id = p_app and bucket = 'chat_send_minute' and subject = p_subject;
    remaining := floor(least(bot_available, second_available, minute_available))::integer;
  else
    select x.capacity, x.refill into capacity, refill
    from (values
      ('token_api', 60::numeric, 60::numeric),
      ('webhook_config', 10::numeric, 1::numeric / 6),
      ('chat_action', 1::numeric, 1::numeric / 3)
    ) x(bucket, capacity, refill)
    where x.bucket = p_bucket;
    if p_cost > capacity then
      raise exception 'bot_api_invalid' using errcode = '22023';
    end if;
    insert into atum_private.bot_api_rate_limits(app_id, bucket, subject, tokens, updated_at)
    values (p_app, p_bucket, p_subject, capacity, now_at)
    on conflict do nothing;
    select * into r
    from atum_private.bot_api_rate_limits
    where app_id = p_app and bucket = p_bucket and subject = p_subject
    for update;
    available := least(capacity, r.tokens + greatest(0, extract(epoch from now_at - r.updated_at)) * refill);
    allowed := available >= p_cost;
    if allowed then
      available := available - p_cost;
    else
      retry := ceil((p_cost - available) / refill)::integer;
    end if;
    update atum_private.bot_api_rate_limits
    set tokens = available, updated_at = now_at
    where app_id = p_app and bucket = p_bucket and subject = p_subject;
    remaining := floor(available)::integer;
  end if;

  return jsonb_build_object('allowed', allowed, 'retry_after', retry, 'remaining', remaining);
end
$$;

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
language plpgsql
security definer
set search_path = pg_catalog, pg_temp
as $$
declare
  d atum_private.bot_api_deliveries;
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
    effective := 'paused';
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

  return jsonb_build_object('state', effective, 'update_id', d.update_id);
end
$$;

revoke all on function atum.bot_api_ratelimit_check(uuid, text, text, integer)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.bot_api_ratelimit_check(uuid, text, text, integer) to service_role;
revoke all on function atum.bot_api_webhook_complete(uuid, uuid, text, bigint, bigint, text, timestamptz, text, integer)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.bot_api_webhook_complete(uuid, uuid, text, bigint, bigint, text, timestamptz, text, integer)
  to service_role;

commit;
