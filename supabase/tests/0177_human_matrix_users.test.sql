begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(96);

-- ── The boundary: a private table, service-only functions, an internal limit ──────────
select ok((select relrowsecurity from pg_class where oid = 'atum_private.human_matrix_users'::regclass),
  'human_matrix_users keeps RLS');
select ok(not has_table_privilege(r, 'atum_private.human_matrix_users', 'SELECT,INSERT,UPDATE,DELETE'),
    r || ' has no direct access to human_matrix_users')
  from unnest(array['anon', 'authenticated', 'service_role']) r;
select ok(has_function_privilege('service_role', f, 'EXECUTE') and not has_function_privilege('anon', f, 'EXECUTE')
    and not has_function_privilege('authenticated', f, 'EXECUTE') and not has_function_privilege('public', f, 'EXECUTE'),
    f || ' is service-only')
  from unnest(array['atum.matrix_human_user_recorded(uuid)', 'atum.matrix_human_user_record(uuid,text,text,text)',
    'atum.matrix_human_users_pending(text,uuid,integer)', 'atum.alias_directory_check(uuid,text,text)',
    'atum.alias_directory_lookup(uuid,text)']) f;
select ok(not has_function_privilege(r, 'atum_private.alias_directory_bound(uuid,text)', 'EXECUTE'),
    'the directory limit is internal: ' || r || ' cannot call it')
  from unnest(array['anon', 'authenticated', 'service_role', 'public']) r;
