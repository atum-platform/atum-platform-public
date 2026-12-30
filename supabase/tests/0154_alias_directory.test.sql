begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select * from no_plan(); -- per-function checks below scale with the alias_* functions; finish() still fails on any not-ok

-- ── The boundary: private tables, service-only functions ───────────────────────────────
select ok((select relrowsecurity from pg_class where oid = t::regclass), t || ' keeps RLS')
  from unnest(array['atum_private.aliases', 'atum_private.alias_events', 'atum_private.alias_policy_versions',
    'atum_private.alias_reserved_roots', 'atum_private.alias_policy_exceptions']) t;
select ok(not has_table_privilege(r, t, 'SELECT,INSERT,UPDATE,DELETE'), r || ' has no direct access to ' || t)
  from unnest(array['anon', 'authenticated', 'service_role']) r,
    unnest(array['atum_private.aliases', 'atum_private.alias_events', 'atum_private.alias_policy_exceptions',
      'atum_private.alias_policy_versions', 'atum_private.alias_reserved_roots']) t;
select ok(has_function_privilege('service_role', f, 'EXECUTE') and not has_function_privilege('anon', f, 'EXECUTE')
    and not has_function_privilege('authenticated', f, 'EXECUTE') and not has_function_privilege('public', f, 'EXECUTE'),
    f || ' is service-only')
  from unnest(array['atum.alias_check(text,text)', 'atum.alias_lookup(text)', 'atum.alias_of(uuid)',
    'atum.alias_claim(uuid,uuid,text,uuid)', 'atum.alias_operator_reserve(text,text,text,uuid)',
    'atum.alias_operator_hold(text,text,uuid,text,uuid)',
    'atum.alias_operator_assign(text,text,uuid,bigint,text,boolean,uuid)',
    'atum.alias_operator_quarantine(text,text,bigint,text,uuid)',
    'atum.alias_operator_release(text,text,bigint,text,uuid)', 'atum.alias_policy_approve(text,int)']) f;
