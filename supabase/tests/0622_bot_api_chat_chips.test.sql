begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(17);

-- ---------------------------------------------------------------------------
-- 1. Tables, RLS, and zero non-service privileges
-- ---------------------------------------------------------------------------
select has_table('atum_private', 'bot_api_chat_chips', 'bot_api_chat_chips table exists');
select has_table('atum_private', 'bot_api_chat_chip_dismissals', 'bot_api_chat_chip_dismissals table exists');

select ok(
  (select bool_and(relrowsecurity)
   from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'atum_private'
     and c.relname in ('bot_api_chat_chips', 'bot_api_chat_chip_dismissals')),
  'RLS enabled on both chat chips tables'
);

select ok(
  not has_table_privilege('anon', 'atum_private.bot_api_chat_chips', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.bot_api_chat_chips', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.bot_api_chat_chips', 'SELECT')
  and not has_table_privilege('anon', 'atum_private.bot_api_chat_chip_dismissals', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.bot_api_chat_chip_dismissals', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.bot_api_chat_chip_dismissals', 'SELECT'),
  'no direct table grants on private chat chips tables'
);

-- ---------------------------------------------------------------------------
-- 2. RPC existence and strict service_role-only EXECUTE grants
-- ---------------------------------------------------------------------------
select ok(
  exists (
    select 1
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'atum'
      and p.proname = 'bot_api_chat_chips_set'
  ),
  'bot_api_chat_chips_set exists'
);
select has_function('atum', 'matrix_app_bot_chat_chips_read', array['uuid','uuid','uuid','text'], 'matrix_app_bot_chat_chips_read exists');
select has_function('atum', 'matrix_app_bot_chat_chips_dismiss', array['uuid','uuid','uuid','text','text','bigint'], 'matrix_app_bot_chat_chips_dismiss exists');