select ok(prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'], 'definer search path is pinned for ' || proname)
  from pg_proc where pronamespace = 'atum'::regnamespace
    and proname in ('matrix_human_user_recorded', 'matrix_human_user_record', 'matrix_human_users_pending',
      'alias_directory_check', 'alias_directory_lookup');
select ok(not prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'],
    'the directory limit runs as its definer caller, with a pinned search path')
  from pg_proc where oid = 'atum_private.alias_directory_bound(uuid,text)'::regprocedure;

-- ── Three people and one agent at one issuer, one person at another ───────────────────
select set_config('t.a', atum.matrix_resolve_principal('https://people-0177.example', 'PERSONA0000000000000000001')->>'principal', true);
select set_config('t.b', atum.matrix_resolve_principal('https://people-0177.example', 'PERSONB0000000000000000001')->>'principal', true);
select set_config('t.c', atum.matrix_resolve_principal('https://people-0177.example', 'PERSONC0000000000000000001')->>'principal', true);
select set_config('t.z', atum.matrix_resolve_principal('https://other-0177.example', 'PERSONZ0000000000000000001')->>'principal', true);
select set_config('t.a_agent', atum.matrix_assign_agent(current_setting('t.a')::uuid, 'https://people-0177.example',
  'AGENTA000000000000000001', '@agent-aaaaaaaaaaaaaaaaaaaa:people.example')::text, true);
-- The people searching, at their own issuer: every lookup counts against its owner (G4-14).
select set_config('t.s', atum.matrix_resolve_principal('https://searchers-0177.example', 'SEARCHERS000000000000000001')->>'principal', true);
select set_config('t.r' || n, atum.matrix_resolve_principal('https://searchers-0177.example', 'SEARCHER' || n || '00000000000000000001')->>'principal', true)
  from generate_series(1, 4) n;
-- A company whose room manager has its own Matrix account, and an app with none.
select set_config('t.boss', atum.matrix_resolve_principal('https://company-0177.example', 'BOSS00000000000000000000001')->>'principal', true);
select set_config('t.company', atum.company_workspace_command(current_setting('t.boss')::uuid, 'create', null,
  jsonb_build_object('requestId', gen_random_uuid(), 'displayName', 'People 0177'))#>>'{company,id}', true);
select set_config('t.controller', gen_random_uuid()::text, true);
insert into atum_private.cloud_controllers (id) values (current_setting('t.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('t.controller')::uuid,repeat('7',64));
select set_config('t.manager', atum.company_channel_manager_assign(current_setting('t.controller')::uuid,repeat('7',64),
  'https://company-0177.example','MANAGER0177','@manager-0177:company.example')::text, true);
insert into atum.principals (id, kind) values ('17700000-0000-4000-8000-0000000000a9', 'app');
-- A usable app has a real registry binding; a bare principal is intentionally
-- not alias-eligible after 0424. Own the binding in this rolled-back fixture.
insert into atum.apps(id,slug,display_name,verification_tier)
 values('17700000-0000-4000-8000-0000000000a9','people-app-0177','Alias test app','official');
insert into atum_private.app_bots(app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,
 direct_profile,group_profile,disclosure_version,open_route,purchase_route,state)
 values('17700000-0000-4000-8000-0000000000a9','people-app-0177','17700000-0000-4000-8000-0000000000a9','people_tools_bot','Alias test app','/test.png',repeat('a',64),
 'atum.turn-memory/1','atum.turn-room/1',1,'chat','chat','provisioning');


-- ── Recording a person's own Matrix ID ────────────────────────────────────────────────
set local role service_role;
select is(atum.matrix_human_user_recorded(current_setting('t.a')::uuid), false, 'a new person has no recorded Matrix ID');
select is(atum.matrix_human_user_record(current_setting('t.a')::uuid, 'https://people-0177.example', 'PERSONA0000000000000000001',
    '@user-0123456789abcdef0123456789abcdef:people.example'),
  '{"matrixUser":"@user-0123456789abcdef0123456789abcdef:people.example","replayed":false}'::jsonb,
  'the ID MAS holds for their own identity is recorded');
select is(atum.matrix_human_user_recorded(current_setting('t.a')::uuid), true, 'and is then known');
select is(atum.matrix_human_user_record(current_setting('t.a')::uuid, 'https://people-0177.example', 'PERSONA0000000000000000001',
    '@user-0123456789abcdef0123456789abcdef:people.example')->>'replayed', 'true', 'recording it again is a harmless replay');
select throws_ok($$select atum.matrix_human_user_record(current_setting('t.a')::uuid, 'https://people-0177.example',
  'PERSONA0000000000000000001', '@someone-else:people.example')$$, 'PT409', 'matrix_conflict', 'a recorded ID is never overwritten');
select throws_ok($$select atum.matrix_human_user_record(current_setting('t.b')::uuid, 'https://people-0177.example',
  'PERSONB0000000000000000001', '@user-0123456789abcdef0123456789abcdef:people.example')$$, 'PT409', 'matrix_conflict',
  'one person''s ID is never recorded for another');
select throws_ok($$select atum.matrix_human_user_record(current_setting('t.b')::uuid, 'https://people-0177.example',
  'PERSONB0000000000000000001', '@agent-aaaaaaaaaaaaaaaaaaaa:people.example')$$, 'PT409', 'matrix_conflict', 'nor an agent''s');
select throws_ok($$select atum.matrix_human_user_record(current_setting('t.b')::uuid, 'https://people-0177.example',
  'PERSONB0000000000000000001', '@manager-0177:company.example')$$, 'PT409', 'matrix_conflict', 'nor a company service''s');
select throws_ok($$select atum.matrix_human_user_record(current_setting('t.b')::uuid, 'https://people-0177.example',
  'PERSONA0000000000000000001', '@bea:people.example')$$, 'P0001', 'matrix_denied',
  'only the person''s own identity: never another person''s subject');
select throws_ok($$select atum.matrix_human_user_record(current_setting('t.b')::uuid, 'https://other-0177.example',
  'PERSONB0000000000000000001', '@bea:people.example')$$, 'P0001', 'matrix_denied', 'nor their subject at another issuer');
select throws_ok($$select atum.matrix_human_user_record(current_setting('t.a_agent')::uuid, 'https://people-0177.example',
  'AGENTA000000000000000001', '@agent-aaaaaaaaaaaaaaaaaaaa:people.example')$$, 'P0001', 'matrix_denied', 'an agent is not a person');
select throws_ok($$select atum.matrix_human_user_record('17700000-0000-4000-8000-000000000099', 'https://people-0177.example',
  'PERSONB0000000000000000001', '@bea:people.example')$$, 'P0001', 'matrix_denied', 'an unknown principal records nothing');

create temporary table invalid_records (owner uuid, issuer text, mas_user text, matrix_user text, why text) on commit drop;
insert into invalid_records values
  (null, 'https://people-0177.example', 'PERSONB0000000000000000001', '@bea:people.example', 'no person'),
  (current_setting('t.b')::uuid, null, 'PERSONB0000000000000000001', '@bea:people.example', 'no issuer'),
  (current_setting('t.b')::uuid, '', 'PERSONB0000000000000000001', '@bea:people.example', 'an empty issuer'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', null, '@bea:people.example', 'no MAS user'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', 'person-b', '@bea:people.example', 'a MAS user ID is alphanumeric'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', repeat('B', 65), '@bea:people.example', 'of at most 64 characters'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', 'PERSONB0000000000000000001', null, 'no Matrix ID'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', 'PERSONB0000000000000000001', 'bea', 'a Matrix ID starts with @'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', 'PERSONB0000000000000000001', '@bea', 'and names its server'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', 'PERSONB0000000000000000001', '@Bea:people.example',
    'MAS usernames are lowercase'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', 'PERSONB0000000000000000001', '@bea:people example',
    'a server name has no space'),
  (current_setting('t.b')::uuid, 'https://people-0177.example', 'PERSONB0000000000000000001', '@' || repeat('b', 256) || ':people.example',
    'a localpart has at most 255 characters');
select throws_ok(format('select atum.matrix_human_user_record(%L, %L, %L, %L)', owner, issuer, mas_user, matrix_user),
    'P0001', 'matrix_invalid', 'refused: ' || why)
  from invalid_records order by why;

update atum.principals set state = 'suspended' where id = current_setting('t.c')::uuid;
select throws_ok($$select atum.matrix_human_user_record(current_setting('t.c')::uuid, 'https://people-0177.example',
  'PERSONC0000000000000000001', '@cee:people.example')$$, 'P0001', 'matrix_denied', 'a suspended person records nothing');
update atum.principals set state = 'active' where id = current_setting('t.c')::uuid;

-- ── The operator backfill's work list ──────────────────────────────────────────────────
select is((select array_agg(e->>'principal' order by e->>'principal')
    from jsonb_array_elements(atum.matrix_human_users_pending('https://people-0177.example', null, 100)) e),
  (select array_agg(x order by x) from unnest(array[current_setting('t.b'), current_setting('t.c')]) x),
  'it lists exactly the unrecorded active people of one issuer: no recorded person, no agent');
select is((select array_agg(distinct k order by k)
    from jsonb_array_elements(atum.matrix_human_users_pending('https://people-0177.example', null, 100)) e, jsonb_object_keys(e) k),
  array['masUser', 'principal'], 'each entry is a principal and its MAS user, nothing more');
select is(jsonb_array_length(atum.matrix_human_users_pending('https://people-0177.example', null, 1)), 1, 'a page is bounded');
select is(jsonb_array_length(atum.matrix_human_users_pending('https://people-0177.example',
    (atum.matrix_human_users_pending('https://people-0177.example', null, 1)->0->>'principal')::uuid, 100)), 1,
  'and the next page continues after its last principal');
select is((select array_agg(e->>'principal') from jsonb_array_elements(atum.matrix_human_users_pending('https://other-0177.example', null, 100)) e),
  array[current_setting('t.z')], 'another issuer''s people are listed only for that issuer');
update atum.principals set state = 'suspended' where id = current_setting('t.c')::uuid;
select ok(not exists (select 1 from jsonb_array_elements(atum.matrix_human_users_pending('https://people-0177.example', null, 100)) e
  where e->>'principal' = current_setting('t.c')), 'a suspended person is not listed');
update atum.principals set state = 'active' where id = current_setting('t.c')::uuid;
select throws_ok($$select atum.matrix_human_users_pending('https://people-0177.example', null, 0)$$, 'P0001', 'matrix_invalid',
  'a page holds at least one person');
select throws_ok($$select atum.matrix_human_users_pending('https://people-0177.example', null, 501)$$, 'P0001', 'matrix_invalid',
  'and at most 500');
select throws_ok($$select atum.matrix_human_users_pending(null, null, 10)$$, 'P0001', 'matrix_invalid', 'an issuer is required');

-- ── Lookup: a person's recorded ID, only for an assigned handle whose holder is live ──
select is(atum.alias_operator_assign('op:people', 'annie', current_setting('t.a')::uuid, 0, 'people lookup test', false,
  '17700000-0000-4000-8000-000000000101')->>'state', 'assigned', 'a person holds a handle');
select is(atum.alias_operator_assign('op:people', 'bea', current_setting('t.b')::uuid, 0, 'people lookup test', false,
  '17700000-0000-4000-8000-000000000102')->>'state', 'assigned', 'so does another');
select is(atum.alias_operator_assign('op:people', 'annie_helper_bot', current_setting('t.a_agent')::uuid, 0, 'people lookup test',
  false, '17700000-0000-4000-8000-000000000103')->>'state', 'assigned', 'and the first person''s agent');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, '@Annie') - 'principal',
  '{"handle":"annie","state":"assigned","kind":"human","generation":1,"matrixUser":"@user-0123456789abcdef0123456789abcdef:people.example"}'::jsonb,
  'a person found by handle carries their recorded Matrix ID');
select is(atum.alias_lookup('annie')->'matrixUser', 'null'::jsonb,
  '0154''s own lookup is unchanged: a person''s ID is answered only within an owner''s budget');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'bea')->'matrixUser', 'null'::jsonb,
  'a person not yet recorded resolves with no ID');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'annie_helper_bot')->>'matrixUser',
  '@agent-aaaaaaaaaaaaaaaaaaaa:people.example', 'an agent still resolves to its own Matrix ID');
