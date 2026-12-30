do $$
declare
  v_app uuid := '65600000-0000-4000-8000-000000000001';
  v_ver uuid := '65600000-0000-4000-8000-000000000002';
  v_bot_principal uuid := '65600000-0000-4000-8000-00000000b001';
  v_user uuid := '65600000-0000-4000-8000-000000000003';
  v_room text := '!chips0656:chat.example';
  v_matrix_user text := '@chips_person_0656:atumplatform.com';
begin
  insert into atum.principals(id, kind, state) values (v_bot_principal, 'app', 'active'), (v_user, 'human', 'active');
  insert into atum.apps(id, slug, display_name, verification_tier, status, disabled_at, disabled_reason)
  values (v_app, 'neutral-chips-0656', 'Neutral Chips 0656 App', 'verified', 'disabled', clock_timestamp(), '0656 fixture');
  insert into atum.app_versions(
    id, app_id, version, runtime_kind, runtime_base_url, protocol_version, config_digest, status,
    conformance_status, conformance_evidence_digest, conformance_checked_at, approved_at
  ) values (
    v_ver, v_app, '656.synthetic', 'remote', 'https://neutral-chips-0656.atumplatform.com', 2, repeat('1', 64),
    'approved', 'passed', repeat('2', 64), clock_timestamp(), clock_timestamp()
  );
  update atum.apps set active_version_id = v_ver, status = 'active', disabled_at = null, disabled_reason = null where id = v_app;
  insert into atum_private.app_bots(
    app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name, avatar_path,
    avatar_sha256, direct_profile, group_profile, groups_enabled, guest_enabled,
    disclosure_version, open_route, purchase_route, state
  ) values (
    v_app, 'neutral-chips-0656', v_bot_principal, 'https://mas.test', 'NEUTRALCHIPS0656',
    '@app-neutral-chips-0656:atumplatform.com', 'neutral_chips_0656_bot', 'Neutral Chips 0656',
    '/specialists/neutral-chips-0656.png', repeat('c', 64), 'atum.turn-memory/1', 'atum.turn-room/1',
    false, false, 1, 'chat', 'chat', 'active'
  );
  -- The bot's current device generation (default 1) is published: signals are enqueueable.
  insert into atum_private.app_bot_devices(app_id, generation, device_id, ed25519, curve25519, published_at)
  values (v_app, 1, 'ATUM_APP_BOT_NEUTRAL_CHIPS_0656_1', repeat('A', 43), repeat('B', 43), clock_timestamp());

  perform atum.bot_api_app_register(v_app);
  perform atum.bot_api_operator_set_mode(v_app, 'bot_api', 'test 0656');
  insert into atum.principal_identities(issuer, subject, principal) values ('https://mas.test', 'CHIPS0656U1', v_user);
  insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user)
  values (v_user, 'https://mas.test', 'CHIPS0656U1', v_matrix_user);
  perform atum_private.canonical_room_record(v_user, v_app, null, v_room);
  perform atum.bot_api_pairwise_id(v_app,'person',v_matrix_user);
  perform atum.app_bot_consent(v_user,'neutral-chips-0656',1,'en','desktop');
  perform atum.bot_api_token_put(v_app,'CHIPSTEST656',repeat('e',64));
end $$;