select ok(prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'], 'definer search path is pinned for ' || proname)
  from pg_proc where pronamespace = 'atum'::regnamespace and proname like 'alias\_%';
select ok(not has_function_privilege('service_role', p.oid, 'EXECUTE'), p.oid::regprocedure::text || ' is private')
  from pg_proc p where pronamespace = 'atum_private'::regnamespace and proname like 'alias\_%';

-- ── The naming policy (G4-18e) ─────────────────────────────────────────────────────────
select is((select count(*)::int from atum_private.alias_reserved_roots where policy_version = 1 and category = 'religious'),
  12, 'twelve religious roots in v1');
select is((select count(*)::int from atum_private.alias_reserved_roots where policy_version = 1 and category = 'official_office'),
  8, 'eight official-office roots in v1');
select ok((select bool_and(root ~ '^[a-z][a-z0-9]{2,31}$') from atum_private.alias_reserved_roots), 'every root is a bare name');
select is((select approved_at from atum_private.alias_policy_versions where version = 1), null,
  'policy v1 awaits the owner''s approval');
select is((select array_agg(handle order by handle) from atum_private.aliases where state = 'reserved' and generation = 0),
  array['analyst_bot', 'spiritual_bot', 'therapist_bot'], 'the owner''s three bot names are held from the start');
select is((select count(*)::int from atum_private.alias_events where actor_operator = 'migration:0154'), 3,
  'and each hold is audited');

set local role service_role;
create temporary table vectors (handle text, kind text, code text) on commit drop;
insert into vectors values
  -- The grammar: lowercase ASCII, a letter first, 3 to 32; nothing is silently mapped.
  ('mi', 'human', 'alias_invalid'), (repeat('a', 33), 'human', 'alias_invalid'), ('1abc', 'human', 'alias_invalid'),
  ('abc-def', 'human', 'alias_invalid'), ('abc.def', 'human', 'alias_invalid'), ('mình', 'human', 'alias_invalid'),
  ('', 'human', 'alias_invalid'), (null, 'human', 'alias_invalid'), ('minh', 'robot', 'alias_invalid'),
  -- Internal Matrix usernames can never be aliases.
  ('user-' || repeat('a', 32), 'human', 'alias_invalid'), ('agent-' || repeat('0', 20), 'agent', 'alias_invalid'),
  -- Bots end in _bot; people never do.
  ('lan_bot', 'human', 'alias_bot_suffix_reserved'), ('lan', 'agent', 'alias_bot_suffix_required'),
  ('moon', 'app', 'alias_bot_suffix_required'),
  -- Root families, with bounded affixes, numbers, plurals and underscores.
  ('atum', 'human', 'alias_reserved'), ('atum_official', 'human', 'alias_reserved'),
  ('official_atum', 'human', 'alias_reserved'), ('the_atum', 'human', 'alias_reserved'),
  ('atum2026', 'human', 'alias_reserved'), ('atum_vn', 'human', 'alias_reserved'),
  ('atum_official_vn', 'human', 'alias_reserved'), ('atums', 'human', 'alias_reserved'),
  ('admins', 'human', 'alias_reserved'), ('support_team', 'human', 'alias_reserved'),
  ('founder', 'human', 'alias_reserved'), ('ho_chi_minh', 'human', 'alias_reserved'),
  ('hanoi_hq', 'human', 'alias_reserved'), ('prime_minister', 'human', 'alias_reserved'),
  ('christianity_bot', 'agent', 'alias_reserved'), ('chirstianity_bot', 'agent', 'alias_reserved'),
  ('buddhism_bot', 'agent', 'alias_reserved'), ('atum_bot', 'agent', 'alias_reserved'),
  ('police', 'human', 'alias_reserved'), ('trump', 'human', 'alias_reserved'),
  -- No open-ended substring bans: personal names and ordinary words stay free.
  ('christian', 'human', null), ('christian_bot', 'agent', null), ('islamabad', 'human', null),
  ('trumpet', 'human', null), ('teamwork', 'human', null), ('image', 'human', null), ('helpful', 'human', null),
  ('hanoian', 'human', null), ('minh_nguyen', 'human', null), ('lan', 'human', null),
  ('spiritual_guide_bot', 'agent', null), ('analyst', 'human', null),
  -- The exact owner holds are taken; their families are not.
  ('analyst_bot', 'agent', 'alias_unavailable'), ('therapist_bot', 'agent', 'alias_unavailable');
select is(atum.alias_check(handle, kind)->>'code', code, format('%s as %s: %s', coalesce(handle, 'null'), kind,
    coalesce(code, 'free'))) from vectors order by handle nulls first, kind;
select is(atum.alias_check('@Minh', 'human')->>'handle', 'minh', 'a leading @ and capitals fold to the handle');

-- ── People, agents, an app proxy ───────────────────────────────────────────────────────
-- From here the test runs as the tables' owner, to read the private rows it checks. The
-- functions are definers either way, and their grants are asserted above.
reset role;
select set_config('t.a', atum.matrix_resolve_principal('https://alias.example', 'person-a')->>'principal', true);
select set_config('t.b', atum.matrix_resolve_principal('https://alias.example', 'person-b')->>'principal', true);
select set_config('t.c', atum.matrix_resolve_principal('https://alias.example', 'person-c')->>'principal', true);
select set_config('t.a_agent', atum.matrix_assign_agent(current_setting('t.a')::uuid, 'https://alias.example',
  'mas-a', '@agent-aaaaaaaaaaaaaaaaaaaa:alias.example')::text, true);
select set_config('t.b_agent', atum.matrix_assign_agent(current_setting('t.b')::uuid, 'https://alias.example',
  'mas-b', '@agent-bbbbbbbbbbbbbbbbbbbb:alias.example')::text, true);
create temporary table second_agent on commit drop as select atum.matrix_agent_create_begin(current_setting('t.a')::uuid,
  '15400000-0000-4000-8000-0000000000a2', 'Second') r;
select set_config('t.a_agent2_assistant', (atum.matrix_agent_create_finish(current_setting('t.a')::uuid,
  '15400000-0000-4000-8000-0000000000a2', 'https://alias.example', 'mas-a2',
  '@' || (select r->>'username' from second_agent) || ':alias.example')->'agent'->>'id'), true);
select set_config('t.a_agent2', (select principal::text from atum.assistants
  where id = current_setting('t.a_agent2_assistant')::uuid), true);
insert into atum.principals (id, kind) values ('15400000-0000-4000-8000-00000000a990', 'app');
-- A usable app has a real registry binding; a bare principal is intentionally
-- not alias-eligible after 0424. Own the binding in this rolled-back fixture.
insert into atum.apps(id,slug,display_name,verification_tier)
 values('15400000-0000-4000-8000-00000000a990','alias-app-0154','Alias test app','official');
insert into atum_private.app_bots(app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,
 direct_profile,group_profile,disclosure_version,open_route,purchase_route,state)
 values('15400000-0000-4000-8000-00000000a990','alias-app-0154','15400000-0000-4000-8000-00000000a990','support_bot','Alias test app','/test.png',repeat('a',64),
 'atum.turn-memory/1','atum.turn-room/1',1,'chat','chat','provisioning');

select set_config('t.roots', (select count(*)::text from atum_private.alias_reserved_roots where policy_version = 1), true);

-- ── Claims wait for the owner's approval of the policy ─────────────────────────────────
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan',
  '15400000-0000-4000-8000-000000000101')$$, '42501', 'alias_claims_closed', 'no claim before the policy is approved');