select is((select array_agg(k order by k) from jsonb_object_keys(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'annie')) k),
  array['generation', 'handle', 'kind', 'matrixUser', 'principal', 'state'], 'the lookup carries the same fields as 0154''s');
select is(atum.matrix_human_user_record(current_setting('t.b')::uuid, 'https://people-0177.example', 'PERSONB0000000000000000001',
  '@bea:people.example')->>'matrixUser', '@bea:people.example', 'the second person''s ID is recorded later');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'bea')->>'matrixUser', '@bea:people.example',
  'and their handle now carries it');
select is(atum.alias_operator_hold('op:people', 'held_people', current_setting('t.a')::uuid, 'people lookup test',
  '17700000-0000-4000-8000-000000000104')->>'state', 'held_unassigned', 'a handle is held for a person');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'held_people'),
  '{"handle":"held_people","state":"unavailable"}'::jsonb, 'a held handle reveals no holder and no ID');
select is(atum.alias_operator_reserve('op:people', 'reserved_people', 'people lookup test',
  '17700000-0000-4000-8000-000000000105')->>'state', 'reserved', 'an operator reserves a handle');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'reserved_people'),
  '{"handle":"reserved_people","state":"unavailable"}'::jsonb, 'a reserved handle reveals nothing');
select is(atum.alias_operator_assign('op:people', 'people_company', current_setting('t.company')::uuid, 0, 'people lookup test',
  false, '17700000-0000-4000-8000-000000000106')->>'state', 'assigned', 'a company holds a handle');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'people_company') - 'principal',
  '{"handle":"people_company","state":"assigned","kind":"organization","generation":1,"matrixUser":null}'::jsonb,
  'a company''s handle carries no Matrix ID: neither its room services'' nor any person''s');
