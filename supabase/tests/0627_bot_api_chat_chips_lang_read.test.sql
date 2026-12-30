begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(8);

-- 0627: the input-only chip `lang` is stored inside the chip but returned only by
-- the opt-in 5-argument read. The legacy 4-argument read (the one a rolled-back
-- pre-1.5 Shell calls) returns the closed `atum.chat-chips/1` chip keys.

select has_function('atum', 'matrix_app_bot_chat_chips_read', array['uuid','uuid','uuid','text'],
  'legacy 4-argument chips read still exists');
select has_function('atum', 'matrix_app_bot_chat_chips_read', array['uuid','uuid','uuid','text','boolean'],
  '5-argument opt-in chips read exists');

select is(
  has_function_privilege('anon', 'atum.matrix_app_bot_chat_chips_read(uuid,uuid,uuid,text,boolean)', 'EXECUTE')
    or has_function_privilege('authenticated', 'atum.matrix_app_bot_chat_chips_read(uuid,uuid,uuid,text,boolean)', 'EXECUTE'),
  false,
  'anon and authenticated cannot execute the 5-argument read'
);
select is(
  has_function_privilege('service_role', 'atum.matrix_app_bot_chat_chips_read(uuid,uuid,uuid,text,boolean)', 'EXECUTE')
    and has_function_privilege('service_role', 'atum.matrix_app_bot_chat_chips_read(uuid,uuid,uuid,text)', 'EXECUTE')
    and not has_function_privilege('anon', 'atum.matrix_app_bot_chat_chips_read(uuid,uuid,uuid,text)', 'EXECUTE'),
  true,
  'service_role executes both reads; the legacy read keeps its 0622 grants'
);

create temp table chips_0627(kind text, body jsonb) on commit drop;

do $$
declare
  v_app uuid := '62700000-0000-4000-8000-000000000001';
  v_ver uuid := '62700000-0000-4000-8000-000000000002';
  v_bot_principal uuid := '62700000-0000-4000-8000-00000000b001';
  v_user uuid := '62700000-0000-4000-8000-000000000003';
  v_room text := '!chips0627:chat.example';
  v_matrix_user text := '@chips_person_0627:atumplatform.com';
  v_chat bigint;
  v_res jsonb;
  v_exp bigint := floor(extract(epoch from clock_timestamp() + interval '1 day') * 1000)::bigint;
begin
  insert into atum.principals(id, kind, state) values
    (v_bot_principal, 'app', 'active'),
    (v_user, 'human', 'active');

  insert into atum.apps(id, slug, display_name, verification_tier, status, disabled_at, disabled_reason)
  values (v_app, 'neutral-chips-0627', 'Neutral Chips 0627 App', 'verified', 'disabled', clock_timestamp(), '0627 fixture');

  insert into atum.app_versions(
    id, app_id, version, runtime_kind, runtime_base_url, protocol_version, config_digest, status,
    conformance_status, conformance_evidence_digest, conformance_checked_at, approved_at
  ) values (
    v_ver, v_app, '627.synthetic', 'remote', 'https://neutral-chips-0627.atumplatform.com', 2, repeat('1', 64),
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
    v_app, 'neutral-chips-0627', v_bot_principal, 'https://mas.test', 'NEUTRALCHIPS0627',
    '@app-neutral-chips-0627:atumplatform.com', 'neutral_chips_0627_bot', 'Neutral Chips 0627',
    '/specialists/neutral-chips-0627.png', repeat('c', 64), 'atum.turn-memory/1', 'atum.turn-room/1',
    false, false, 1, 'chat', 'chat', 'active'
  );

  perform atum.bot_api_app_register(v_app);
  perform atum.bot_api_operator_set_mode(v_app, 'bot_api', 'test 0627');

  insert into atum.principal_identities(issuer, subject, principal) values
    ('https://mas.test', 'CHIPS0627U1', v_user);
  insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user) values
    (v_user, 'https://mas.test', 'CHIPS0627U1', v_matrix_user);

  perform atum_private.canonical_room_record(v_user, v_app, null, v_room);
  insert into atum_private.bot_panel_bindings(app_id, principal, revision, linked)
  values (v_app, v_user, 1, true);

  v_res := atum.bot_api_ingress_admit(
    v_app, 'client_sync', v_room, '$ev_start_0627', 'start', v_room,
    jsonb_build_object('sender_principal_ref', v_matrix_user, 'display_name', 'Alex', 'timestamp', 1765190000, 'kind', 'start', 'text', '/start')
  );
  v_chat := (v_res -> 'update' -> 'message' -> 'chat' ->> 'id')::bigint;

  -- What the 1.5 Shell stores: a route chip and a reply chip carrying the input-only `lang`.
  v_res := atum.bot_api_chat_chips_set(
    v_app, v_ver, v_chat,
    jsonb_build_array(
      jsonb_build_object(
        'id', 'r_lang', 'kind', 'route', 'label', 'Open', 'route_id', 'inbox', 'url', 'https://neutral.example/inbox',
        'tone', 'neutral', 'icon', 'heart', 'expires_at', v_exp, 'dismissible', false, 'lang', 'en'
      ),
      jsonb_build_object(
        'id', 'p_lang', 'kind', 'reply', 'label', 'Ask', 'text', 'Ask now',
        'tone', 'neutral', 'expires_at', v_exp, 'dismissible', true, 'lang', 'vi'
      )
    ),
    repeat('a', 64), 0, clock_timestamp() + interval '1 day', 1
  );
  if (v_res ->> 'conflict')::boolean or (v_res ->> 'revision')::bigint <> 1 then
    raise exception 'expected the 1.5 write to commit revision 1: %', v_res;
  end if;

  insert into chips_0627 values
    ('legacy', atum.matrix_app_bot_chat_chips_read(v_user, v_app, v_ver, v_room)),
    ('opt_out', atum.matrix_app_bot_chat_chips_read(v_user, v_app, v_ver, v_room, false)),
    ('opt_in', atum.matrix_app_bot_chat_chips_read(v_user, v_app, v_ver, v_room, true));
end $$;

select is(
  (select jsonb_array_length(body -> 'chips') from chips_0627 where kind = 'legacy'),
  2,
  'the legacy read returns both chips written with lang'
);

select is(
  (select count(*)::int from chips_0627, jsonb_array_elements(body -> 'chips') c(val)
   where kind = 'legacy' and c.val ? 'lang'),
  0,
  'the legacy read (pre-1.5 Shell) never returns lang'
);

select is(
  (select body from chips_0627 where kind = 'legacy'),
  (select body from chips_0627 where kind = 'opt_out'),
  'the legacy read equals the 5-argument read with p_include_langs = false'
);

select is(
  (select jsonb_agg(c.val ->> 'lang' order by c.ord) from chips_0627, jsonb_array_elements(body -> 'chips') with ordinality c(val, ord)
   where kind = 'opt_in'),
  '["en", "vi"]'::jsonb,
  'the opt-in read returns the stored lang for the 1.5 Shell'
);

select * from finish();
rollback;