select throws_ok($$select atum.alias_policy_approve('migration:0154', 1)$$, '22023', 'alias_invalid',
  'the migration identity cannot be borrowed');
select is(atum.alias_policy_approve('owner:minh', 1)->>'roots', current_setting('t.roots'),
  'approval reports the policy it approves');
select is(atum.alias_policy_approve('someone-else', 1)->>'approvedBy', 'owner:minh', 'approval is recorded once');

-- ── A person's own claims ──────────────────────────────────────────────────────────────
set local role service_role;
select is(atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'Lan',
  '15400000-0000-4000-8000-000000000101') - 'principal',
  '{"handle":"lan","state":"assigned","generation":1}'::jsonb, 'a person claims a handle for themselves (as the service)');
reset role;
select is(atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan',
  '15400000-0000-4000-8000-000000000101')->>'replayed', 'true', 'the same request replays');
select is((select count(*)::int from atum_private.alias_events where handle = 'lan'), 1, 'a replay writes nothing');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan_two',
  '15400000-0000-4000-8000-000000000101')$$, 'PT409', 'alias_request_conflict', 'a request id cannot be reused for another name');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan_two',
  '15400000-0000-4000-8000-000000000102')$$, 'PT409', 'alias_rename_unavailable', 'one primary handle per principal');
select throws_ok($$select atum.alias_claim(current_setting('t.b')::uuid, current_setting('t.b')::uuid, 'LAN',
  '15400000-0000-4000-8000-000000000103')$$, 'PT409', 'alias_unavailable', 'a held name cannot be claimed again');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'atum_team',
  '15400000-0000-4000-8000-000000000104')$$, 'PT409', 'alias_reserved', 'a root family is refused');
select is(atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, 'lan_helper_bot',
  '15400000-0000-4000-8000-000000000105')->>'principal', current_setting('t.a_agent'), 'a person names their own agent');
select throws_ok($$select atum.alias_claim(current_setting('t.b')::uuid, current_setting('t.a_agent2')::uuid, 'bee_bot',
  '15400000-0000-4000-8000-000000000106')$$, '42501', 'alias_denied', 'not someone else''s agent');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.b')::uuid, 'thing',
  '15400000-0000-4000-8000-000000000107')$$, '42501', 'alias_denied', 'not someone else');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, '15400000-0000-4000-8000-00000000a990', 'moon_bot',
  '15400000-0000-4000-8000-000000000108')$$, '42501', 'alias_denied', 'app proxies are named by an operator');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a_agent2')::uuid, 'second',
  '15400000-0000-4000-8000-000000000109')$$, '22023', 'alias_bot_suffix_required', 'an agent''s handle ends in _bot');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'bad-name',
  '15400000-0000-4000-8000-000000000110')$$, '22023', 'alias_invalid', 'no silent mapping of a hyphen');
