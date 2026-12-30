begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(40);

-- 0628: the webhook claim carries the admitted user message's room/event ("seen"), and every
-- stored chips revision change enqueues exactly one internal `chatChipsSignal` outbound row.

create temporary table t0628(app uuid, ver uuid, usr uuid, room text, chat bigint) on commit drop;

do $$
declare
  v_app uuid := '62800000-0000-4000-8000-000000000001';
  v_ver uuid := '62800000-0000-4000-8000-000000000002';
  v_bot_principal uuid := '62800000-0000-4000-8000-00000000b001';
  v_user uuid := '62800000-0000-4000-8000-000000000003';
  v_room text := '!chips0628:chat.example';
  v_matrix_user text := '@chips_person_0628:atumplatform.com';
  v_res jsonb;
  v_epoch bigint;
begin
  insert into atum.principals(id, kind, state) values (v_bot_principal, 'app', 'active'), (v_user, 'human', 'active');
  insert into atum.apps(id, slug, display_name, verification_tier, status, disabled_at, disabled_reason)
  values (v_app, 'neutral-chips-0628', 'Neutral Chips 0628 App', 'verified', 'disabled', clock_timestamp(), '0628 fixture');
  insert into atum.app_versions(
    id, app_id, version, runtime_kind, runtime_base_url, protocol_version, config_digest, status,
    conformance_status, conformance_evidence_digest, conformance_checked_at, approved_at
  ) values (
    v_ver, v_app, '628.synthetic', 'remote', 'https://neutral-chips-0628.atumplatform.com', 2, repeat('1', 64),
    'approved', 'passed', repeat('2', 64), clock_timestamp(), clock_timestamp()
  );
  update atum.apps set active_version_id = v_ver, status = 'active', disabled_at = null, disabled_reason = null where id = v_app;
  insert into atum_private.app_bots(
    app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name, avatar_path,
    avatar_sha256, direct_profile, group_profile, groups_enabled, guest_enabled,
    disclosure_version, open_route, purchase_route, state
  ) values (
    v_app, 'neutral-chips-0628', v_bot_principal, 'https://mas.test', 'NEUTRALCHIPS0628',
    '@app-neutral-chips-0628:atumplatform.com', 'neutral_chips_0628_bot', 'Neutral Chips 0628',
    '/specialists/neutral-chips-0628.png', repeat('c', 64), 'atum.turn-memory/1', 'atum.turn-room/1',
    false, false, 1, 'chat', 'chat', 'active'
  );
  -- The bot's current device generation (default 1) is published: signals are enqueueable.
  insert into atum_private.app_bot_devices(app_id, generation, device_id, ed25519, curve25519, published_at)
  values (v_app, 1, 'ATUM_APP_BOT_NEUTRAL_CHIPS_0628_1', repeat('A', 43), repeat('B', 43), clock_timestamp());

  perform atum.bot_api_app_register(v_app);
  perform atum.bot_api_operator_set_mode(v_app, 'bot_api', 'test 0628');
  insert into atum.principal_identities(issuer, subject, principal) values ('https://mas.test', 'CHIPS0628U1', v_user);
  insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user)
  values (v_user, 'https://mas.test', 'CHIPS0628U1', v_matrix_user);
  perform atum_private.canonical_room_record(v_user, v_app, null, v_room);
  insert into atum_private.bot_panel_bindings(app_id, principal, revision, linked) values (v_app, v_user, 1, true);

  v_epoch := (atum.bot_api_webhook_info(v_app) ->> 'config_epoch')::bigint;
  perform atum.bot_api_webhook_set(v_app, v_epoch, 'https://neutral-chips-0628.atumplatform.com/hook', 'sec_0628', array['message']::text[], true, 4);

  v_res := atum.bot_api_ingress_admit(v_app, 'client_sync', v_room, '$ev_start_0628', 'start', v_room,
    jsonb_build_object('sender_principal_ref', v_matrix_user, 'display_name', 'Alex', 'timestamp', 1765190000, 'kind', 'start', 'text', '/start'));
  perform atum.bot_api_ingress_admit(v_app, 'client_sync', v_room, '$ev_msg_0628', 'message', v_room,
    jsonb_build_object('sender_principal_ref', v_matrix_user, 'display_name', 'Alex', 'timestamp', 1765190001, 'kind', 'text', 'text', 'hello'));
  insert into t0628 values (v_app, v_ver, v_user, v_room, (v_res -> 'update' -> 'message' -> 'chat' ->> 'id')::bigint);
