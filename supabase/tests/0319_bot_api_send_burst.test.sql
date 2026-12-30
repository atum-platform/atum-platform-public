begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();
-- 0629: Bot API admission refuses a bot that is neither active nor in acceptance, and the seed
-- rows start in provisioning, so this fixture activates them explicitly.
update atum_private.app_bots set state='active'
  where app_id in ('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003');

select is(
  atum.bot_api_app_register('00000000-0000-4000-8000-000000000003')->>'mode',
  'bot_api',
  'the burst fixture registration defaults to Bot API mode'
);
select is(
  atum.bot_api_operator_set_mode(
    '00000000-0000-4000-8000-000000000003', 'legacy_turn', '0319 legacy fixture'
  )->>'mode',
  'legacy_turn',
  'the pre-ingress legacy fixture uses the audited operator path'
);
select ok(
  has_function_privilege('service_role', 'atum.bot_api_ratelimit_check(uuid,text,text,integer)', 'execute')
    and has_function_privilege('service_role', 'atum.bot_api_webhook_complete(uuid,uuid,text,bigint,bigint,text,timestamp with time zone,text,integer)', 'execute')
    and not has_function_privilege('authenticated', 'atum.bot_api_ratelimit_check(uuid,text,text,integer)', 'execute')
    and not has_function_privilege('authenticated', 'atum.bot_api_webhook_complete(uuid,uuid,text,bigint,bigint,text,timestamp with time zone,text,integer)', 'execute'),
  '0319 keeps both replacement functions service-role only'
);

select is(
  (select count(*) from generate_series(1, 3) where
    (atum.bot_api_ratelimit_check(
      '00000000-0000-4000-8000-000000000003', 'chat_send', 'burst-chat', 1
    )->>'allowed')::boolean),
  3::bigint,
  'three immediate sends consume the per-chat burst'
);
create temporary table fourth_send as
select atum.bot_api_ratelimit_check(
  '00000000-0000-4000-8000-000000000003', 'chat_send', 'burst-chat', 1
) item;
select is((select item->>'allowed' from fourth_send), 'false', 'the immediate fourth send is refused for HTTP 429 mapping');
select is((select item->>'retry_after' from fourth_send), '1', 'the fourth send returns retry_after 1');
select pg_sleep(1);
select is(
  atum.bot_api_ratelimit_check(
    '00000000-0000-4000-8000-000000000003', 'chat_send', 'burst-chat', 1
  )->>'allowed',
  'true',
  'one second refills exactly one per-chat send token'
);
select lives_ok(
  $$select atum.bot_api_ratelimit_check(
    '00000000-0000-4000-8000-000000000003', 'chat_send', 'minute-only-chat', 1
  )$$,
  'the minute-only fixture initializes all three send buckets'
);
update atum_private.bot_api_rate_limits
set tokens = case
    when bucket = 'chat_send_bot' then 30
    when bucket = 'chat_send_second' then 3
    else 0
  end,
  updated_at = clock_timestamp()
where app_id = '00000000-0000-4000-8000-000000000003'
  and ((bucket = 'chat_send_bot' and subject = 'bot')
    or (bucket in ('chat_send_second', 'chat_send_minute') and subject = 'minute-only-chat'));
create temporary table minute_only_refusal as
select atum.bot_api_ratelimit_check(
  '00000000-0000-4000-8000-000000000003', 'chat_send', 'minute-only-chat', 1
) item;
select is(
  (select item->>'retry_after' from minute_only_refusal),
  '3',
  'an exhausted per-minute bucket alone returns retry_after 3'
);