select throws_ok($$insert into atum_private.aliases (handle, state, principal, generation, policy_version)
  values ('second_primary', 'assigned', current_setting('t.a')::uuid, 1, 1)$$, '23505', null,
  'the index backs one primary handle per principal');

-- ── Lookup: today's holder, never private records ─────────────────────────────────────
select is(atum.alias_lookup('@LAN') - 'principal',
  '{"handle":"lan","state":"assigned","kind":"human","generation":1,"matrixUser":null}'::jsonb, 'a person resolves');
select is(atum.alias_lookup('lan')->>'principal', current_setting('t.a'), 'to their stable principal');
select is(atum.alias_lookup('lan_helper_bot')->>'matrixUser', '@agent-aaaaaaaaaaaaaaaaaaaa:alias.example',
  'an agent resolves to its Matrix ID');
select is((select array_agg(k order by k) from jsonb_object_keys(atum.alias_lookup('lan')) k),
  array['generation', 'handle', 'kind', 'matrixUser', 'principal', 'state'], 'lookup carries no reason or holder');
select is(atum.alias_lookup('therapist_bot'), '{"handle":"therapist_bot","state":"unavailable"}'::jsonb,
  'a held name is just unavailable');
select is(atum.alias_lookup('atum_vn'), '{"handle":"atum_vn","state":"unavailable"}'::jsonb, 'so is a root family');
select is(atum.alias_lookup('nobody_here'), '{"handle":"nobody_here","state":"available"}'::jsonb, 'a free name');
select is(atum.alias_lookup('no-such'), '{"handle":null,"state":"invalid"}'::jsonb, 'an invalid name');
select is(atum.alias_of(current_setting('t.a')::uuid), '{"handle":"lan","generation":1}'::jsonb, 'a principal''s handle');

update atum.principals set state = 'suspended' where id = current_setting('t.a')::uuid;
select is(atum.alias_lookup('lan')->>'state', 'unavailable', 'a suspended person does not resolve');
select is(atum.alias_lookup('lan_helper_bot')->>'state', 'unavailable', 'nor does their agent');
select is((select state from atum_private.aliases where handle = 'lan'), 'assigned', 'and the handle is kept, not released');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a_agent2')::uuid, 'second_bot',
  '15400000-0000-4000-8000-000000000111')$$, '42501', 'alias_denied', 'a suspended person claims nothing');
update atum.principals set state = 'active' where id = current_setting('t.a')::uuid;
select is(atum.alias_lookup('lan')->>'state', 'assigned', 'reinstated, the person resolves again');

-- ── Operator holds: the owner's bots (G4-18f binds them) ──────────────────────────────
select throws_ok($$select atum.alias_operator_hold('migration:0154', 'spiritual_bot', current_setting('t.a')::uuid, 'bot',
  '15400000-0000-4000-8000-000000000201')$$, '22023', 'alias_invalid', 'operators name themselves');
select throws_ok($$select atum.alias_operator_hold('op:minh', 'spiritual_bot', current_setting('t.a')::uuid, '',
  '15400000-0000-4000-8000-000000000201')$$, '22023', 'alias_invalid', 'and give a reason');
select is(atum.alias_operator_hold('op:minh', 'spiritual_bot', current_setting('t.a')::uuid, 'the owner''s bot',
  '15400000-0000-4000-8000-000000000201')->>'state', 'held_unassigned', 'a reserved name is held for its owner');
select throws_ok($$select atum.alias_claim(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'spiritual_bot',
  '15400000-0000-4000-8000-000000000202')$$, 'PT409', 'alias_unavailable', 'no one else can take a held name');
select is(atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a_agent2')::uuid, 'spiritual_bot',
  '15400000-0000-4000-8000-000000000203') - 'principal',
  '{"handle":"spiritual_bot","state":"assigned","generation":1}'::jsonb, 'the holder gives it to one of their agents');
select is((select holder from atum_private.alias_events where handle = 'spiritual_bot' and action = 'claim'),
  current_setting('t.a')::uuid, 'the claim records whose hold it was');