select is(atum.alias_operator_assign('op:people', 'people_tools_bot', '17700000-0000-4000-8000-0000000000a9', 0, 'people lookup test',
  false, '17700000-0000-4000-8000-000000000107')->>'state', 'assigned', 'so does an app');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'people_tools_bot') - 'principal',
  '{"handle":"people_tools_bot","state":"assigned","kind":"app","generation":1,"matrixUser":null}'::jsonb,
  'an app with no Matrix account carries no ID');
select is(atum.alias_directory_check(current_setting('t.s')::uuid, '@Fresh_People', 'human'), atum.alias_check('@Fresh_People', 'human'),
  'a check answers exactly as 0154''s check');

update atum.principals set state = 'suspended' where id = current_setting('t.a')::uuid;
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'annie'), '{"handle":"annie","state":"unavailable"}'::jsonb,
  'a suspended person''s handle reveals no principal and no ID');
update atum.principals set state = 'active' where id = current_setting('t.a')::uuid;
select is(atum.alias_operator_quarantine('op:people', 'annie', 1, 'people lookup test',
  '17700000-0000-4000-8000-000000000108')->>'state', 'quarantined', 'a handle is repossessed');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'annie'), '{"handle":"annie","state":"unavailable"}'::jsonb,
  'a quarantined handle reveals nothing');