end $$;

-- ---- Seen: claim refs ----
create temporary table c_start on commit drop as select atum.bot_api_webhook_claim((select app from t0628), 'host-0628', 4) item;
select is(jsonb_array_length((select item from c_start)), 1, 'per-chat FIFO claims only the /start first');
select ok(not ((select item -> 0 from c_start) ? 'read_room_ref') and not ((select item -> 0 from c_start) ? 'read_event_ref'),
  'a synthetic /start delivery carries no seen refs');
create temporary table c_start_done on commit drop as select atum.bot_api_webhook_complete((select app from t0628), (select (item -> 0 ->> 'delivery_id')::uuid from c_start), 'host-0628',
  (select (item -> 0 ->> 'lease_fence')::bigint from c_start), (select (item -> 0 ->> 'config_epoch')::bigint from c_start), 'accepted', null, null, 200);
create temporary table c_msg on commit drop as select atum.bot_api_webhook_claim((select app from t0628), 'host-0628', 4) item;
select is((select item -> 0 ->> 'read_room_ref' from c_msg), (select room from t0628), 'a user message delivery names its room');
select is((select item -> 0 ->> 'read_event_ref' from c_msg), '$ev_msg_0628', 'a user message delivery names exactly its event');
select ok(has_function_privilege('service_role', 'atum.bot_api_webhook_claim(uuid,text,integer)', 'execute')
  and not has_function_privilege('authenticated', 'atum.bot_api_webhook_claim(uuid,text,integer)', 'execute')
  and not has_function_privilege('anon', 'atum.bot_api_webhook_claim(uuid,text,integer)', 'execute'),
  'replaced claim keeps service-role-only execute');

-- ---- Chips signal: method gate ----
select throws_ok($$select atum.bot_api_outbound_reserve((select app from t0628), (select app from t0628), (select chat from t0628),
  (select room from t0628), 'chatChipsSignal', '{"revision":1}', repeat('d', 64), null, 1)$$,
  '22023', 'bot_api_invalid', 'no Bot API caller can reserve a chatChipsSignal row');
select ok(not has_function_privilege('service_role', 'atum_private.bot_api_chat_chips_signal_enqueue()', 'execute'),
  'the trigger function is not callable by service_role');

-- ---- Chips signal: one row per revision change ----
select is((atum.bot_api_chat_chips_set((select app from t0628), (select ver from t0628), (select chat from t0628),
  jsonb_build_array(jsonb_build_object('id', 'a', 'kind', 'reply', 'label', 'A', 'text', 'A', 'tone', 'neutral',
    'expires_at', floor(extract(epoch from clock_timestamp() + interval '1 day') * 1000)::bigint, 'dismissible', true)),
  repeat('a', 64), 0, clock_timestamp() + interval '1 day') ->> 'revision')::bigint, 1::bigint, 'first chips write is revision 1');
select is((select count(*)::int from atum_private.bot_api_outbound where app_id = (select app from t0628) and method = 'chatChipsSignal'), 1,
  'revision 1 enqueues exactly one signal');
select results_eq($$select request, room_ref, state, message is null, device_generation, matrix_event_ref is null
  from atum_private.bot_api_outbound where app_id = (select app from t0628) and method = 'chatChipsSignal'$$,
  $$select '{"revision":1}'::jsonb, (select room from t0628), 'reserved'::text, true, 1, true$$,
  'the signal carries exactly {revision} for the chips room on the current device generation');

