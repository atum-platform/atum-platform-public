begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(4);

do $$
declare
  v_app uuid := '62300000-0000-4000-8000-000000000001';
  v_ver uuid := '62300000-0000-4000-8000-000000000002';
  v_bot_principal uuid := '62300000-0000-4000-8000-00000000b001';
  v_user uuid := '62300000-0000-4000-8000-000000000003';
  v_room text := '!chips0623:chat.example';
  v_matrix_user text := '@chips_person_0623:atumplatform.com';
  v_chat bigint;
  v_res jsonb;
  v_exp bigint := floor(extract(epoch from clock_timestamp() + interval '1 day') * 1000)::bigint;
begin
  insert into atum.principals(id, kind, state) values
    (v_bot_principal, 'app', 'active'),
    (v_user, 'human', 'active');

  insert into atum.apps(id, slug, display_name, verification_tier, status, disabled_at, disabled_reason)
  values (v_app, 'neutral-chips-0623', 'Neutral Chips 0623 App', 'verified', 'disabled', clock_timestamp(), '0623 fixture');

  insert into atum.app_versions(
    id, app_id, version, runtime_kind, runtime_base_url, protocol_version, config_digest, status,
    conformance_status, conformance_evidence_digest, conformance_checked_at, approved_at
  ) values (
    v_ver, v_app, '623.synthetic', 'remote', 'https://neutral-chips-0623.atumplatform.com', 2, repeat('1', 64),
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
    v_app, 'neutral-chips-0623', v_bot_principal, 'https://mas.test', 'NEUTRALCHIPS0623',
    '@app-neutral-chips-0623:atumplatform.com', 'neutral_chips_0623_bot', 'Neutral Chips 0623',
    '/specialists/neutral-chips-0623.png', repeat('c', 64), 'atum.turn-memory/1', 'atum.turn-room/1',
    false, false, 1, 'chat', 'chat', 'active'
  );

  perform atum.bot_api_app_register(v_app);
  perform atum.bot_api_operator_set_mode(v_app, 'bot_api', 'test 0623');

  insert into atum.principal_identities(issuer, subject, principal) values
    ('https://mas.test', 'CHIPS0623U1', v_user);
  insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user) values
    (v_user, 'https://mas.test', 'CHIPS0623U1', v_matrix_user);

  perform atum_private.canonical_room_record(v_user, v_app, null, v_room);
  insert into atum_private.bot_panel_bindings(app_id, principal, revision, linked)
  values (v_app, v_user, 1, true);

  v_res := atum.bot_api_ingress_admit(
    v_app, 'client_sync', v_room, '$ev_start_0623', 'start', v_room,
    jsonb_build_object('sender_principal_ref', v_matrix_user, 'display_name', 'Alex', 'timestamp', 1765190000, 'kind', 'start', 'text', '/start')
  );
  v_chat := (v_res -> 'update' -> 'message' -> 'chat' ->> 'id')::bigint;

  -- Matching expected_binding_revision=1 commits revision=1.
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat,
    jsonb_build_array(jsonb_build_object(
      'id', 'a_chip', 'kind', 'reply', 'label', 'A', 'text', 'Hello A',
      'tone', 'neutral', 'expires_at', v_exp, 'dismissible', true
    )),
    repeat('a', 64), 0, clock_timestamp() + interval '1 day', 1
  );
  if (v_res ->> 'conflict')::boolean or (v_res ->> 'revision')::bigint <> 1 then
    raise exception 'expected matching binding_revision=1 write to commit: %', v_res;
  end if;

  -- Idempotent lost-response retry with expected_revision=0 and identical content_sha256 confirms revision=1.
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat,
    jsonb_build_array(jsonb_build_object(
      'id', 'a_chip', 'kind', 'reply', 'label', 'A', 'text', 'Hello A',
      'tone', 'neutral', 'expires_at', v_exp, 'dismissible', true
    )),
    repeat('a', 64), 0, clock_timestamp() + interval '1 day', 1
  );
  if (v_res ->> 'conflict')::boolean
    or (v_res ->> 'revision')::bigint <> 1
    or (v_res ->> 'unchanged')::boolean is not true then
    raise exception 'expected lost-response idempotent retry to confirm revision=1: %', v_res;
  end if;

  -- Different payload at expected_revision=0 still conflicts with revision_mismatch.
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat,
    jsonb_build_array(jsonb_build_object(
      'id', 'a_chip_2', 'kind', 'reply', 'label', 'A2', 'text', 'Hello A2',
      'tone', 'neutral', 'expires_at', v_exp, 'dismissible', true
    )),
    repeat('d', 64), 0, clock_timestamp() + interval '1 day', 1
  );
  if not (v_res ->> 'conflict')::boolean
    or (v_res ->> 'conflict_reason') <> 'revision_mismatch'
    or (v_res ->> 'revision')::bigint <> 1 then
    raise exception 'expected different payload at stale revision=0 to conflict: %', v_res;
  end if;

  -- Simulate unlink + relink advancing binding revision 1 -> 3 (trigger invalidates row, exposing revision 0).
  update atum_private.bot_panel_bindings set revision = 3, linked = true
  where app_id = v_app and principal = v_user;

  -- Stale publisher carrying expected_revision=0 and stale expected_binding_revision=1 MUST conflict!
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat,
    jsonb_build_array(jsonb_build_object(
      'id', 'stale_a_chip', 'kind', 'reply', 'label', 'Stale A', 'text', 'Stale',
      'tone', 'neutral', 'expires_at', v_exp, 'dismissible', true
    )),
    repeat('b', 64), 0, clock_timestamp() + interval '1 day', 1
  );
  if not (v_res ->> 'conflict')::boolean
    or (v_res ->> 'conflict_reason') <> 'binding_revision_mismatch'
    or (v_res ->> 'binding_revision')::bigint <> 3 then
    raise exception 'expected binding_revision_mismatch conflict: %', v_res;
  end if;

  -- Replacement owner write with expected_revision=0 and expected_binding_revision=3 commits at revision 2.
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat,
    jsonb_build_array(jsonb_build_object(
      'id', 'b_chip', 'kind', 'reply', 'label', 'B', 'text', 'Hello B',
      'tone', 'neutral', 'expires_at', v_exp, 'dismissible', true
    )),
    repeat('c', 64), 0, clock_timestamp() + interval '1 day', 3
  );
  if (v_res ->> 'conflict')::boolean or (v_res ->> 'revision')::bigint <> 2 or (v_res ->> 'binding_revision')::bigint <> 3 then
    raise exception 'expected replacement write at binding_revision=3 to commit at rev 2: %', v_res;
  end if;
end $$;

select is(
  has_function_privilege('anon', 'atum.bot_api_chat_chips_set(uuid,uuid,bigint,jsonb,text,bigint,timestamptz,bigint)', 'EXECUTE'),
  false,
  'anon cannot execute 8-arg bot_api_chat_chips_set'
);

select is(
  has_function_privilege('authenticated', 'atum.bot_api_chat_chips_set(uuid,uuid,bigint,jsonb,text,bigint,timestamptz,bigint)', 'EXECUTE'),
  false,
  'authenticated cannot execute 8-arg bot_api_chat_chips_set'
);

select is(
  has_function_privilege('service_role', 'atum.bot_api_chat_chips_set(uuid,uuid,bigint,jsonb,text,bigint,timestamptz,bigint)', 'EXECUTE'),
  true,
  'service_role can execute 8-arg bot_api_chat_chips_set'
);

select is(
  (select count(*)::int from atum_private.bot_api_chat_chips where app_id = '62300000-0000-4000-8000-000000000001' and binding_revision = 3 and revision = 2),
  1,
  'only replacement owner chips committed under binding_revision=3'
);

select * from finish();
rollback;
