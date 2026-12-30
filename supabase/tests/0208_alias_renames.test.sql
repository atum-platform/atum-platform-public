begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select * from no_plan(); -- the reserved-name vectors below scale with the list; finish() still fails on any not-ok

-- ── The boundary: the rename is service-only, its helpers private ─────────────────────
select ok(has_function_privilege('service_role', 'atum.alias_rename(uuid,uuid,text,text,uuid)', 'EXECUTE')
    and not has_function_privilege(r, 'atum.alias_rename(uuid,uuid,text,text,uuid)', 'EXECUTE'),
    'alias_rename is service-only, not for ' || r)
  from unnest(array['anon', 'authenticated', 'public']) r;
select ok(not has_function_privilege(r, f, 'EXECUTE'), f || ' is private from ' || r)
  from unnest(array['anon', 'authenticated', 'service_role', 'public']) r,
    unnest(array['atum_private.alias_open_to(atum_private.aliases,uuid)', 'atum_private.alias_check_for(text,text,uuid)',
      'atum_private.alias_hold_window()']) f;

-- ── The names 0007 and 0069 reserved are reserved handles too ─────────────────────────
set local role service_role;
create temporary table vectors (handle text, kind text, code text) on commit drop;
insert into vectors values
  ('moon', 'human', 'alias_reserved'), ('ben', 'human', 'alias_reserved'), ('andy', 'human', 'alias_reserved'),
  ('taylor', 'human', 'alias_reserved'), ('the_moon', 'human', 'alias_reserved'), ('andy_official', 'human', 'alias_reserved'),
  ('ben_bot', 'agent', 'alias_reserved'), ('taylor_bot', 'agent', 'alias_reserved'), ('troly', 'human', 'alias_reserved'),
  ('tro_ly_bot', 'agent', 'alias_reserved'), ('mods', 'human', 'alias_reserved'), ('helpdesk', 'human', 'alias_reserved'),
  ('abuse', 'human', 'alias_reserved'), ('roots', 'human', 'alias_reserved'), ('api_bot', 'agent', 'alias_reserved'),
  ('www', 'human', 'alias_reserved'),
  -- One word of a person's longer name stays free, as for assistant names (0192), and
  -- nothing is an open-ended substring ban.
  ('andy_nguyen', 'human', null), ('ben_tran', 'human', null), ('taylor_swift', 'human', null),
  ('moonlight', 'human', null), ('model', 'human', null), ('moon_garden_bot', 'agent', null);
select is(atum.alias_check(handle, kind)->>'code', code, format('%s as %s: %s', handle, kind, coalesce(code, 'free')))
  from vectors order by handle, kind;
reset role;

-- ── A person, their two agents, a second person and their agent, an app proxy ────────
select set_config('t.a', atum.matrix_resolve_principal('https://rename.example', 'person-a')->>'principal', true);
select set_config('t.b', atum.matrix_resolve_principal('https://rename.example', 'person-b')->>'principal', true);
select set_config('t.c', atum.matrix_resolve_principal('https://rename.example', 'person-c')->>'principal', true);
select set_config('t.a_agent', atum.matrix_assign_agent(current_setting('t.a')::uuid, 'https://rename.example',
  'mas-a', '@agent-aaaaaaaaaaaaaaaaaaaa:rename.example')::text, true);
select set_config('t.b_agent', atum.matrix_assign_agent(current_setting('t.b')::uuid, 'https://rename.example',
  'mas-b', '@agent-bbbbbbbbbbbbbbbbbbbb:rename.example')::text, true);
create temporary table second_agent on commit drop as select atum.matrix_agent_create_begin(current_setting('t.a')::uuid,
  '20800000-0000-4000-8000-0000000000a2', 'Second') r;
select set_config('t.a_agent2_assistant', (atum.matrix_agent_create_finish(current_setting('t.a')::uuid,
  '20800000-0000-4000-8000-0000000000a2', 'https://rename.example', 'mas-a2',
  '@' || (select r->>'username' from second_agent) || ':rename.example')->'agent'->>'id'), true);
select set_config('t.a_agent2', (select principal::text from atum.assistants
  where id = current_setting('t.a_agent2_assistant')::uuid), true);
insert into atum.principals (id, kind) values ('20800000-0000-4000-8000-00000000a990', 'app');
-- A usable app has a real registry binding; a bare principal is intentionally
-- not alias-eligible after 0424. Own the binding in this rolled-back fixture.
insert into atum.apps(id,slug,display_name,verification_tier)
 values('20800000-0000-4000-8000-00000000a990','rename-app-0208','Alias test app','official');