select is((atum.bot_api_chat_chips_set((select app from t0628), (select ver from t0628), (select chat from t0628),
  jsonb_build_array(jsonb_build_object('id', 'a', 'kind', 'reply', 'label', 'A', 'text', 'A', 'tone', 'neutral',
    'expires_at', floor(extract(epoch from clock_timestamp() + interval '1 day') * 1000)::bigint, 'dismissible', true)),
  repeat('a', 64), 1, clock_timestamp() + interval '1 day') ->> 'unchanged')::boolean, true, 'an identical write is unchanged');
select is((select count(*)::int from atum_private.bot_api_outbound where app_id = (select app from t0628) and method = 'chatChipsSignal'), 1,
  'an unchanged write enqueues no signal');

select is((atum.bot_api_chat_chips_set((select app from t0628), (select ver from t0628), (select chat from t0628),
  jsonb_build_array(jsonb_build_object('id', 'b', 'kind', 'reply', 'label', 'B', 'text', 'B', 'tone', 'neutral',
    'expires_at', floor(extract(epoch from clock_timestamp() + interval '1 day') * 1000)::bigint, 'dismissible', true)),
  repeat('b', 64), 1, clock_timestamp() + interval '1 day') ->> 'revision')::bigint, 2::bigint, 'new chips are revision 2');
select results_eq($$select request, state from atum_private.bot_api_outbound
  where app_id = (select app from t0628) and method = 'chatChipsSignal' order by (request ->> 'revision')::int$$,
  $$values ('{"revision":1}'::jsonb, 'failed'::text), ('{"revision":2}'::jsonb, 'reserved'::text)$$,
  'revision 2 enqueues one signal and supersedes the still-pending revision 1 signal');

-- A dismissal bumps the revision too, and signals once.
select is((atum.matrix_app_bot_chat_chips_dismiss((select usr from t0628), (select app from t0628), (select ver from t0628), (select room from t0628),
  atum.matrix_app_bot_chat_chips_read((select usr from t0628), (select app from t0628), (select ver from t0628), (select room from t0628)) -> 'chips' -> 0 ->> 'instance_id',
  2) ->> 'revision')::bigint, 3::bigint, 'a dismissal is revision 3');
select is((select count(*)::int from atum_private.bot_api_outbound where app_id = (select app from t0628) and method = 'chatChipsSignal'
  and state = 'reserved' and request = '{"revision":3}'), 1, 'the dismissal enqueues exactly one revision 3 signal');

-- ---- Chips signal: lease, publish and the 0626 no-event-ref rule ----
create temporary table s_lease on commit drop as select atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 25) item;
select results_eq($$select item -> 0 ->> 'method', item -> 0 -> 'request', item -> 0 ->> 'admitted_room_ref', jsonb_array_length(item) from s_lease$$,
  $$select 'chatChipsSignal'::text, '{"revision":3}'::jsonb, (select room from t0628), 1$$,
  'the outbound claim leases the signal through the normal path');
select throws_ok($$select atum.bot_api_outbound_publish((select app from t0628), (select app from t0628), (select (item -> 0 ->> 'outbound_id')::uuid from s_lease),
  'host-0628', (select (item -> 0 ->> 'lease_fence')::bigint from s_lease), 'confirmed', '$signal-event')$$,
  '22023', 'bot_api_invalid', 'a signal never confirms with an event ref');
select is(atum.bot_api_outbound_publish((select app from t0628), (select app from t0628), (select (item -> 0 ->> 'outbound_id')::uuid from s_lease),
  'host-0628', (select (item -> 0 ->> 'lease_fence')::bigint from s_lease), 'confirmed', null) ->> 'state', 'confirmed',
  'a signal confirms with a NULL event ref');

-- An `unknown` signal outcome is terminal: it never sits in the retry ladder ahead of messages.
update atum_private.bot_api_chat_chips set revision = revision + 1 where app_id = (select app from t0628);
create temporary table u_lease on commit drop as select atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 25) item;
select is(atum.bot_api_outbound_publish((select app from t0628), (select app from t0628), (select (item -> 0 ->> 'outbound_id')::uuid from u_lease),
  'host-0628', (select (item -> 0 ->> 'lease_fence')::bigint from u_lease), 'unknown', null) ->> 'state', 'failed',
  'an unknown signal outcome is terminal failed');