select ok(
  bool_and(
    not has_function_privilege('anon', p.oid, 'EXECUTE')
    and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
    and has_function_privilege('service_role', p.oid, 'EXECUTE')
  )
  and count(*) >= 3,
  'all 1.3 RPCs are exclusively executable by service_role'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum'
  and p.proname in (
    'bot_api_chat_chips_set',
    'matrix_app_bot_chat_chips_read',
    'matrix_app_bot_chat_chips_dismiss'
  );

-- ---------------------------------------------------------------------------
-- 3. End-to-end behavioral proofs on a neutral test app
-- ---------------------------------------------------------------------------
do $$
declare
  v_app uuid := '62200000-0000-4000-8000-000000000010';
  v_ver uuid := '62200000-0000-4000-8000-000000000011';
  v_ver2 uuid := '62200000-0000-4000-8000-000000000012';
  v_bot_principal uuid := '62200000-0000-4000-8000-00000000b001';
  v_principal uuid := '62200000-0000-4000-8000-000000000001';
  v_other_principal uuid := '62200000-0000-4000-8000-000000000002';
  v_room text := '!chipsroom0622:chat.example';
  v_room2 text := '!chipsroom0622b:chat.example';
  v_wrong_room text := '!otherroom0622:chat.example';
  v_matrix_user text := '@chips_person_0622:atumplatform.com';
  v_other_matrix_user text := '@chips_other_0622:atumplatform.com';
  v_chat_id bigint;
  v_future_ms bigint := floor(extract(epoch from (clock_timestamp() + interval '1 day')) * 1000)::bigint;
  v_past_ms bigint := floor(extract(epoch from (clock_timestamp() - interval '1 hour')) * 1000)::bigint;
  v_sha1 text := repeat('a', 64);
  v_sha2 text := repeat('b', 64);
  v_sha3 text := repeat('c', 64);
  v_sha_empty text := repeat('0', 64);
  v_res jsonb;
  v_read jsonb;
  v_inst text;
  v_epoch bigint;
  v_delivery_count integer;
  v_claim jsonb;
  v_dismiss_delivery uuid;
  v_dismiss_fence bigint;
  v_dismiss_epoch bigint;
  v_paused timestamptz;
begin
  -- Seed neutral app, approved version, bot, principals (alphanumeric MAS subjects per 0177), canonical room, and admitted DM
  insert into atum.principals(id, kind, state) values
    (v_bot_principal, 'app', 'active'),
    (v_principal, 'human', 'active'),
    (v_other_principal, 'human', 'active');

  insert into atum.apps(id, slug, display_name, verification_tier, status, disabled_at, disabled_reason)
  values (v_app, 'neutral-chips-0622', 'Neutral Chips App', 'verified', 'disabled', clock_timestamp(), '0622 fixture');

  insert into atum.app_versions(
    id, app_id, version, runtime_kind, runtime_base_url, protocol_version, config_digest, status,
    conformance_status, conformance_evidence_digest, conformance_checked_at, approved_at
  ) values (
    v_ver, v_app, '622.synthetic', 'remote', 'https://neutral-chips.atumplatform.com', 2, repeat('1', 64),
    'approved', 'passed', repeat('2', 64), clock_timestamp(), clock_timestamp()
  );

  update atum.apps
  set active_version_id = v_ver, status = 'active', disabled_at = null, disabled_reason = null
  where id = v_app;

  insert into atum_private.app_bots(
    app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name, avatar_path,
    avatar_sha256, direct_profile, group_profile, groups_enabled, guest_enabled,
    disclosure_version, open_route, purchase_route, state
  ) values (
    v_app, 'neutral-chips-0622', v_bot_principal, 'https://mas.test', 'NEUTRALCHIPS0622',
    '@app-neutral-chips-0622:atumplatform.com', 'neutral_chips_0622_bot', 'Neutral Chips',
    '/specialists/neutral-chips.png', repeat('c', 64), 'atum.turn-memory/1', 'atum.turn-room/1',
    false, false, 1, 'chat', 'chat', 'active'
  );

  perform atum.bot_api_app_register(v_app);
  perform atum.bot_api_operator_set_mode(v_app, 'bot_api', 'test 0622');

  insert into atum.principal_identities(issuer, subject, principal) values
    ('https://mas.test', 'CHIPS0622U1', v_principal),
    ('https://mas.test', 'CHIPS0622U2', v_other_principal);
  insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user) values
    (v_principal, 'https://mas.test', 'CHIPS0622U1', v_matrix_user),
    (v_other_principal, 'https://mas.test', 'CHIPS0622U2', v_other_matrix_user);

  perform atum_private.canonical_room_record(v_principal, v_app, null, v_room);
  insert into atum_private.bot_panel_bindings(app_id, principal, revision, linked)
  values (v_app, v_principal, 1, true);

  -- Admit one DM message to establish (app, chat_id, room_ref)
  v_res := atum.bot_api_ingress_admit(
    v_app, 'client_sync', v_room, '$ev_start_0622', 'start', v_room,
    jsonb_build_object('sender_principal_ref', v_matrix_user, 'display_name', 'Alex', 'timestamp', 1765190000, 'kind', 'start', 'text', '/start')
  );
  v_chat_id := (v_res -> 'update' -> 'message' -> 'chat' ->> 'id')::bigint;

  -- Dedicated chat_chips rate-limit bucket works independently
  v_res := atum.bot_api_ratelimit_check(v_app, 'chat_chips', v_chat_id::text, 1);
  if (v_res ->> 'allowed')::boolean is not true then
    raise exception 'expected chat_chips bucket to allow initial call';
  end if;

  -- Wrong app_version_id is refused by SQL version fence
  begin
    perform atum.bot_api_chat_chips_set(v_app, v_ver2, v_chat_id, '[]'::jsonb, v_sha_empty, 0, null);
    raise exception 'expected bot_api_access_revoked for unapproved version';
  exception when sqlstate '42501' then
    if sqlerrm <> 'bot_api_access_revoked' then
      raise exception 'unexpected version fence error: %', sqlerrm;
    end if;
  end;

  -- Initial setChatChips with expected_revision = 0 commits revision = 1
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat_id,
    jsonb_build_array(
      jsonb_build_object('id', 'c_live', 'kind', 'reply', 'label', 'Ask now', 'text', 'Ask now', 'tone', 'accent', 'expires_at', v_future_ms, 'dismissible', true),
      jsonb_build_object('id', 'c_exp', 'kind', 'reply', 'label', 'Old', 'text', 'Old', 'tone', 'neutral', 'expires_at', v_past_ms, 'dismissible', true)
    ),
    v_sha1, 0, clock_timestamp() + interval '1 day'
  );
  if (v_res ->> 'conflict')::boolean or (v_res ->> 'revision')::bigint <> 1 or (v_res ->> 'unchanged')::boolean then
    raise exception 'unexpected initial set result: %', v_res;
  end if;

  -- Identical repeat returns unchanged = true without bumping revision
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat_id,
    jsonb_build_array(
      jsonb_build_object('id', 'c_live', 'kind', 'reply', 'label', 'Ask now', 'text', 'Ask now', 'tone', 'accent', 'expires_at', v_future_ms, 'dismissible', true),
      jsonb_build_object('id', 'c_exp', 'kind', 'reply', 'label', 'Old', 'text', 'Old', 'tone', 'neutral', 'expires_at', v_past_ms, 'dismissible', true)
    ),
    v_sha1, 1, clock_timestamp() + interval '1 day'
  );
  if (v_res ->> 'unchanged')::boolean is not true or (v_res ->> 'revision')::bigint <> 1 then
    raise exception 'expected unchanged dedup: %', v_res;
  end if;

  -- Stale expected_revision = 0 returns conflict = true, revision = 1
  v_res := atum.bot_api_chat_chips_set(v_app, v_ver, v_chat_id, '[]'::jsonb, v_sha_empty, 0, null);
  if (v_res ->> 'conflict')::boolean is not true or (v_res ->> 'revision')::bigint <> 1 then
    raise exception 'expected revision conflict: %', v_res;
  end if;

  -- Read by owner filters out expired c_exp, returns only c_live with server instance_id
  v_read := atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver, v_room);
  if jsonb_array_length(v_read -> 'chips') <> 1 or (v_read -> 'chips' -> 0 ->> 'id') <> 'c_live' then
    raise exception 'unexpected owner read: %', v_read;
  end if;
  v_inst := v_read -> 'chips' -> 0 ->> 'instance_id';

  -- Wrong room, wrong version, and wrong principal fail closed with empty chips
  if jsonb_array_length(atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver, v_wrong_room) -> 'chips') <> 0 then
    raise exception 'wrong room must fail closed';
  end if;
  if jsonb_array_length(atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver2, v_room) -> 'chips') <> 0 then
    raise exception 'wrong version must fail closed';
  end if;
  if jsonb_array_length(atum.matrix_app_bot_chat_chips_read(v_other_principal, v_app, v_ver, v_room) -> 'chips') <> 0 then
    raise exception 'wrong principal must fail closed';
  end if;

  -- Configure message-only webhook first: dismiss must NOT enqueue a chip_dismiss delivery
  v_epoch := (atum.bot_api_webhook_info(v_app) ->> 'config_epoch')::bigint;
  perform atum.bot_api_webhook_set(v_app, v_epoch, 'https://neutral-chips.atumplatform.com/hook', 'sec_0622', array['message']::text[], true, 4);

  v_res := atum.matrix_app_bot_chat_chips_dismiss(v_principal, v_app, v_ver, v_room, v_inst, 1);
  if (v_res ->> 'dismissed')::boolean is not true or (v_res ->> 'revision')::bigint <> 2 or (v_res ->> 'duplicate')::boolean then
    raise exception 'unexpected dismiss result: %', v_res;
  end if;
  select count(*) into v_delivery_count from atum_private.bot_api_admissions where app_id = v_app and source_kind = 'chip_dismiss';
  if v_delivery_count <> 0 then
    raise exception 'message-only webhook must receive zero chip_dismiss deliveries';
  end if;

  -- Second device dismissing same instance_id is idempotent (duplicate = true, no revision bump)
  v_res := atum.matrix_app_bot_chat_chips_dismiss(v_principal, v_app, v_ver, v_room, v_inst, 1);
  if (v_res ->> 'dismissed')::boolean is not true or (v_res ->> 'duplicate')::boolean is not true or (v_res ->> 'revision')::bigint <> 2 then
    raise exception 'second device dismiss must be idempotent: %', v_res;
  end if;

  -- Opt into chip_dismiss webhook, publish new chip, dismiss -> 1 delivery enqueued
  v_epoch := (atum.bot_api_webhook_info(v_app) ->> 'config_epoch')::bigint;
  perform atum.bot_api_webhook_set(v_app, v_epoch, 'https://neutral-chips.atumplatform.com/hook', 'sec_0622', array['message','chip_dismiss']::text[], false, 4);
  if (atum.bot_api_webhook_info(v_app) -> 'info' -> 'allowed_updates') <> '["message","chip_dismiss"]'::jsonb then
    raise exception 'webhook_info did not report opted-in allowed_updates';
  end if;

  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat_id,
    jsonb_build_array(
      jsonb_build_object('id', 'c_optin', 'kind', 'reply', 'label', 'Try me', 'text', 'Try me', 'tone', 'neutral', 'expires_at', v_future_ms, 'dismissible', true)
    ),
    v_sha2, 2, clock_timestamp() + interval '1 day'
  );
  v_inst := atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver, v_room) -> 'chips' -> 0 ->> 'instance_id';
  v_res := atum.matrix_app_bot_chat_chips_dismiss(v_principal, v_app, v_ver, v_room, v_inst, 3);
  if (v_res ->> 'dismissed')::boolean is not true or (v_res ->> 'revision')::bigint <> 4 then
    raise exception 'opted-in dismiss failed: %', v_res;
  end if;

  -- Regression A (P1 #5): failing chip_dismiss (retry + 403) MUST NOT block an ordinary message or pause the webhook!
  v_claim := atum.bot_api_webhook_claim(v_app, 'host-0622', 4);
  if jsonb_array_length(v_claim) <> 1 then
    raise exception 'expected 1 claimed chip_dismiss, got %', v_claim;
  end if;
  v_dismiss_delivery := (v_claim -> 0 ->> 'delivery_id')::uuid;
  v_dismiss_fence := (v_claim -> 0 ->> 'lease_fence')::bigint;
  v_dismiss_epoch := (v_claim -> 0 ->> 'config_epoch')::bigint;

  -- Put chip_dismiss into retry, then admit an ordinary message in the SAME chat
  perform atum.bot_api_webhook_complete(v_app, v_dismiss_delivery, 'host-0622', v_dismiss_fence, v_dismiss_epoch, 'retry', clock_timestamp() + interval '5 minutes', 'transient_500', 500);
  perform atum.bot_api_ingress_admit(
    v_app, 'client_sync', v_room, '$ev_msg_after_dismiss_0622', 'message', v_room,
    jsonb_build_object('sender_principal_ref', v_matrix_user, 'display_name', 'Alex', 'timestamp', 1765190050, 'kind', 'text', 'text', 'ordinary message')
  );
  v_claim := atum.bot_api_webhook_claim(v_app, 'host-0622', 4);
  if jsonb_array_length(v_claim) <> 1 or (v_claim -> 0 ->> 'exact_body') not like '%"message"%' then
    raise exception 'retrying chip_dismiss blocked ordinary message FIFO: %', v_claim;
  end if;
  -- Accept the ordinary message
  perform atum.bot_api_webhook_complete(v_app, (v_claim -> 0 ->> 'delivery_id')::uuid, 'host-0622', (v_claim -> 0 ->> 'lease_fence')::bigint, (v_claim -> 0 ->> 'config_epoch')::bigint, 'accepted', null, null, 200);

  -- Now force the chip_dismiss retry due immediately, claim it, and complete with HTTP 403 -> dead_letter, NOT paused!
  update atum_private.bot_api_deliveries set next_attempt_at = clock_timestamp() - interval '1 second' where delivery_id = v_dismiss_delivery;
  v_claim := atum.bot_api_webhook_claim(v_app, 'host-0622', 4);
  v_res := atum.bot_api_webhook_complete(v_app, v_dismiss_delivery, 'host-0622', (v_claim -> 0 ->> 'lease_fence')::bigint, (v_claim -> 0 ->> 'config_epoch')::bigint, 'paused', null, 'http_403', 403);
  if (v_res ->> 'state') <> 'dead_letter' then
    raise exception '403 on chip_dismiss must dead_letter instead of pause: %', v_res;
  end if;
  select paused_at into v_paused from atum_private.bot_api_webhooks where app_id = v_app;
  if v_paused is not null then
    raise exception '403 on chip_dismiss paused the whole webhook';
  end if;

  -- Regression B (P1 #5): downgrading webhook back to ['message'] refuses operator_replay of chip_dismiss!
  v_epoch := (atum.bot_api_webhook_info(v_app) ->> 'config_epoch')::bigint;
  perform atum.bot_api_webhook_set(v_app, v_epoch, 'https://neutral-chips.atumplatform.com/hook', 'sec_0622', array['message']::text[], false, 4);
  begin
    perform atum.bot_api_operator_replay(v_app, v_dismiss_delivery, 'should fail after downgrade');
    raise exception 'expected bot_api_invalid when replaying chip_dismiss after downgrade';
  exception when sqlstate '22023' then
    if sqlerrm <> 'bot_api_invalid' then
      raise exception 'unexpected replay downgrade error: %', sqlerrm;
    end if;
  end;

  -- Invalid allowed_updates must raise bot_api_invalid
  v_epoch := (atum.bot_api_webhook_info(v_app) ->> 'config_epoch')::bigint;
  begin
    perform atum.bot_api_webhook_set(v_app, v_epoch, 'https://neutral-chips.atumplatform.com/hook', 'sec_0622', array['callback_query']::text[], false, 4);
    raise exception 'expected bot_api_invalid for callback_query';
  exception when sqlstate '22023' then
    if sqlerrm <> 'bot_api_invalid' then
      raise exception 'unexpected error for callback_query: %', sqlerrm;
    end if;
  end;

  -- Explicit clear preserves cleared=true & revision=5
  v_res := atum.bot_api_chat_chips_set(v_app, v_ver, v_chat_id, '[]'::jsonb, v_sha_empty, 4, null);
  if (v_res ->> 'revision')::bigint <> 5 then
    raise exception 'expected clear revision 5: %', v_res;
  end if;
  v_read := atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver, v_room);
  if (v_read ->> 'cleared')::boolean is not true or (v_read ->> 'revision')::bigint <> 5 then
    raise exception 'expected cleared state on read: %', v_read;
  end if;

  -- Publish again at revision 6, then unlink (bump bot_panel_bindings.revision) -> atomic trigger invalidates chips & CAS rejects old revision 6!
  perform atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat_id,
    jsonb_build_array(jsonb_build_object('id', 'c_pre_unlink', 'kind', 'reply', 'label', 'Before', 'text', 'Before', 'tone', 'neutral', 'expires_at', v_future_ms, 'dismissible', false)),
    v_sha3, 5, clock_timestamp() + interval '1 day'
  );
  update atum_private.bot_panel_bindings set revision = revision + 1, linked = false where app_id = v_app and principal = v_principal;
  v_read := atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver, v_room);
  if (v_read ->> 'revision')::bigint <> 0 or jsonb_array_length(v_read -> 'chips') <> 0 then
    raise exception 'unlink binding bump must atomically invalidate chips: %', v_read;
  end if;
  -- Stale pre-unlink revision 6 must conflict (exposed revision is 0)
  v_res := atum.bot_api_chat_chips_set(v_app, v_ver, v_chat_id, '[]'::jsonb, v_sha_empty, 6, null);
  if (v_res ->> 'conflict')::boolean is not true or (v_res ->> 'revision')::bigint <> 0 then
    raise exception 'pre-unlink revision must conflict against exposed 0: %', v_res;
  end if;

  -- Regression (Sol R2 P1): post-relink fresh publish with expected_revision=0 MUST preserve
  -- the monotonic high-water mark (advancing to 7, never reusing 1 or 6), so a delayed
  -- pre-unlink clear with expected_revision=6 is rejected!
  update atum_private.bot_panel_bindings set revision = revision + 1, linked = true where app_id = v_app and principal = v_principal;
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat_id,
    jsonb_build_array(jsonb_build_object('id', 'c_room1', 'kind', 'reply', 'label', 'Room 1', 'text', 'Room 1', 'tone', 'neutral', 'expires_at', v_future_ms, 'dismissible', false)),
    v_sha1, 0, clock_timestamp() + interval '1 day'
  );
  if (v_res ->> 'conflict')::boolean or (v_res ->> 'revision')::bigint <> 7 then
    raise exception 'post-relink fresh publish must advance monotonic high-water mark to 7: %', v_res;
  end if;
  v_res := atum.bot_api_chat_chips_set(v_app, v_ver, v_chat_id, '[]'::jsonb, v_sha_empty, 6, null);
  if (v_res ->> 'conflict')::boolean is not true or (v_res ->> 'revision')::bigint <> 7 then
    raise exception 'delayed pre-unlink clear must conflict against post-relink revision 7: %', v_res;
  end if;
  if jsonb_array_length(atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver, v_room) -> 'chips') <> 1 then
    raise exception 'delayed pre-unlink clear must not disturb fresh post-relink chips';
  end if;

  -- Canonical room replacement atomically invalidates old chips & old room reads empty
  perform atum_private.canonical_room_record(v_principal, v_app, null, v_room2);
  if jsonb_array_length(atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver, v_room) -> 'chips') <> 0
    or jsonb_array_length(atum.matrix_app_bot_chat_chips_read(v_principal, v_app, v_ver, v_room2) -> 'chips') <> 0 then
    raise exception 'canonical room replacement must invalidate old chips';
  end if;
  -- Next publish on room2 advances monotonic high-water mark to 8 (never reuses 1..7)
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat_id,
    jsonb_build_array(jsonb_build_object('id', 'c_room2', 'kind', 'reply', 'label', 'Room 2', 'text', 'Room 2', 'tone', 'neutral', 'expires_at', v_future_ms, 'dismissible', false)),
    v_sha2, 0, clock_timestamp() + interval '1 day'
  );
  if (v_res ->> 'conflict')::boolean or (v_res ->> 'revision')::bigint <> 8 then
    raise exception 'post-room-replacement publish must advance high-water mark to 8: %', v_res;
  end if;