insert into atum_private.app_bots(app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,
 direct_profile,group_profile,disclosure_version,open_route,purchase_route,state)
 values('20800000-0000-4000-8000-00000000a990','rename-app-0208','20800000-0000-4000-8000-00000000a990','rename_app_bot','Alias test app','/test.png',repeat('a',64),
 'atum.turn-memory/1','atum.turn-room/1',1,'chat','chat','provisioning');


-- Renames wait for the policy like claims do.
select throws_ok($$select atum.alias_rename(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan', 'lan_two',
  '20800000-0000-4000-8000-000000000100')$$, '42501', 'alias_claims_closed', 'no rename before the policy is approved');
select lives_ok($$select atum.alias_policy_approve('owner:minh', 1)$$, 'the owner approves the policy');

set local role service_role;
select is(atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, 'lan_helpr_bot',
  '20800000-0000-4000-8000-000000000101')->>'generation', '1', 'a person claims a handle for their agent, with a typo');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, 'lan_helper_bot',
  '20800000-0000-4000-8000-000000000102')$$, 'PT409', 'alias_rename_unavailable', 'a claim never replaces a handle');

-- ── The rename ─────────────────────────────────────────────────────────────────────────
select is(atum.alias_rename(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, '@lan_helpr_bot',
  'Lan_Helper_Bot', '20800000-0000-4000-8000-000000000103') - 'principal',
  '{"handle":"lan_helper_bot","state":"assigned","generation":1,"previous":"lan_helpr_bot"}'::jsonb,
  'the person renames the agent''s handle, and is told the one it had');
select is(atum.alias_of(current_setting('t.a_agent')::uuid), '{"handle":"lan_helper_bot","generation":1}'::jsonb,
  'the agent answers to the new handle');
select is(atum.alias_rename(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, 'lan_helpr_bot',
  'lan_helper_bot', '20800000-0000-4000-8000-000000000103')->>'replayed', 'true', 'the same request replays');
select is(atum.alias_rename(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, 'lan_helpr_bot',
  'lan_helper_bot', '20800000-0000-4000-8000-000000000103')->>'previous', 'lan_helpr_bot', 'and names the old handle again');
select throws_ok($$select atum.alias_rename(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, 'lan_helpr_bot',
  'lan_other_bot', '20800000-0000-4000-8000-000000000103')$$, 'PT409', 'alias_request_conflict',
  'a request id cannot be reused for another name');
select throws_ok($$select atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a_agent2')::uuid, 'lan_helper_bot',
  '20800000-0000-4000-8000-000000000103')$$, 'PT409', 'alias_request_conflict', 'nor for a claim');
reset role;

-- The old handle is held for its owner, not released.
select is((select state || '|' || holder::text || '|' || (principal is null)::text from atum_private.aliases
  where handle = 'lan_helpr_bot'), 'held_unassigned|' || current_setting('t.a') || '|true', 'the old handle is held for the person');
select ok((select held_until between now() + interval '30 days' - interval '1 minute' and now() + interval '30 days'
  from atum_private.aliases where handle = 'lan_helpr_bot'), 'for 30 days');
select is(atum.alias_lookup('lan_helpr_bot'), '{"handle":"lan_helpr_bot","state":"unavailable"}'::jsonb,
  'nobody answers to the old handle');
select is(atum.alias_check('lan_helpr_bot', 'agent')->>'code', 'alias_unavailable', 'it is not free');
select is(atum.alias_directory_check(current_setting('t.b')::uuid, 'lan_helpr_bot', 'agent')->>'code', 'alias_unavailable',
  'not to someone else');
select is(atum.alias_directory_check(current_setting('t.a')::uuid, 'lan_helpr_bot', 'agent'),
  '{"handle":"lan_helpr_bot","available":true,"code":null}'::jsonb, 'but its holder is told it is theirs to take');
select throws_ok($$select atum.alias_claim(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'lan_helpr_bot',
  '20800000-0000-4000-8000-000000000104')$$, 'PT409', 'alias_unavailable', 'no one else can take it');
select is(atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a_agent2')::uuid, 'lan_helpr_bot',
  '20800000-0000-4000-8000-000000000105')->>'principal', current_setting('t.a_agent2'),
  'the person can give it to another of their agents');
select is((select held_until from atum_private.aliases where handle = 'lan_helpr_bot'), null, 'which ends the hold');