select is(atum.alias_operator_assign('op:people', 'annie', current_setting('t.c')::uuid, 1, 'people lookup test', false,
  '17700000-0000-4000-8000-000000000109')->>'generation', '2', 'and given to someone new');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'annie') - 'principal',
  '{"handle":"annie","state":"assigned","kind":"human","generation":2,"matrixUser":null}'::jsonb,
  'a reassigned handle never carries its earlier holder''s ID');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'nobody_people'),
  '{"handle":"nobody_people","state":"available"}'::jsonb, 'a free handle reveals nothing');

-- ── Per-owner directory limits (G4-14) ─────────────────────────────────────────────────
select is((select count(*)::int from (select atum.alias_directory_lookup(current_setting('t.r1')::uuid, 'nobody_people')->>'state' s
    from generate_series(1, 30)) x where s = 'available'), 30, 'a person looks up thirty handles in ten minutes');
select is((select array[sum(count) filter (where bucket = 'alias-directory-lookup-600:' || current_setting('t.r1')),
    sum(count) filter (where bucket = 'alias-directory-lookup-86400:' || current_setting('t.r1'))]::int[] from atum.rate_limits),
  array[30, 30], 'each lookup counts once against the ten-minute and the daily budget');
-- A budget spent (this window and the next, so the test never straddles one).
insert into atum.rate_limits (bucket, window_start, count)
  select 'alias-directory-lookup-600:' || current_setting('t.r2'),
    to_timestamp((floor(extract(epoch from clock_timestamp()) / 600) + w) * 600), 30 from generate_series(0, 1) w;
select throws_ok(format('select atum.alias_directory_lookup(%L, %L)', current_setting('t.r2'), 'bea'),
  'PT429', 'alias_rate_limited', 'the thirty-first lookup in ten minutes is refused with 429, revealing nothing');
do $$
declare detail text;
begin
  perform atum.alias_directory_lookup(current_setting('t.r2')::uuid, 'bea');
  raise exception 'expected a refusal';
exception when sqlstate 'PT429' then
  get stacked diagnostics detail = pg_exception_detail;
  perform set_config('t.retry', detail, true);
end $$;
select ok(current_setting('t.retry') ~ '^[0-9]+$' and current_setting('t.retry')::integer between 1 and 600,
  'the refusal names the seconds until the ten-minute window ends');
select is((select max(count) from atum.rate_limits where bucket = 'alias-directory-lookup-600:' || current_setting('t.r2')), 30,
  'a refused lookup is not counted');
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'bea')->>'matrixUser', '@bea:people.example',
  'another person is unaffected: the limit is per owner');
select is(atum.alias_directory_check(current_setting('t.r2')::uuid, 'fresh_people', 'human')->>'available', 'true',
  'checks have their own budget: a person out of lookups can still check a handle');