-- Messages keep the 0315 rule (confirmed if and only if an event ref).
select ok(pg_get_constraintdef((select oid from pg_constraint where conname = 'bot_api_outbound_message_presence_check'
  and conrelid = 'atum_private.bot_api_outbound'::regclass)) ilike '%chatChipsSignal%', 'message presence CHECK covers the signal');

-- ---- (a) A newer revision supersedes an older signal that is still leased ----
update atum_private.bot_api_chat_chips set revision = revision + 1 where app_id = (select app from t0628);
create temporary table a_lease on commit drop as select atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 25) item;
select is((select item -> 0 ->> 'method' from a_lease), 'chatChipsSignal', 'the older revision signal is leased');
update atum_private.bot_api_chat_chips set revision = revision + 1 where app_id = (select app from t0628);
select results_eq($$select state from atum_private.bot_api_outbound
  where app_id = (select app from t0628) and method = 'chatChipsSignal' and state in ('reserved', 'leased', 'unknown')$$,
  $$values ('reserved'::text)$$, 'a newer revision leaves exactly one pending signal');
select is((select state from atum_private.bot_api_outbound where id = (select (item -> 0 ->> 'outbound_id')::uuid from a_lease)), 'failed',
  'the leased older signal is superseded');
select throws_ok($$select atum.bot_api_outbound_publish((select app from t0628), (select app from t0628), (select (item -> 0 ->> 'outbound_id')::uuid from a_lease),
  'host-0628', (select (item -> 0 ->> 'lease_fence')::bigint from a_lease), 'confirmed', null)$$,
  'PT409', 'bot_api_lease_lost', 'the superseded older signal can never complete as published');

-- ---- (b) An expired signal lease is terminal and never re-claimed ----
create temporary table b_lease on commit drop as select atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 25) item;
select is((select item -> 0 ->> 'method' from b_lease), 'chatChipsSignal', 'the newest signal is leased');
update atum_private.bot_api_outbound set lease_expires_at = clock_timestamp() - interval '1 second'
  where id = (select (item -> 0 ->> 'outbound_id')::uuid from b_lease);
select is(jsonb_array_length(atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 25)), 0,
  'after its lease expires the signal is not claimed again');
select is((select state from atum_private.bot_api_outbound where id = (select (item -> 0 ->> 'outbound_id')::uuid from b_lease)), 'failed',
  'an expired signal lease ends failed, not unknown');
select throws_ok($$select atum.bot_api_outbound_lease((select app from t0628), (select (item -> 0 ->> 'outbound_id')::uuid from b_lease), 'host-0628')$$,
  'PT409', 'bot_api_not_reservable', 'the single lease path refuses the expired signal too');
-- Even a signal forced back into `unknown` is attempted at most once.
update atum_private.bot_api_outbound set state = 'unknown', next_attempt_at = clock_timestamp() - interval '1 second'
  where id = (select (item -> 0 ->> 'outbound_id')::uuid from b_lease);
select is(jsonb_array_length(atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 25)), 0,
  'a signal that was attempted once is never retried');
update atum_private.bot_api_outbound set state = 'failed' where id = (select (item -> 0 ->> 'outbound_id')::uuid from b_lease);

-- ---- (c) A reply after a pending or leased signal is claimable immediately ----
update atum_private.bot_api_chat_chips set revision = revision + 1 where app_id = (select app from t0628);
create temporary table c_m1 on commit drop as select atum.bot_api_outbound_reserve((select app from t0628), (select app from t0628), (select chat from t0628),
  (select room from t0628), 'sendMessage', '{"text":"reply one"}', repeat('1', 64), null, 1) item;
create temporary table c_claim1 on commit drop as select atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 1) item;
select is((select item -> 0 ->> 'outbound_id' from c_claim1), (select item ->> 'outbound_id' from c_m1),
  'a reply enqueued after a pending signal is claimed first');