-- ── One voluntary rename per principal per rolling 30 days ────────────────────────────
create function pg_temp.rename_wait(p_owner uuid, p_target uuid, p_from text, p_handle text, p_request uuid)
returns bigint language plpgsql as $$
declare d text;
begin
  perform atum.alias_rename(p_owner, p_target, p_from, p_handle, p_request);
  return 0;
exception when sqlstate 'PT429' then
  get stacked diagnostics d = pg_exception_detail;
  return d::bigint;
end $$;
select throws_ok($$select atum.alias_rename(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, 'lan_helper_bot',
  'lan_aide_bot', '20800000-0000-4000-8000-000000000106')$$, 'PT429', 'alias_rename_too_soon', 'a second rename waits');
select ok(pg_temp.rename_wait(current_setting('t.a')::uuid, current_setting('t.a_agent')::uuid, 'lan_helper_bot',
  'lan_aide_bot', '20800000-0000-4000-8000-000000000107') between 2591000 and 2592000, 'and is told it waits 30 days');
select is(atum.alias_of(current_setting('t.a_agent')::uuid)->>'handle', 'lan_helper_bot', 'a refused rename changes nothing');

-- The window is rolling: a rename 29 days ago waits a day; one 30 days ago does not.
select set_config('t.lan', (atum.alias_claim(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan',
  '20800000-0000-4000-8000-000000000108')->>'generation'), true);
insert into atum_private.alias_events (handle, action, from_state, to_state, generation, principal, actor_principal,
    request, policy_version, created_at)
  values ('lan', 'rename', 'available', 'assigned', 1, current_setting('t.a')::uuid, current_setting('t.a')::uuid,
    '20800000-0000-4000-8000-0000000001f1', 1, now() - interval '29 days');
select ok(pg_temp.rename_wait(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan', 'lan_nguyen',
  '20800000-0000-4000-8000-000000000109') between 86000 and 86400, 'a rename 29 days ago waits one more day');
insert into atum_private.alias_events (handle, action, from_state, to_state, generation, principal, actor_principal,
    request, policy_version, created_at)
  values ('lan', 'rename', 'available', 'assigned', 1, current_setting('t.c')::uuid, current_setting('t.c')::uuid,
    '20800000-0000-4000-8000-0000000001f2', 1, now() - interval '1 day');
select ok(pg_temp.rename_wait(current_setting('t.a')::uuid, current_setting('t.a')::uuid, 'lan', 'lan_nguyen',
  '20800000-0000-4000-8000-000000000110') between 86000 and 86400, 'counted on the principal, never on someone else');

-- ── What a rename refuses ──────────────────────────────────────────────────────────────
set local role service_role;
select is(atum.alias_claim(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'bee_bot',
  '20800000-0000-4000-8000-000000000201')->>'generation', '1', 'the second person names their agent');
select is(atum.alias_claim(current_setting('t.b')::uuid, current_setting('t.b')::uuid, 'bee',
  '20800000-0000-4000-8000-000000000214')->>'generation', '1', 'and themselves');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'bee_bot',
  'lan_helper_bot', '20800000-0000-4000-8000-000000000202')$$, 'PT409', 'alias_unavailable',
  'not someone else''s handle');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'bee_bot',
  'lan', '20800000-0000-4000-8000-000000000203')$$, '22023', 'alias_bot_suffix_required',
  'an agent never takes a person''s kind of name');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b')::uuid, 'bee',
  'bee_bot', '20800000-0000-4000-8000-000000000204')$$, '22023', 'alias_bot_suffix_reserved',
  'nor a person an agent''s');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'bee_bot',
  'ben_bot', '20800000-0000-4000-8000-000000000205')$$, 'PT409', 'alias_reserved', 'nor a reserved name');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'bee_bot',
  'bee_bot', '20800000-0000-4000-8000-000000000206')$$, '22023', 'alias_rename_same', 'nor the same name');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'bea_bot',
  'bee_two_bot', '20800000-0000-4000-8000-000000000207')$$, 'PT409', 'alias_rename_conflict',
  'nor a handle other than the one the person was shown');
select throws_ok($$select atum.alias_rename(current_setting('t.c')::uuid, current_setting('t.c')::uuid, 'cee',
  'cee_nguyen', '20800000-0000-4000-8000-000000000208')$$, 'PT409', 'alias_rename_conflict',
  'and a principal with no handle claims one first');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.a_agent')::uuid, 'lan_helper_bot',
  'bee_three_bot', '20800000-0000-4000-8000-000000000209')$$, '42501', 'alias_denied', 'not someone else''s agent');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.a')::uuid, 'lan',
  'bee_four', '20800000-0000-4000-8000-000000000210')$$, '42501', 'alias_denied', 'not someone else');
