begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(119);

-- ── The boundary: private tables, service-only functions, internal steps ─────────────────
select ok((select relrowsecurity from pg_class where oid = t::regclass), t || ' keeps RLS')
  from unnest(array['atum_private.account_verifications', 'atum_private.account_verification_events']) t;
select ok(not has_table_privilege(r, t, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'), r || ' has no privilege on ' || t)
  from unnest(array['anon', 'authenticated', 'service_role']) r,
    unnest(array['atum_private.account_verifications', 'atum_private.account_verification_events']) t;
select ok(has_function_privilege('service_role', f, 'EXECUTE') and not has_function_privilege('anon', f, 'EXECUTE')
    and not has_function_privilege('authenticated', f, 'EXECUTE') and not has_function_privilege('public', f, 'EXECUTE'),
    f || ' is service-only')
  from unnest(array['atum.account_verification_set(text,text,text,text,text,uuid)',
    'atum.account_verification_clear(text,text,text,uuid)', 'atum.account_verification_plan(text,text)',
    'atum.official_accounts(uuid)']) f;
select ok(prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'], 'definer search path is pinned for ' || proname)
  from pg_proc where pronamespace = 'atum'::regnamespace
    and proname in ('account_verification_set', 'account_verification_clear', 'account_verification_plan', 'official_accounts');
select ok(not has_function_privilege(r, p.oid, 'EXECUTE'), p.oid::regprocedure::text || ' is internal to ' || r)
  from pg_proc p, unnest(array['service_role', 'authenticated', 'anon']) r
  where p.pronamespace = 'atum_private'::regnamespace and p.proname like 'account\_verification\_%';

-- ── People at one issuer, one agent, one company service, one reader ──────────────────
select set_config('t.f', atum.matrix_resolve_principal('https://people-0187.example', 'FOUNDER00000000000000000001')->>'principal', true);
select set_config('t.f2', atum.matrix_resolve_principal('https://people-0187.example', 'SECOND000000000000000000001')->>'principal', true);
select set_config('t.v', atum.matrix_resolve_principal('https://people-0187.example', 'VERIFIED0000000000000000001')->>'principal', true);
select set_config('t.s', atum.matrix_resolve_principal('https://people-0187.example', 'SUSPEND00000000000000000001')->>'principal', true);
select set_config('t.u', atum.matrix_resolve_principal('https://people-0187.example', 'UNRECORDED00000000000000001')->>'principal', true);
select set_config('t.o', atum.matrix_resolve_principal('https://readers-0187.example', 'READER000000000000000000001')->>'principal', true);
select set_config('t.o2', atum.matrix_resolve_principal('https://readers-0187.example', 'READER000000000000000000002')->>'principal', true);
select set_config('t.r', atum.matrix_resolve_principal('https://readers-0187.example', 'READER000000000000000000003')->>'principal', true);
select set_config('t.agent', atum.matrix_assign_agent(current_setting('t.f2')::uuid, 'https://people-0187.example',
  'AGENT0187000000000000000001', '@agent-0187000000000000000a:people.example')::text, true);
select set_config('t.boss', atum.matrix_resolve_principal('https://company-0187.example', 'BOSS00000000000000000000001')->>'principal', true);
select set_config('t.company', atum.company_workspace_command(current_setting('t.boss')::uuid, 'create', null,
  jsonb_build_object('requestId', gen_random_uuid(), 'displayName', 'People 0187'))#>>'{company,id}', true);
select set_config('t.controller', gen_random_uuid()::text, true);
insert into atum_private.cloud_controllers (id) values (current_setting('t.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('t.controller')::uuid,repeat('8',64));
select atum.company_channel_manager_assign(current_setting('t.controller')::uuid,repeat('8',64),
  'https://company-0187.example','MANAGER0187','@manager-0187:company.example');
select atum.matrix_human_user_record(current_setting('t.' || who)::uuid, 'https://people-0187.example', subject, matrix_user)
  from (values ('f', 'FOUNDER00000000000000000001', '@user-ffffffffffffffffffffffffffffffff:people.example'),
    ('f2', 'SECOND000000000000000000001', '@user-22222222222222222222222222222222:people.example'),
    ('v', 'VERIFIED0000000000000000001', '@user-0123456789abcdef0123456789abcdef:people.example'),
    ('s', 'SUSPEND00000000000000000001', '@user-55555555555555555555555555555555:people.example')) people (who, subject, matrix_user);

set local role service_role;

-- ── Before anything is recorded ────────────────────────────────────────────────────────
select is(atum.official_accounts(current_setting('t.o')::uuid), '{"founder":null,"accounts":[]}'::jsonb,
  'with no one recorded the answer names no founder and lists no one');

-- ── Setting the Founder ────────────────────────────────────────────────────────────────
select is(atum.account_verification_set('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example', 'official',
    'founder', 'the Founder account (O7)', '18700000-0000-4000-8000-000000000001'),
  jsonb_build_object('principal', current_setting('t.f'), 'tier', 'official', 'role', 'founder', 'generation', 1),
  'an active person with a recorded Matrix ID becomes the official Founder');
select is(atum.account_verification_set('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example', 'official',
    'founder', 'the Founder account (O7)', '18700000-0000-4000-8000-000000000001'),
  jsonb_build_object('principal', current_setting('t.f'), 'tier', 'official', 'role', 'founder', 'generation', 1, 'replayed', true),
  'the same request again replays what it answered');
select throws_ok($$select atum.account_verification_set('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example',
  'verified', null, 'the Founder account (O7)', '18700000-0000-4000-8000-000000000001')$$, 'PT409',
  'account_verification_request_conflict', 'the same request for a different change is a conflict');
select throws_ok($$select atum.account_verification_set('op:minh', '@user-0123456789abcdef0123456789abcdef:people.example',
  'official', null, 'the Founder account (O7)', '18700000-0000-4000-8000-000000000001')$$, 'PT409',
  'account_verification_request_conflict', 'and so is the same request for another person');
select throws_ok($$select atum.account_verification_clear('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example',
  'the Founder account (O7)', '18700000-0000-4000-8000-000000000001')$$, 'PT409',
  'account_verification_request_conflict', 'or the same request ID used to clear');
select is(atum.account_verification_set('op:other', '@user-ffffffffffffffffffffffffffffffff:people.example', 'official',
    'founder', 'confirming', '18700000-0000-4000-8000-000000000001')->>'generation', '1',
  'request IDs are per operator: another operator''s same ID is a new request, and the same state changes nothing');
select throws_ok($$select atum.account_verification_set('op:minh', '@user-22222222222222222222222222222222:people.example',
  'official', 'founder', 'a second founder', '18700000-0000-4000-8000-000000000002')$$, 'PT409',
  'account_verification_role_taken', 'a second Founder is refused while one holds the role');
reset role;
select is((select count(*)::int from atum_private.account_verification_events where principal = current_setting('t.f')::uuid), 2,
  'yet every accepted request is audited');
select is((select count(*)::int from atum_private.account_verification_events where principal = current_setting('t.f2')::uuid), 0,
  'and the refusal leaves no trace');
set local role service_role;

-- ── Who can be listed ──────────────────────────────────────────────────────────────────
select throws_ok(format('select atum.account_verification_set(%L, %L, %L, null, %L, %L)', 'op:minh', id, 'official',
    'denied test', gen_random_uuid()), '42501', 'account_verification_denied', 'denied: ' || why)
  from (values ('@agent-0187000000000000000a:people.example', 'an agent'),
    ('@manager-0187:company.example', 'a company''s room service'),
    ('@user-99999999999999999999999999999999:people.example', 'an unknown Matrix ID'),
    ('@unrecorded:people.example', 'a person whose Matrix ID is not recorded')) denials (id, why);
update atum.principals set state = 'suspended' where id = current_setting('t.s')::uuid;
select throws_ok($$select atum.account_verification_set('op:minh', '@user-55555555555555555555555555555555:people.example',
  'official', null, 'suspended test', '18700000-0000-4000-8000-000000000003')$$, '42501', 'account_verification_denied',
  'denied: a suspended person');
update atum.principals set state = 'active' where id = current_setting('t.s')::uuid;

create temporary table invalid_sets (operator text, matrix_user text, tier text, role text, reason text, request uuid, why text)
  on commit drop;
insert into invalid_sets values
  ('', '@user-22222222222222222222222222222222:people.example', 'official', null, 'r', gen_random_uuid(), 'an empty operator'),
  ('migration:0187', '@user-22222222222222222222222222222222:people.example', 'official', null, 'r', gen_random_uuid(),
    'a migration is never an operator'),
  ('op minh', '@user-22222222222222222222222222222222:people.example', 'official', null, 'r', gen_random_uuid(), 'a space in the operator'),
  (repeat('o', 129), '@user-22222222222222222222222222222222:people.example', 'official', null, 'r', gen_random_uuid(),
    'an operator over 128 characters'),
  ('op:minh', '@user-22222222222222222222222222222222:people.example', 'official', null, 'r', null, 'no request'),
  ('op:minh', '@user-22222222222222222222222222222222:people.example', 'official', null, '', gen_random_uuid(), 'an empty reason'),
  ('op:minh', '@user-22222222222222222222222222222222:people.example', 'official', null, repeat('r', 501), gen_random_uuid(),
    'a reason over 500 characters'),
  ('op:minh', 'user-22222222222222222222222222222222', 'official', null, 'r', gen_random_uuid(), 'a malformed Matrix ID'),
  ('op:minh', '@User:people.example', 'official', null, 'r', gen_random_uuid(), 'an uppercase localpart'),
  ('op:minh', '@user-22222222222222222222222222222222:people.example', 'unverified', null, 'r', gen_random_uuid(),
    'unverified is not a tier'),
  ('op:minh', '@user-22222222222222222222222222222222:people.example', null, null, 'r', gen_random_uuid(), 'no tier'),
  ('op:minh', '@user-22222222222222222222222222222222:people.example', 'official', 'support', 'r', gen_random_uuid(),
    'an unknown role'),
  ('op:minh', '@user-22222222222222222222222222222222:people.example', 'verified', 'founder', 'r', gen_random_uuid(),
    'the Founder is official, never merely verified');
select throws_ok(format('select atum.account_verification_set(%L, %L, %L, %L, %L, %L)', operator, matrix_user, tier, role,
    reason, request), '22023', 'account_verification_invalid', 'refused: ' || why)
  from invalid_sets order by why;

-- ── The read ───────────────────────────────────────────────────────────────────────────
select is(atum.account_verification_set('op:minh', '@user-0123456789abcdef0123456789abcdef:people.example', 'verified', null,
  'a verified account', '18700000-0000-4000-8000-000000000004')->>'generation', '1', 'a person can be verified, with no role');
select is(atum.official_accounts(current_setting('t.o')::uuid),
  '{"founder":{"user_id":"@user-ffffffffffffffffffffffffffffffff:people.example"},"accounts":[
    {"user_id":"@user-ffffffffffffffffffffffffffffffff:people.example","tier":"official","role":"founder","handle":null,
     "roster_default":true,"roster_order":0,"roster_state":"available"},
    {"user_id":"@user-0123456789abcdef0123456789abcdef:people.example","tier":"verified","role":null,"handle":null}]}'::jsonb,
  'the answer names the Founder once, official, ordered by tier then Matrix ID, with no handle before one is assigned');
select ok(
  (select array_agg(distinct k order by k)
   from jsonb_array_elements(atum.official_accounts(current_setting('t.o')::uuid)->'accounts') a,
     jsonb_object_keys(a) k)
    = array['handle', 'role', 'roster_default', 'roster_order', 'roster_state', 'tier', 'user_id']
  and not exists (
    select 1
    from jsonb_array_elements(atum.official_accounts(current_setting('t.o')::uuid)->'accounts') a,
      jsonb_object_keys(a) k
    where k not in ('handle', 'role', 'tier', 'user_id',
      'roster_default', 'roster_order', 'roster_state'))
  and not exists (
    select 1
    from jsonb_array_elements(atum.official_accounts(current_setting('t.o')::uuid)->'accounts') a
    where (coalesce(a->>'role', '') = 'founder') is distinct from (a ? 'roster_default')
      or (coalesce(a->>'role', '') <> 'founder'
        and (a ? 'roster_default' or a ? 'roster_order' or a ? 'roster_state'))),
  'each account carries its four identity fields; only the Founder adds the three closed presentation fields');
select ok(position(current_setting('t.f') in atum.official_accounts(current_setting('t.o')::uuid)::text) = 0
    and position('FOUNDER0000' in atum.official_accounts(current_setting('t.o')::uuid)::text) = 0
    and position('people-0187' in atum.official_accounts(current_setting('t.o')::uuid)::text) = 0,
  'the answer carries no principal, MAS user or issuer');
select is(atum.official_accounts(current_setting('t.o2')::uuid), atum.official_accounts(current_setting('t.o')::uuid),
  'every signed-in person reads the same list');
select is(atum.alias_operator_assign('op:minh', 'founder', current_setting('t.f')::uuid, 0, 'the Founder account (O7)', true,
  '18700000-0000-4000-8000-000000000005')->>'state', 'assigned', 'the Founder gets the handle founder by 0154''s exception');
select is(atum.official_accounts(current_setting('t.o')::uuid)#>>'{accounts,0,handle}', 'founder',
  'the handle shows once it is assigned');
select is(atum.official_accounts(current_setting('t.o')::uuid)#>'{accounts,1,handle}', 'null'::jsonb,
  'and an account without one carries null');
select is(atum.alias_operator_quarantine('op:minh', 'founder', 1, 'handle test', '18700000-0000-4000-8000-000000000006')->>'state',
  'quarantined', 'a quarantined handle');
select is(atum.official_accounts(current_setting('t.o')::uuid)#>'{accounts,0,handle}', 'null'::jsonb,
  'is no longer shown: only an assigned handle is');
select is(atum.alias_operator_assign('op:minh', 'founder', current_setting('t.f')::uuid, 1, 'the Founder account (O7)', true,
  '18700000-0000-4000-8000-000000000007')->>'generation', '2', 'the handle is assigned again');

select is(atum.account_verification_set('op:minh', '@user-55555555555555555555555555555555:people.example', 'official', null,
  'an official account', '18700000-0000-4000-8000-000000000008')->>'tier', 'official', 'another official account, no role');
select is(jsonb_array_length(atum.official_accounts(current_setting('t.o')::uuid)->'accounts'), 3, 'is listed');
reset role;
update atum.principals set state = 'suspended' where id = current_setting('t.s')::uuid;
set local role service_role;
select ok(not (atum.official_accounts(current_setting('t.o')::uuid)->'accounts' @> '[{"user_id":"@user-55555555555555555555555555555555:people.example"}]'),
  'a suspended account disappears at once');
reset role;
update atum.principals set state = 'active' where id = current_setting('t.s')::uuid;
set local role service_role;
select ok(atum.official_accounts(current_setting('t.o')::uuid)->'accounts' @> '[{"user_id":"@user-55555555555555555555555555555555:people.example"}]',
  'and comes back when reinstated');
reset role;
update atum.principals set state = 'suspended' where id = current_setting('t.f')::uuid;
set local role service_role;
select is(atum.official_accounts(current_setting('t.o')::uuid)->'founder', 'null'::jsonb, 'a suspended Founder is not named');
select ok(not (atum.official_accounts(current_setting('t.o')::uuid)->'accounts' @> '[{"role":"founder"}]'), 'nor listed');
reset role;
update atum.principals set state = 'active' where id = current_setting('t.f')::uuid;
-- An identity that is no longer the person's takes their recorded Matrix ID with it (0177).
insert into atum.principals (id, kind) values ('18700000-0000-4000-8000-0000000000b9', 'human');
update atum.principal_identities set principal = '18700000-0000-4000-8000-0000000000b9' where principal = current_setting('t.v')::uuid;
set local role service_role;
select ok(not (atum.official_accounts(current_setting('t.o')::uuid)->'accounts' @> '[{"tier":"verified"}]'),
  'an account whose Matrix ID is no longer theirs is not listed');
reset role;
update atum.principal_identities set principal = current_setting('t.v')::uuid where principal = '18700000-0000-4000-8000-0000000000b9';
set local role service_role;

-- ── Clearing: the kill switch ──────────────────────────────────────────────────────────
select is(atum.account_verification_clear('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example', 'kill switch',
    '18700000-0000-4000-8000-000000000009'),
  jsonb_build_object('principal', current_setting('t.f'), 'tier', null, 'role', null, 'generation', 2),
  'clearing the Founder takes them off the list');
select is(atum.official_accounts(current_setting('t.o')::uuid)->'founder', 'null'::jsonb, 'the answer names no founder');
select ok(not (atum.official_accounts(current_setting('t.o')::uuid)->'accounts' @> '[{"user_id":"@user-ffffffffffffffffffffffffffffffff:people.example"}]'),
  'and no longer lists them');
select is(atum.account_verification_clear('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example', 'kill switch',
  '18700000-0000-4000-8000-000000000009')->>'replayed', 'true', 'a repeated clear replays');
select is(atum.account_verification_clear('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example', 'kill switch',
  '18700000-0000-4000-8000-000000000010')->>'generation', '2', 'clearing someone not listed changes nothing');
select is(atum.account_verification_set('op:minh', '@user-22222222222222222222222222222222:people.example', 'official', 'founder',
  'the role is free again', '18700000-0000-4000-8000-000000000011')->>'role', 'founder', 'with the role free, another account can hold it');
select throws_ok($$select atum.account_verification_set('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example',
  'official', 'founder', 'back', '18700000-0000-4000-8000-000000000012')$$, 'PT409', 'account_verification_role_taken',
  'and the first cannot take it back while it is held');
select is(atum.account_verification_clear('op:minh', '@user-22222222222222222222222222222222:people.example', 'moved back',
  '18700000-0000-4000-8000-000000000013')->>'generation', '2', 'the second Founder is cleared');
select is(atum.account_verification_set('op:minh', '@user-ffffffffffffffffffffffffffffffff:people.example', 'official', 'founder',
  'back', '18700000-0000-4000-8000-000000000014')->>'generation', '3', 'generations never go back, across a clear');
reset role;
update atum.principals set state = 'suspended' where id = current_setting('t.s')::uuid;
set local role service_role;
select is(atum.account_verification_clear('op:minh', '@user-55555555555555555555555555555555:people.example', 'suspended clear',
  '18700000-0000-4000-8000-000000000015')->>'tier', null, 'a suspended person can still be cleared');
select throws_ok($$select atum.account_verification_clear('op:minh', '@user-99999999999999999999999999999999:people.example',
  'nothing', '18700000-0000-4000-8000-000000000016')$$, '42501', 'account_verification_denied', 'an unknown Matrix ID clears nothing');
select throws_ok($$select atum.account_verification_clear('op:minh', 'not-a-matrix-id', 'nothing',
  '18700000-0000-4000-8000-000000000017')$$, '22023', 'account_verification_invalid', 'a malformed clear is refused');
reset role;
select is((select array_agg(action || ':' || coalesce(from_role, '-') || '>' || coalesce(to_role, '-') || '@' || generation order by id)
    from atum_private.account_verification_events where principal = current_setting('t.f')::uuid),
  array['set:->founder@1', 'set:founder>founder@1', 'clear:founder>-@2', 'clear:->-@2', 'set:->founder@3'],
  'the audit records every accepted request in order, changes and no-ops alike');
select set_config('t.events', (select count(*)::text from atum_private.account_verification_events), true);
set local role service_role;

-- ── The operator's dry run ─────────────────────────────────────────────────────────────
select is(atum.account_verification_plan('@user-ffffffffffffffffffffffffffffffff:people.example', '@Founder') - 'principal',
  '{"matrix_user":"@user-ffffffffffffffffffffffffffffffff:people.example","active":true,"tier":"official","role":"founder",
    "generation":3,"founder":"self","current_handle":"founder",
    "handle":{"handle":"founder","state":"assigned","generation":2,"holder":"self","reserved":true}}'::jsonb,
  'the plan shows the person, their tier and generation, the role holder and the handle''s state');
select is(atum.account_verification_plan('@user-22222222222222222222222222222222:people.example', 'fresh_handle') - 'principal'
    - 'matrix_user',
  '{"active":true,"tier":null,"role":null,"generation":2,"founder":"other","current_handle":null,
    "handle":{"handle":"fresh_handle","state":"none","generation":0,"holder":null,"reserved":false}}'::jsonb,
  'a cleared person keeps their generation; an unused handle is none at generation 0');
select is(atum.account_verification_plan('@user-99999999999999999999999999999999:people.example', null) - 'matrix_user',
  '{"principal":null,"active":false,"tier":null,"role":null,"generation":0,"founder":"other","current_handle":null,"handle":null}'::jsonb,
  'an unrecorded Matrix ID has no person');
select throws_ok($$select atum.account_verification_plan('@user-ffffffffffffffffffffffffffffffff:people.example', 'found-er')$$,
  '22023', 'account_verification_invalid', 'a handle outside the grammar is refused');
reset role;
select is((select count(*)::text from atum_private.account_verification_events), current_setting('t.events'),
  'the plan writes nothing');
set local role service_role;

-- ── The owner's read budget: 120 an hour ───────────────────────────────────────────────
select is((select count from atum.rate_limits where bucket = 'official-accounts-3600:' || current_setting('t.o2')), 1,
  'each read counts once against its owner');
reset role;
insert into atum.rate_limits (bucket, window_start, count)
  select 'official-accounts-3600:' || current_setting('t.r'),
    to_timestamp((floor(extract(epoch from clock_timestamp()) / 3600) + w) * 3600), 120 from generate_series(0, 1) w;
set local role service_role;
select throws_ok(format('select atum.official_accounts(%L)', current_setting('t.r')), 'PT429', 'official_accounts_rate_limited',
  'the 121st read in an hour is refused');
do $$
declare detail text;
begin
  perform atum.official_accounts(current_setting('t.r')::uuid);
  raise exception 'expected a refusal';
exception when sqlstate 'PT429' then
  get stacked diagnostics detail = pg_exception_detail;
  perform set_config('t.retry', detail, true);
end $$;
select ok(current_setting('t.retry') ~ '^[0-9]+$' and current_setting('t.retry')::integer between 1 and 3600,
  'with the seconds until the hour ends');
select is((select max(count) from atum.rate_limits where bucket = 'official-accounts-3600:' || current_setting('t.r')), 120,
  'a refused read is not counted');
select ok(atum.official_accounts(current_setting('t.o2')::uuid) ? 'accounts', 'another person is unaffected: the budget is per owner');
reset role;
update atum.principals set state = 'suspended' where id = current_setting('t.o2')::uuid;
set local role service_role;
select throws_ok(format('select atum.official_accounts(%L)', current_setting('t.o2')), '42501', 'account_verification_denied',
  'a suspended owner reads nothing');
select throws_ok($$select atum.official_accounts('18700000-0000-4000-8000-000000000099')$$, '42501', 'account_verification_denied',
  'nor does an unknown one');
select throws_ok($$select atum.official_accounts(null)$$, '22023', 'account_verification_invalid', 'a read always names its owner');

-- ── The bound: 64 rows, the Founder always among them ──────────────────────────────────
reset role;
do $$
declare
  i int;
  subject text;
  matrix_user text;
begin
  for i in 1..70 loop
    subject := 'BOUND' || lpad(i::text, 20, '0');
    matrix_user := '@user-' || lpad(to_hex(i), 32, '0') || ':bound.example';
    perform atum.matrix_human_user_record((atum.matrix_resolve_principal('https://bound-0187.example', subject)->>'principal')::uuid,
      'https://bound-0187.example', subject, matrix_user);
    perform atum.account_verification_set('op:bound', matrix_user, 'official', null, 'bound test', gen_random_uuid());
  end loop;
end $$;
set local role service_role;
select is(jsonb_array_length(atum.official_accounts(current_setting('t.o')::uuid)->'accounts'), 64, 'at most 64 accounts are listed');
select is(atum.official_accounts(current_setting('t.o')::uuid)#>>'{founder,user_id}',
  '@user-ffffffffffffffffffffffffffffffff:people.example', 'the Founder is named even when the list is cut');
select is((select count(*)::int from jsonb_array_elements(atum.official_accounts(current_setting('t.o')::uuid)->'accounts') a
    where a->>'role' = 'founder' and a->>'tier' = 'official'
      and a->>'user_id' = '@user-ffffffffffffffffffffffffffffffff:people.example'), 1, 'and listed exactly once');
select is((select array_agg(a->>'user_id' order by n) from jsonb_array_elements(atum.official_accounts(current_setting('t.o')::uuid)->'accounts')
    with ordinality x(a, n)),
  (select array_agg(a->>'user_id' order by a->>'tier', a->>'user_id' collate "C")
    from jsonb_array_elements(atum.official_accounts(current_setting('t.o')::uuid)->'accounts') a),
  'in tier then Matrix ID order');

-- ── The tables' own guards ─────────────────────────────────────────────────────────────
select throws_ok($$insert into atum_private.account_verifications (principal, tier, generation)
  values (current_setting('t.v')::uuid, 'official', 1)$$, '42501', null, 'the service writes only through the functions');
select throws_ok($$select * from atum_private.account_verification_events$$, '42501', null, 'and reads the audit only through them');
reset role;
select throws_ok($$update atum_private.account_verification_events set reason = 'rewritten'$$, '42501',
  'account_verification_history_is_permanent', 'the audit cannot be rewritten');
select throws_ok($$delete from atum_private.account_verification_events$$, '42501',
  'account_verification_history_is_permanent', 'nor deleted');
select throws_ok($$update atum_private.account_verifications set tier = 'verified' where role = 'founder'$$, '23514', null,
  'the Founder is official, whoever writes');
select throws_ok($$insert into atum_private.account_verifications (principal, tier, role, generation)
  values (current_setting('t.f2')::uuid, 'official', 'founder', 1)$$, '23505', null, 'and there is only one');

select * from finish();
rollback;