select is((select holder from atum_private.aliases where handle = 'spiritual_bot'), null, 'the hold ends with the claim');
select is(atum.alias_operator_reserve('op:minh', 'atum_news_desk', 'future channel', '15400000-0000-4000-8000-000000000204')
  ->>'state', 'reserved', 'an operator reserves a name without an account');
select throws_ok($$select atum.alias_claim(current_setting('t.b')::uuid, current_setting('t.b')::uuid, 'atum_news_desk',
  '15400000-0000-4000-8000-000000000205')$$, 'PT409', 'alias_unavailable', 'a reserved name is not claimable');

-- ── A retired agent keeps its handle, resolves as unavailable, gets no new one ─────────
select lives_ok(format($$select atum.matrix_agent_retire(%L::uuid, %L::uuid)$$, current_setting('t.a'),
  current_setting('t.a_agent2_assistant')), 'the second agent retires');
select is(atum.alias_lookup('spiritual_bot')->>'state', 'unavailable', 'a retired agent does not resolve');
select is((select state from atum_private.aliases where handle = 'spiritual_bot'), 'assigned', 'its handle is kept');

-- ── Repossession, reassignment and rollback advance the generation ────────────────────
select throws_ok($$select atum.alias_operator_quarantine('op:minh', 'lan', 7, 'impersonation report',
  '15400000-0000-4000-8000-000000000301')$$, 'PT409', 'alias_generation_conflict', 'a stale generation is refused');
select is(atum.alias_operator_quarantine('op:minh', 'lan', 1, 'impersonation report',
  '15400000-0000-4000-8000-000000000301')->>'state', 'quarantined', 'repossessed into quarantine');
select is(atum.alias_of(current_setting('t.a')::uuid), null, 'the old holder has no handle');
select is(atum.alias_lookup('lan'), '{"handle":"lan","state":"unavailable"}'::jsonb, 'a quarantined name is unavailable');
select is((select state from atum.principals where id = current_setting('t.a')::uuid), 'active',
  'withdrawing a handle leaves the account alone');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan',
  '15400000-0000-4000-8000-000000000302')$$, 'PT409', 'alias_unavailable', 'the old holder cannot reclaim it');
select is(atum.alias_operator_assign('op:minh', 'lan', current_setting('t.b')::uuid, 1, 'reviewed reassignment', false,
  '15400000-0000-4000-8000-000000000303')->>'generation', '2', 'reassignment is generation 2');
select is(atum.alias_lookup('lan')->>'principal', current_setting('t.b'), 'and resolves to the new holder');
select is(atum.alias_operator_assign('op:minh', 'lan', current_setting('t.b')::uuid, 1, 'reviewed reassignment', false,
  '15400000-0000-4000-8000-000000000303')->>'replayed', 'true', 'an operator request replays');
select throws_ok($$select atum.alias_operator_assign('op:minh', 'lan', current_setting('t.c')::uuid, 2, 'again', false,
  '15400000-0000-4000-8000-000000000304')$$, 'PT409', 'alias_unavailable', 'an assigned name is quarantined before it moves');
select is(atum.alias_operator_quarantine('op:minh', 'lan', 2, 'mistaken reassignment',
  '15400000-0000-4000-8000-000000000305')->>'state', 'quarantined', 'repossessed again');
select is(atum.alias_operator_assign('op:minh', 'lan', current_setting('t.a')::uuid, 2, 'rollback to the first holder',
  false, '15400000-0000-4000-8000-000000000306')->>'generation', '3', 'a rollback is generation 3, never 1 again');
select is(atum.alias_operator_quarantine('op:minh', 'lan', 3, 'person left', '15400000-0000-4000-8000-000000000307')
  ->>'state', 'quarantined', 'repossessed a third time');
select throws_ok($$select atum.alias_operator_release('op:minh', 'lan', 2, 'free it', '15400000-0000-4000-8000-000000000308')$$,
  'PT409', 'alias_generation_conflict', 'release compares the generation');