select throws_ok($$select atum.alias_rename(current_setting('t.a')::uuid, '20800000-0000-4000-8000-00000000a990', 'moon_bot',
  'moon_two_bot', '20800000-0000-4000-8000-000000000211')$$, '42501', 'alias_denied', 'app proxies are renamed by an operator');
select throws_ok($$select atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'bee_bot',
  'bee-bot', '20800000-0000-4000-8000-000000000212')$$, '22023', 'alias_invalid', 'no silent mapping of a hyphen');
select is(atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b_agent')::uuid, 'bee_bot', 'bea_bot',
  '20800000-0000-4000-8000-000000000213')->>'handle', 'bea_bot', 'after every refusal, a good rename still goes through');
reset role;

-- ── An ended hold frees the name to anyone ─────────────────────────────────────────────
update atum_private.aliases set held_until = now() - interval '1 second' where handle = 'bee_bot';
select is(atum.alias_check('bee_bot', 'agent'), '{"handle":"bee_bot","available":true,"code":null}'::jsonb,
  'after 30 days the old handle is free');
select set_config('t.c_agent', atum.matrix_assign_agent(current_setting('t.c')::uuid, 'https://rename.example',
  'mas-c', '@agent-cccccccccccccccccccc:rename.example')::text, true);
select is(atum.alias_claim(current_setting('t.c')::uuid, current_setting('t.c_agent')::uuid, 'bee_bot',
  '20800000-0000-4000-8000-000000000302')->>'generation', '2', 'someone else takes it, one generation on');
select is((select holder from atum_private.alias_events where handle = 'bee_bot' and action = 'claim'
  and actor_principal = current_setting('t.c')::uuid), current_setting('t.b')::uuid, 'the claim records whose hold it was');

-- Support's operations are unchanged, on renamed handles too.
select is(atum.alias_operator_quarantine('op:minh', 'lan_helper_bot', 1, 'impersonation report',
  '20800000-0000-4000-8000-000000000304')->>'state', 'quarantined', 'support still repossesses a renamed handle');
select is(atum.alias_of(current_setting('t.a_agent')::uuid), null, 'and the agent has none');
select is(atum.alias_rename(current_setting('t.b')::uuid, current_setting('t.b')::uuid, 'bee', 'bee_nguyen',
  '20800000-0000-4000-8000-000000000305')->>'previous', 'bee', 'a person renames themselves');
select is(atum.alias_operator_release('op:minh', 'bee', 1, 'reviewed early release', '20800000-0000-4000-8000-000000000306')
  ->>'state', 'available', 'an operator can release a held old handle early');
select is((select held_until from atum_private.aliases where handle = 'bee'), null, 'which ends its window');

-- ── The audit: every change to a name is one event on that name ───────────────────────
select is((select array_agg(action || ':' || to_state || ':' || generation order by id) from atum_private.alias_events
  where handle = 'lan_helpr_bot'),
  array['claim:assigned:1', 'rename:held_unassigned:1', 'claim:assigned:2'], 'the old handle''s history');
select is((select array_agg(action || ':' || to_state || ':' || generation order by id) from atum_private.alias_events
  where handle = 'lan_helper_bot'),
  array['rename:assigned:1', 'quarantine:quarantined:1'], 'the new handle''s history');
select is((select previous_principal from atum_private.alias_events where handle = 'lan_helpr_bot' and action = 'rename'),
  current_setting('t.a_agent')::uuid, 'the old name records who left it');
select is((select count(*)::int from atum_private.alias_events
  where request = md5('alias-rename-release:20800000-0000-4000-8000-000000000103')::uuid),
  1, 'under a request derived from the person''s');

-- ── Invariants ─────────────────────────────────────────────────────────────────────────
select is((select count(*)::int from atum_private.aliases a join atum.principals p on p.id = a.principal
  where a.state = 'assigned' and (p.kind in ('agent', 'app')) <> (a.handle ~ '_bot$')), 0,
  'bots and people never share a kind of name');
select is((select count(*)::int from atum_private.aliases where held_until is not null and state <> 'held_unassigned'), 0,
  'only a held name has a window');
select throws_ok($$update atum_private.alias_events set reason = 'x' where action = 'rename'$$, '42501',
  'alias_history_is_permanent', 'rename events are append-only too');

select * from finish();
rollback;