select is(
  atum.bot_api_operator_set_mode(
    '00000000-0000-4000-8000-000000000003', 'bot_api', '0319 retry floor proof'
  )->>'mode',
  'bot_api',
  'the webhook fixture enables Bot API ingress'
);
insert into atum.app_versions(
  id,app_id,version,runtime_kind,runtime_base_url,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at
) values(
  '31900000-0000-4000-8000-000000000003','00000000-0000-4000-8000-000000000003',
  '0319.webhook.fixture','remote','https://andy.atumplatform.com',2,repeat('3',64),
  'approved','passed',repeat('4',64),clock_timestamp(),clock_timestamp()
);
update atum.apps set active_version_id='31900000-0000-4000-8000-000000000003'
where id='00000000-0000-4000-8000-000000000003';
select is(
  atum.bot_api_webhook_set(
    '00000000-0000-4000-8000-000000000003',
    1,
    (select rtrim(v.runtime_base_url,'/')||'/hook' from atum.apps a
      join atum.app_versions v on v.id=a.active_version_id
      where a.id='00000000-0000-4000-8000-000000000003'),
    'secret_0319',
    array['message'],
    false,
    1
  )->>'config_epoch',
  '2',
  'the webhook fixture installs an active endpoint'
);
select lives_ok(
  $$select atum.bot_api_ingress_admit(
    '00000000-0000-4000-8000-000000000003',
    'client_sync',
    'room-0319',
    'event-0319',
    'message',
    'room-0319',
    '{"sender_principal_ref":"person:0319","timestamp":1792994400,"kind":"text","text":"retry floor"}'::jsonb
  )$$,
  'the webhook fixture creates one delivery'
);
create temporary table retry_claim as
select atum.bot_api_webhook_claim(
  '00000000-0000-4000-8000-000000000003', 'host-0319', 1
)->0 item;
update atum_private.bot_api_deliveries
set attempt = 4
where delivery_id = (select (item->>'delivery_id')::uuid from retry_claim);
select is(
  atum.bot_api_webhook_complete(
    '00000000-0000-4000-8000-000000000003',
    (select (item->>'delivery_id')::uuid from retry_claim),
    'host-0319',
    (select (item->>'lease_fence')::bigint from retry_claim),
    (select (item->>'config_epoch')::bigint from retry_claim),
    'retry',
    clock_timestamp() + interval '1 second',
    'server error',
    500
  )->>'state',
  'retry',
  'attempt four remains retryable with a short Retry-After'
);
select ok(
  (select next_attempt_at < updated_at + interval '10 minutes'
    from atum_private.bot_api_deliveries
    where delivery_id = (select (item->>'delivery_id')::uuid from retry_claim)),
  'attempt four keeps a short Retry-After below the ten-minute cap'
);

update atum_private.bot_api_deliveries
set next_attempt_at = clock_timestamp()
where delivery_id = (select (item->>'delivery_id')::uuid from retry_claim);
drop table retry_claim;
create temporary table retry_claim as
select atum.bot_api_webhook_claim(
  '00000000-0000-4000-8000-000000000003', 'host-0319', 1
)->0 item;
select setseed(0.25);
select is(
  atum.bot_api_webhook_complete(
    '00000000-0000-4000-8000-000000000003',
    (select (item->>'delivery_id')::uuid from retry_claim),
    'host-0319',
    (select (item->>'lease_fence')::bigint from retry_claim),
    (select (item->>'config_epoch')::bigint from retry_claim),
    'retry',
    null,
    'server error',
    500
  )->>'state',
  'retry',
  'attempt five remains retryable without Retry-After'
);
select ok(
  (select next_attempt_at >= updated_at + interval '8 minutes'
      and next_attempt_at < updated_at + interval '10 minutes'
    from atum_private.bot_api_deliveries
    where delivery_id = (select (item->>'delivery_id')::uuid from retry_claim)),
  'attempt five without Retry-After retains the ladder jitter range'
);

update atum_private.bot_api_deliveries
set attempt = 4, next_attempt_at = clock_timestamp()
where delivery_id = (select (item->>'delivery_id')::uuid from retry_claim);
drop table retry_claim;
create temporary table retry_claim as
select atum.bot_api_webhook_claim(
  '00000000-0000-4000-8000-000000000003', 'host-0319', 1
)->0 item;
select is(
  atum.bot_api_webhook_complete(
    '00000000-0000-4000-8000-000000000003',
    (select (item->>'delivery_id')::uuid from retry_claim),
    'host-0319',
    (select (item->>'lease_fence')::bigint from retry_claim),
    (select (item->>'config_epoch')::bigint from retry_claim),
    'retry',
    clock_timestamp() + interval '1 second',
    'server error',
    500
  )->>'state',
  'retry',
  'attempt five remains retryable with Retry-After'
);
select ok(
  (select next_attempt_at >= updated_at + interval '10 minutes'
      and next_attempt_at <= updated_at + interval '10 minutes 1 second'
    from atum_private.bot_api_deliveries
    where delivery_id = (select (item->>'delivery_id')::uuid from retry_claim)),
  'attempt five floors Retry-After 1 at the ten-minute ladder step'
);

select * from finish();
rollback;