insert into atum.rate_limits (bucket, window_start, count)
  select 'alias-directory-lookup-86400:' || current_setting('t.r3'),
    to_timestamp((floor(extract(epoch from clock_timestamp()) / 86400) + w) * 86400), 200 from generate_series(0, 1) w;
select throws_ok(format('select atum.alias_directory_lookup(%L, %L)', current_setting('t.r3'), 'bea'),
  'PT429', 'alias_rate_limited', 'after two hundred lookups in a day the next is refused, whatever the hour');
do $$
declare detail text;
begin
  perform atum.alias_directory_lookup(current_setting('t.r3')::uuid, 'bea');
  raise exception 'expected a refusal';
exception when sqlstate 'PT429' then
  get stacked diagnostics detail = pg_exception_detail;
  perform set_config('t.retry_day', detail, true);
end $$;
select ok(current_setting('t.retry_day') ~ '^[0-9]+$' and current_setting('t.retry_day')::integer between 1 and 86400,
  'and names the seconds until the day ends');
insert into atum.rate_limits (bucket, window_start, count)
  select 'alias-directory-check-600:' || current_setting('t.r4'),
    to_timestamp((floor(extract(epoch from clock_timestamp()) / 600) + w) * 600), 30 from generate_series(0, 1) w;
select throws_ok(format('select atum.alias_directory_check(%L, %L, %L)', current_setting('t.r4'), 'fresh_people', 'human'),
  'PT429', 'alias_rate_limited', 'the thirty-first check in ten minutes is refused with 429');
select is(atum.alias_directory_lookup(current_setting('t.r4')::uuid, 'nobody_people')->>'state', 'available',
  'and lookups keep their own budget');

-- ── The table's own guards ─────────────────────────────────────────────────────────────
select throws_ok($$insert into atum_private.human_matrix_users (principal, issuer, mas_user, matrix_user)
  values (current_setting('t.c')::uuid, 'https://people-0177.example', 'PERSONC0000000000000000001', '@cee:people.example')$$,
  '42501', null, 'the service writes only through the record function');
reset role;
select throws_ok($$insert into atum_private.human_matrix_users (principal, issuer, mas_user, matrix_user)
  values (current_setting('t.c')::uuid, 'https://people-0177.example', 'PERSONC0000000000000000001', 'cee')$$,
  '23514', null, 'the table refuses a malformed Matrix ID');
select throws_ok($$insert into atum_private.human_matrix_users (principal, issuer, mas_user, matrix_user)
  values (current_setting('t.c')::uuid, 'https://people-0177.example', 'NOSUCHSUBJECT', '@cee:people.example')$$,
  '23503', null, 'and an identity that does not exist');
select throws_ok($$delete from atum.principal_identities where principal = current_setting('t.b')::uuid$$,
  '23503', null, 'the identity behind a recorded ID cannot be deleted while it is recorded');
insert into atum.principals (id, kind) values ('17700000-0000-4000-8000-0000000000b9', 'human');
update atum.principal_identities set principal = '17700000-0000-4000-8000-0000000000b9' where principal = current_setting('t.b')::uuid;
select is(atum.alias_directory_lookup(current_setting('t.s')::uuid, 'bea') - 'principal',
  '{"handle":"bea","state":"assigned","kind":"human","generation":1,"matrixUser":null}'::jsonb,
  'an identity that is no longer the person''s takes the recorded ID with it: assigned, with no ID');
update atum.principal_identities set principal = current_setting('t.b')::uuid where principal = '17700000-0000-4000-8000-0000000000b9';
select throws_ok($$select atum_private.alias_directory_bound(gen_random_uuid(), 'list')$$, '22023', 'alias_invalid',
  'an unknown directory action is refused, never left unbounded');
select throws_ok($$select atum_private.alias_directory_bound(null, 'lookup')$$, '22023', 'alias_invalid',
  'a directory limit always names its owner');

select * from finish();
rollback;