create temporary table c_sig on commit drop as select atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 1) item;
select is((select item -> 0 ->> 'method' from c_sig), 'chatChipsSignal', 'the signal is claimed after the reply, without waiting for it');

-- (d) The 0626 message rule is unchanged: confirmed if and only if an event ref.
select throws_ok($$select atum.bot_api_outbound_publish((select app from t0628), (select app from t0628), (select (item -> 0 ->> 'outbound_id')::uuid from c_claim1),
  'host-0628', (select (item -> 0 ->> 'lease_fence')::bigint from c_claim1), 'confirmed', null)$$,
  '22023', 'bot_api_invalid', 'a message still never confirms without an event ref');
select is(atum.bot_api_outbound_publish((select app from t0628), (select app from t0628), (select (item -> 0 ->> 'outbound_id')::uuid from c_claim1),
  'host-0628', (select (item -> 0 ->> 'lease_fence')::bigint from c_claim1), 'confirmed', '$reply-one-0628') ->> 'state', 'confirmed',
  'a message confirms with its event ref');

-- While the signal is still leased: the single lease path, then the batch claim.
create temporary table c_m2 on commit drop as select atum.bot_api_outbound_reserve((select app from t0628), (select app from t0628), (select chat from t0628),
  (select room from t0628), 'sendMessage', '{"text":"reply two"}', repeat('2', 64), null, 1) item;
create temporary table c_lease2 on commit drop as select atum.bot_api_outbound_lease((select app from t0628), (select (item ->> 'outbound_id')::uuid from c_m2), 'host-0628') item;
select is((select state from atum_private.bot_api_outbound where id = (select (item ->> 'outbound_id')::uuid from c_m2)), 'leased',
  'a reply after a leased signal leases at once through the single lease path');
select is(atum.bot_api_outbound_publish((select app from t0628), (select app from t0628), (select (item ->> 'outbound_id')::uuid from c_lease2),
  'host-0628', (select (item ->> 'lease_fence')::bigint from c_lease2), 'unknown', null) ->> 'state', 'unknown',
  'an uncertain message publish keeps the retry ladder (0626 unchanged)');
update atum_private.bot_api_outbound set state = 'confirmed', matrix_event_ref = '$reply-two-0628'
  where id = (select (item ->> 'outbound_id')::uuid from c_m2);
create temporary table c_m3 on commit drop as select atum.bot_api_outbound_reserve((select app from t0628), (select app from t0628), (select chat from t0628),
  (select room from t0628), 'sendMessage', '{"text":"reply three"}', repeat('3', 64), null, 1) item;
select is((select atum.bot_api_outbound_claim((select app from t0628), 'host-0628', 25) -> 0 ->> 'outbound_id'), (select item ->> 'outbound_id' from c_m3),
  'a reply after a leased signal is claimed at once through the batch claim');
select is((select state from atum_private.bot_api_outbound where id = (select (item -> 0 ->> 'outbound_id')::uuid from c_sig)), 'leased',
  'the signal was still leased throughout');

-- ---- No signal: invalidation, or no publishable device ----
create temporary table n_before on commit drop as
  select count(*)::int n from atum_private.bot_api_outbound where app_id = (select app from t0628) and method = 'chatChipsSignal';
update atum_private.bot_panel_bindings set revision = revision + 1 where app_id = (select app from t0628) and principal = (select usr from t0628);
select is((select count(*)::int from atum_private.bot_api_outbound where app_id = (select app from t0628) and method = 'chatChipsSignal'),
  (select n from n_before), 'an unlink/relink invalidation keeps the revision and sends no signal');

update atum_private.app_bot_devices set retired_at = clock_timestamp() where app_id = (select app from t0628);
update atum_private.bot_api_chat_chips set revision = revision + 1, invalidated = false where app_id = (select app from t0628);
select is((select count(*)::int from atum_private.bot_api_outbound where app_id = (select app from t0628) and method = 'chatChipsSignal'),
  (select n from n_before), 'without a publishable bot device the revision change enqueues nothing');

select * from finish();
rollback;