select is(atum.alias_operator_release('op:minh', 'lan', 3, 'free it', '15400000-0000-4000-8000-000000000308'),
  '{"handle":"lan","state":"available","principal":null,"generation":3}'::jsonb, 'released, with its generation kept');
select is(atum.alias_claim(current_setting('t.c')::uuid, current_setting('t.c')::uuid, 'lan',
  '15400000-0000-4000-8000-000000000309')->>'generation', '4', 'the next holder is generation 4');
select is((select array_agg(action || ':' || generation order by id) from atum_private.alias_events where handle = 'lan'),
  array['claim:1', 'quarantine:1', 'assign:2', 'quarantine:2', 'assign:3', 'quarantine:3', 'release:3', 'claim:4'],
  'every change to the name is one audit event');
select is((select array_agg(coalesce(actor_principal::text, actor_operator) order by id) from atum_private.alias_events
  where handle = 'lan' and action in ('claim', 'assign')),
  array[current_setting('t.a'), 'op:minh', 'op:minh', current_setting('t.c')], 'each names who acted');

-- ── Official names: exact, audited exceptions; the _bot rule has none ──────────────────
select throws_ok($$select atum.alias_operator_assign('op:minh', 'founder', current_setting('t.b')::uuid, 0,
  'the Founder account', false, '15400000-0000-4000-8000-000000000401')$$, 'PT409', 'alias_reserved',
  'a root family needs an exception');
select throws_ok($$select atum.alias_operator_assign('op:minh', 'bee_ordinary', current_setting('t.b_agent')::uuid, 0,
  'no', true, '15400000-0000-4000-8000-000000000402')$$, '22023', 'alias_bot_suffix_required', 'no exception to _bot');
select set_config('t.founder', atum.matrix_resolve_principal('https://alias.example', 'founder-account')->>'principal', true);
select throws_ok($$select atum.alias_operator_assign('op:minh', 'founder_friend', current_setting('t.founder')::uuid, 0,
  'no root here', true, '15400000-0000-4000-8000-000000000403')$$, '22023', 'alias_exception_unneeded',
  'no blanket exceptions');
select is(atum.alias_operator_assign('op:minh', 'founder', current_setting('t.founder')::uuid, 0, 'the Founder account (O7)',
  true, '15400000-0000-4000-8000-000000000404')->>'generation', '1', 'the Founder gets founder by exception');
select is((select root || '|' || operator || '|' || policy_version || '|' || purpose from atum_private.alias_policy_exceptions
  where handle = 'founder'), 'founder|op:minh|1|the Founder account (O7)', 'the exception names root, operator and version');
-- Support is a reserved service root: its bound app is named by operator exception.
select is(atum.alias_operator_assign('op:minh', 'support_bot', '15400000-0000-4000-8000-00000000a990', 0, 'the fixture support app',
  true, '15400000-0000-4000-8000-000000000405')->>'state', 'assigned', 'an operator names an app proxy');
select throws_ok($$select atum.alias_operator_assign('op:minh', 'second_bot', current_setting('t.a_agent2')::uuid, 0,
  'retired', false, '15400000-0000-4000-8000-000000000406')$$, '42501', 'alias_denied', 'a retired agent gets no new name');

-- ── History is permanent ───────────────────────────────────────────────────────────────
select throws_ok($$delete from atum_private.aliases where handle = 'lan'$$, '42501', 'alias_history_is_permanent',
  'a tombstone cannot be deleted');
select throws_ok($$update atum_private.aliases set generation = 1 where handle = 'lan'$$, '42501',
  'alias_history_is_permanent', 'a generation never goes back');
select throws_ok($$update atum_private.alias_events set reason = 'x' where handle = 'lan'$$, '42501',
  'alias_history_is_permanent', 'the audit is append-only');
select throws_ok($$delete from atum_private.alias_events where handle = 'lan'$$, '42501', 'alias_history_is_permanent',
  'audit rows are never removed');
select throws_ok($$delete from atum_private.alias_policy_exceptions$$, '42501', 'alias_history_is_permanent',
  'exceptions are never removed');
select is((select count(*)::int from atum_private.aliases where handle like '%-%'), 0, 'no alias has an internal-ID shape');

select * from finish();
rollback;