end $$;

select pass('chat_chips rate bucket, version fence, CAS revisions, dedup, expiry, room/owner fencing, message FIFO & pause isolation, replay downgrade refusal, unlink & canonical-room invalidation all passed');

-- Verify triggers & CHECK constraints exist
select ok(exists(select 1 from pg_trigger where tgname = 'bot_api_chat_chips_binding_invalidate'), 'binding invalidation trigger present');
select ok(exists(select 1 from pg_trigger where tgname = 'bot_api_chat_chips_canonical_room_invalidate'), 'canonical room invalidation trigger present');
select ok(exists(select 1 from pg_constraint where conname = 'bot_api_webhooks_allowed_updates_check'), 'webhook allowed_updates check present');
select ok(exists(select 1 from pg_constraint where conname = 'bot_api_admissions_source_kind_check'), 'admissions source_kind check present');
select ok(exists(select 1 from pg_constraint where conname = 'bot_api_admissions_source_transport_check'), 'admissions source_transport check present');
select ok(exists(select 1 from pg_constraint where conname = 'bot_api_rate_limits_bucket_check'), 'rate_limits bucket check present');

select throws_ok(
  $$select atum.bot_api_webhook_set(gen_random_uuid(), 1, 'https://chips.example/hook', 'sec', array['callback_query']::text[], false, 4)$$,
  '22023',
  null,
  'invalid allowed_updates rejected with 22023'
);

select ok(
  not exists(
    select 1 from pg_proc p
    where p.pronamespace = 'atum'::regnamespace
      and p.proname in (
        'bot_api_chat_chips_set',
        'matrix_app_bot_chat_chips_read',
        'matrix_app_bot_chat_chips_dismiss'
      )
      and p.prosrc ~* '\m(moon|andy|skinexa)\M'
  ),
  'zero app slugs present in 0622 RPC definitions'
);

select * from finish();
rollback;
