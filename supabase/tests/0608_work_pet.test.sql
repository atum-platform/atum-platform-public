-- REQ-PETS-TO-WORK-01 Slice P1: owner-level Work pet selection, read-through
-- inheritance, revision-fenced CAS writes, shared visit ledger, catalog, and
-- client-trust ACL invariants.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(91);

-- 1. Constraint validated, security definer, pinned search_path, and strict service-only ACLs
select ok(
  (select convalidated from pg_constraint
    where conrelid = 'atum_private.account_preferences'::regclass
      and conname = 'account_preferences_matrix_scope'),
  'account_preferences_matrix_scope constraint is validated');

select ok(prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'],
  'definer search_path is pinned for ' || proname)
  from pg_proc where oid in (
    'atum_private.matrix_work_pet_access(uuid,jsonb,jsonb)'::regprocedure,
    'atum_private.matrix_work_pet_visit_bind_primary()'::regprocedure,
    'atum.matrix_work_pet_read(uuid,jsonb)'::regprocedure,
    'atum.matrix_work_pet_write(uuid,bigint,jsonb,jsonb)'::regprocedure,
    'atum.matrix_work_pet_visit_start(uuid)'::regprocedure,
    'atum.matrix_work_pet_catalog(uuid,jsonb)'::regprocedure
  );

select ok(
  has_function_privilege('service_role', f, 'EXECUTE')
  and not has_function_privilege('public', f, 'EXECUTE')
  and not has_function_privilege('anon', f, 'EXECUTE')
  and not has_function_privilege('authenticated', f, 'EXECUTE')
  and not has_function_privilege('ledger_service', f, 'EXECUTE'),
  f || ' is strictly service_role-only')
  from unnest(array[
    'atum.matrix_work_pet_read(uuid,jsonb)',
    'atum.matrix_work_pet_write(uuid,bigint,jsonb,jsonb)',
    'atum.matrix_work_pet_visit_start(uuid)',
    'atum.matrix_work_pet_catalog(uuid,jsonb)'
  ]) f;

select ok(
  not has_function_privilege(r, 'atum_private.matrix_work_pet_access(uuid,jsonb,jsonb)', 'EXECUTE')
  and not has_function_privilege(r, 'atum_private.matrix_work_pet_visit_bind_primary()', 'EXECUTE'),
  r || ' cannot invoke private 0608 Work pet helpers')
  from unnest(array['public','anon','authenticated','service_role','ledger_service']) r;

-- 2. Fresh owner with no preferences and no primary assistant: read returns null and writes nothing
select set_config('t.empty', atum.matrix_resolve_principal('https://work-pet-0608.example', 'empty')->>'principal', true);
select set_config('t.owner', atum.matrix_resolve_principal('https://work-pet-0608.example', 'owner')->>'principal', true);
select set_config('t.other', atum.matrix_resolve_principal('https://work-pet-0608.example', 'other')->>'principal', true);
select set_config('t.hidden_owner', atum.matrix_resolve_principal('https://work-pet-0608.example', 'hidden')->>'principal', true);

select is(
  atum.matrix_work_pet_read(current_setting('t.empty')::uuid, '[]'::jsonb) - 'serverTime',
  jsonb_build_object(
    'owner', current_setting('t.empty'),
    'revision', 0,
    'pet', null,
    'provenance', null,
    'access', null,
    'visitEndsAt', null
  ),
  'owner with no preferences and no assistant gets null pet and revision 0');
select is((select count(*) from atum_private.account_preferences where owner_principal = current_setting('t.empty')::uuid),
  0::bigint, 'read-through never creates an account_preferences row');
select is((select count(*) from atum_private.matrix_pet_visits where owner = current_setting('t.empty')::uuid),
  0::bigint, 'read-through never creates a visit ledger row');

-- 3. Owner with NO primary assistant can start a Work visit, use Gigi during visit, and expire cleanly
select ok(
  (atum.matrix_work_pet_visit_start(current_setting('t.empty')::uuid)->>'endsAt') is not null,
  'owner without an assistant can start a 7-day Work Gigi visit');
select is(
  (atum.matrix_work_pet_catalog(current_setting('t.empty')::uuid, '[]'::jsonb)->'visit'->>'state'),
  'visiting', 'Work catalog reports visiting state for owner-level visit');
select is(
  (atum.matrix_work_pet_catalog(current_setting('t.empty')::uuid, '[]'::jsonb)->'items'->0->>'access'),
  'visiting', 'Work catalog marks Gigi visiting during active owner-level visit');
select ok(
  not (atum.matrix_work_pet_catalog(current_setting('t.empty')::uuid, '[]'::jsonb) ? 'agent'),
  'Work catalog is owner-level and carries no agent field');
select is(
  (atum.matrix_work_pet_write(current_setting('t.empty')::uuid, 0,
    '{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}'::jsonb, '[]'::jsonb)->>'access'),
  'visiting', 'Work write accepts Gigi during an active owner-level visit');
update atum_private.matrix_pet_visits
  set started_at = now() - interval '8 days', ends_at = now() - interval '1 day'
  where owner = current_setting('t.empty')::uuid;
select is(
  (atum.matrix_work_pet_read(current_setting('t.empty')::uuid, '[]'::jsonb)->'pet'),
  'null'::jsonb, 'expired Work visit hides unowned Gigi on read');
select is(
  (atum.matrix_work_pet_catalog(current_setting('t.empty')::uuid, '[]'::jsonb)->'visit'->>'state'),
  'expired', 'Work catalog reports expired state after 7 days');
select ok(
  (atum.matrix_work_pet_visit_start(current_setting('t.empty')::uuid)->>'endsAt')::timestamptz < now(),
  'Work visit start cannot restart an already-expired visit');

-- 4. Read-through inheritance from active primary assistant (zero write)
set local role service_role;
select set_config('t.agent', atum.matrix_assign_agent(current_setting('t.owner')::uuid,
  'https://work-pet-0608.example', 'mas-owner', '@owner:work-pet-0608.example')::text, true);
select set_config('t.hidden_agent', atum.matrix_assign_agent(current_setting('t.hidden_owner')::uuid,
  'https://work-pet-0608.example', 'mas-hidden', '@hidden:work-pet-0608.example')::text, true);
reset role;
select set_config('t.assistant', (select id::text from atum.assistants where principal = current_setting('t.agent')::uuid), true);
select set_config('t.hidden_assistant', (select id::text from atum.assistants where principal = current_setting('t.hidden_agent')::uuid), true);

-- Seeded Gigi before visit start is not fabricated as owned
select is(
  (atum.matrix_work_pet_read(current_setting('t.owner')::uuid, '[]'::jsonb)->'pet'),
  'null'::jsonb, 'seeded primary Gigi without visit or proof is not exposed as owned');

-- Start visit on Work (shares the primary assistant visit row) -> inherited Gigi becomes visible
select ok(
  (atum.matrix_work_pet_visit_start(current_setting('t.owner')::uuid)->>'endsAt') is not null,
  'Work visit start activates the existing per-owner visit row');
select is(
  (atum.matrix_work_pet_read(current_setting('t.owner')::uuid, '[]'::jsonb)->>'provenance'),
  'inherited', 'Work read inherits seeded Gigi from primary assistant during visit');
select is(
  (atum.matrix_work_pet_read(current_setting('t.owner')::uuid, '[]'::jsonb)->>'access'),
  'visiting', 'inherited Gigi reports visiting access');
select ok(
  not (select snapshot ? 'work' from atum_private.account_preferences where owner_principal = current_setting('t.owner')::uuid),
  'inherited read writes nothing to snapshot.work');

-- Explicit owned Cookie on primary assistant + roaming=false -> read-through inherits Cookie & scale
update atum_private.account_preferences
  set snapshot = snapshot || jsonb_build_object('app', jsonb_build_object('pet_roaming', false))
  where owner_principal = current_setting('t.owner')::uuid;
select is(
  (atum.matrix_pet_write(current_setting('t.owner')::uuid, current_setting('t.assistant')::uuid, 1,
    '{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1.25}'::jsonb,
    '[{"itemId":"pet/cookie","petId":"cookie","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb)->>'revision'),
  '2', 'primary assistant selects owned Cookie at revision 2');
select set_config('t.before_agent_read',
  (atum.matrix_pet_read(current_setting('t.owner')::uuid, current_setting('t.assistant')::uuid,
    '[{"itemId":"pet/cookie","petId":"cookie","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb) - 'serverTime')::text,
  true);
select is(
  atum.matrix_work_pet_read(current_setting('t.owner')::uuid,
    '[{"itemId":"pet/cookie","petId":"cookie","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb) - 'serverTime',
  jsonb_build_object(
    'owner', current_setting('t.owner'),
    'revision', 2,
    'pet', '{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1.25}'::jsonb,
    'provenance', 'inherited',
    'access', 'owned',
    'visitEndsAt', null
  ),
  'Work read inherits primary assistant pet, scale, and revision with provenance=inherited');
select is((select revision from atum_private.account_preferences where owner_principal = current_setting('t.owner')::uuid),
  2::bigint, 'inherited Work read leaves revision unchanged');
select ok(not (select snapshot ? 'work' from atum_private.account_preferences where owner_principal = current_setting('t.owner')::uuid),
  'inherited Work read leaves snapshot.work absent');

-- Hidden/cleared primary assistant pet is inherited as hidden (not reset to null/default Gigi)
select is(
  (atum.matrix_pet_write(current_setting('t.hidden_owner')::uuid, current_setting('t.hidden_assistant')::uuid, 1,
    '{"ref":null,"enabled":false,"scale":1}'::jsonb, '[]'::jsonb)->>'revision'),
  '2', 'hidden_owner hides primary assistant pet');
select is(
  atum.matrix_work_pet_read(current_setting('t.hidden_owner')::uuid, '[]'::jsonb) - 'serverTime',
  jsonb_build_object(
    'owner', current_setting('t.hidden_owner'),
    'revision', 2,
    'pet', '{"ref":null,"enabled":false,"scale":1}'::jsonb,
    'provenance', 'inherited',
    'access', null,
    'visitEndsAt', null
  ),
  'hidden primary assistant pet is inherited as hidden rather than falling back to default Gigi');

-- 5. Explicit Work write preserves primary assistant pet & app.pet_roaming byte-identically
select is(
  atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 2,
    '{"ref":{"kind":"bundled","slug":"mochi"},"enabled":true,"scale":1.5}'::jsonb,
    '[{"itemId":"pet/mochi","petId":"mochi","sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]'::jsonb) - 'serverTime',
  jsonb_build_object(
    'owner', current_setting('t.owner'),
    'revision', 3,
    'pet', '{"ref":{"kind":"bundled","slug":"mochi"},"enabled":true,"scale":1.5}'::jsonb,
    'provenance', 'explicit',
    'access', 'owned',
    'visitEndsAt', null
  ),
  'explicit Work write stores snapshot.work.pet at revision 3 with provenance=explicit');
select is(
  (select snapshot->'assistants'->current_setting('t.agent')->'pet'
    from atum_private.account_preferences where owner_principal = current_setting('t.owner')::uuid),
  '{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1.25}'::jsonb,
  'primary assistant pet in snapshot.assistants is byte-identical after Work write');
select is(
  (select pet_provenance->>current_setting('t.agent')
    from atum_private.account_preferences where owner_principal = current_setting('t.owner')::uuid),
  'explicit', 'primary assistant provenance is preserved after Work write');
select is(
  (atum.matrix_pet_read(current_setting('t.owner')::uuid, current_setting('t.assistant')::uuid,
    '[{"itemId":"pet/cookie","petId":"cookie","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb) - 'serverTime' - 'revision'),
  (current_setting('t.before_agent_read')::jsonb - 'revision'),
  'legacy /agents/{id}/pet response shape and pet stay unchanged after Work write');
select is(
  atum.matrix_pet_roaming_read(current_setting('t.owner')::uuid)->'petRoaming',
  'false'::jsonb, 'Work write preserves app.pet_roaming');

-- Same-revision identical explicit write is a no-op; stale revision conflicts
select is(
  (atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 3,
    '{"ref":{"kind":"bundled","slug":"mochi"},"enabled":true,"scale":1.5}'::jsonb,
    '[{"itemId":"pet/mochi","petId":"mochi","sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]'::jsonb)->>'revision'),
  '3', 'same-revision identical explicit Work write does not churn revision');
select throws_ok($$select atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 2,
  '{"ref":{"kind":"bundled","slug":"mochi"},"enabled":true,"scale":1.5}'::jsonb,
  '[{"itemId":"pet/mochi","petId":"mochi","sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]'::jsonb)$$,
  'PT409', 'revision_conflict', 'even identical stale Work write fails with PT409');

-- Cross-surface CAS: assistant pet write increments revision and preserves snapshot.work.pet
select is(
  (atum.matrix_pet_write(current_setting('t.owner')::uuid, current_setting('t.assistant')::uuid, 3,
    '{"ref":null,"enabled":false,"scale":1}'::jsonb, '[]'::jsonb)->>'revision'),
  '4', 'legacy assistant write shares the owner revision');
select is(
  (select snapshot->'work'->'pet' from atum_private.account_preferences where owner_principal = current_setting('t.owner')::uuid),
  '{"ref":{"kind":"bundled","slug":"mochi"},"enabled":true,"scale":1.5}'::jsonb,
  'legacy assistant write preserves snapshot.work.pet');
select throws_ok($$select atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 3,
  '{"ref":null,"enabled":false,"scale":1}'::jsonb, '[]'::jsonb)$$,
  'PT409', 'revision_conflict', 'stale Work write after assistant write fails with PT409');

-- 6. Owned personal hatched pet works on Work; copied proof by another owner fails PT409
select set_config('t.personal_pet', '06080000-0000-4000-8000-000000000001', true);
select set_config('t.personal_sha', repeat('c', 64), true);
select lives_ok($$select atum.matrix_pet_stage(current_setting('t.owner')::uuid, current_setting('t.personal_pet')::uuid,
  current_setting('t.personal_sha'), 64, 'Workling', 'hatched for work')$$,
  'owner stages a personal pet');
select lives_ok($$select atum.matrix_pet_content(current_setting('t.owner')::uuid, current_setting('t.personal_sha'), '[]'::jsonb, true)$$,
  'owner confirms personal pet blob');
select is(
  (atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 4,
    jsonb_build_object('ref', jsonb_build_object('kind', 'personal', 'pet_id', current_setting('t.personal_pet')), 'enabled', true, 'scale', 1.1),
    jsonb_build_array(jsonb_build_object('petId', current_setting('t.personal_pet'), 'requestId', current_setting('t.personal_pet'), 'sha256', current_setting('t.personal_sha'))))->>'revision'),
  '5', 'owner can select confirmed owned personal pet for Work');
select throws_ok($$select atum.matrix_work_pet_write(current_setting('t.other')::uuid, 0,
  jsonb_build_object('ref', jsonb_build_object('kind', 'personal', 'pet_id', current_setting('t.personal_pet')), 'enabled', true, 'scale', 1),
  jsonb_build_array(jsonb_build_object('petId', current_setting('t.personal_pet'), 'requestId', current_setting('t.personal_pet'), 'sha256', current_setting('t.personal_sha'))))$$,
  'PT409', 'pet_not_owned', 'another owner cannot select a personal pet with a copied proof');

-- 7. Unowned bundled / personal / catalog / petdex / nonexistent refs -> PT409
select throws_ok(format($$select atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 5, %L::jsonb, '[]'::jsonb)$$, pet),
  'PT409', 'pet_not_owned', 'unowned reference refused with PT409: ' || pet)
  from unnest(array[
    '{"ref":{"kind":"bundled","slug":"bailey"},"enabled":true,"scale":1}',
    '{"ref":{"kind":"personal","pet_id":"06080000-0000-4000-8000-000000000099"},"enabled":true,"scale":1}',
    '{"ref":{"kind":"catalog","item_id":"paid-pet"},"enabled":true,"scale":1}',
    '{"ref":{"kind":"petdex","slug":"remote-pet"},"enabled":true,"scale":1}',
    '{"ref":{"kind":"bundled","slug":"nonexistent"},"enabled":true,"scale":1}'
  ]) pet;

-- 8. Malformed pet payloads & constraint enforcement
select throws_ok(format($$select atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 5, %L::jsonb, '[]'::jsonb)$$, pet),
  'P0001', 'matrix_invalid', 'malformed Work pet rejected: ' || pet)
  from unnest(array[
    'null',
    '{}',
    '{"ref":null,"enabled":"yes","scale":1}',
    '{"ref":null,"enabled":true,"scale":0}',
    '{"ref":null,"enabled":true,"scale":4}',
    '{"ref":null,"enabled":true,"scale":1,"provenance":"explicit"}'
  ]) pet;

select throws_ok($$select atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 9223372036854775807,
  '{"ref":null,"enabled":false,"scale":1}'::jsonb, '[]'::jsonb)$$,
  'P0001', 'matrix_invalid', 'unsafe bigint revision rejected');
select throws_ok($$select atum.matrix_work_pet_read(current_setting('t.owner')::uuid, '{}'::jsonb)$$,
  'P0001', 'matrix_invalid', 'non-array p_assets rejected on Work read');
select throws_ok($$insert into atum_private.account_preferences(owner_principal, revision, snapshot)
  values(current_setting('t.other')::uuid, 1, '{"schema_version":1,"work":{}}')$$,
  '23514', null, 'empty work object rejected by check constraint');
select throws_ok($$insert into atum_private.account_preferences(owner_principal, revision, snapshot)
  values(current_setting('t.other')::uuid, 1, '{"schema_version":1,"work":{"pet":{"ref":null,"enabled":false,"scale":1},"extra":1}}')$$,
  '23514', null, 'extra key in work object rejected by check constraint');
select throws_ok($$insert into atum_private.account_preferences(owner_principal, revision, snapshot)
  values(current_setting('t.other')::uuid, 1, '{"schema_version":1,"app":{"appearance_mode":"dark"},"work":{"pet":{"ref":null,"enabled":false,"scale":1}}}')$$,
  '23514', null, 'unrelated app key still rejected by account_preferences_matrix_scope');

-- 9. Foreign owner isolation, suspended owner denial, and direct authenticated denial
select is(
  (atum.matrix_work_pet_read(current_setting('t.other')::uuid, '[]'::jsonb)->'pet'),
  'null'::jsonb, 'foreign owner cannot see another owner''s Work or primary assistant pet');
update atum.principals set state = 'suspended' where id = current_setting('t.owner')::uuid;
select throws_ok($$select atum.matrix_work_pet_read(current_setting('t.owner')::uuid, '[]'::jsonb)$$,
  '42501', 'matrix_forbidden', 'suspended owner denied on Work pet read');
select throws_ok($$select atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 5,
  '{"ref":null,"enabled":false,"scale":1}'::jsonb, '[]'::jsonb)$$,
  '42501', 'matrix_forbidden', 'suspended owner denied on Work pet write');
update atum.principals set state = 'active' where id = current_setting('t.owner')::uuid;
select throws_ok($$select atum.matrix_work_pet_read('06080000-0000-4000-8000-00000000dead'::uuid, '[]'::jsonb)$$,
  '42501', 'matrix_forbidden', 'unknown principal denied on Work pet read');

set local role authenticated;
select throws_ok($$select atum.matrix_work_pet_read(current_setting('t.owner')::uuid, '[]'::jsonb)$$,
  '42501', 'permission denied for function matrix_work_pet_read', 'authenticated cannot execute matrix_work_pet_read');
select throws_ok($$select atum.matrix_work_pet_write(current_setting('t.owner')::uuid, 5,
  '{"ref":null,"enabled":false,"scale":1}'::jsonb, '[]'::jsonb)$$,
  '42501', 'permission denied for function matrix_work_pet_write', 'authenticated cannot execute matrix_work_pet_write');
reset role;

-- 10. Work-first visit -> create primary assistant -> legacy /agents/{id}/pet* clients keep visiting access
--     with original dates preserved, while non-primary assistants remain unscoped (0171 invariant).
select set_config('t.wf_owner', atum.matrix_resolve_principal('https://work-pet-0608.example', 'work-first')->>'principal', true);
select ok(
  (atum.matrix_work_pet_visit_start(current_setting('t.wf_owner')::uuid)->>'endsAt') is not null,
  'Work-first owner starts a visit before creating any assistant');
update atum_private.matrix_pet_visits
  set started_at = now() - interval '2 days', ends_at = now() + interval '5 days'
  where owner = current_setting('t.wf_owner')::uuid;
select set_config('t.wf_started', (select started_at::text from atum_private.matrix_pet_visits where owner = current_setting('t.wf_owner')::uuid), true);
select set_config('t.wf_ends', (select ends_at::text from atum_private.matrix_pet_visits where owner = current_setting('t.wf_owner')::uuid), true);

set local role service_role;
select set_config('t.wf_agent', atum.matrix_assign_agent(current_setting('t.wf_owner')::uuid,
  'https://work-pet-0608.example', 'mas-wf', '@wf:work-pet-0608.example')::text, true);
reset role;
select set_config('t.wf_assistant', (select id::text from atum.assistants where principal = current_setting('t.wf_agent')::uuid), true);

select is(
  (select assistant from atum_private.matrix_pet_visits where owner = current_setting('t.wf_owner')::uuid),
  current_setting('t.wf_agent')::uuid,
  'creating primary assistant binds existing Work-first visit row to primary assistant');
select is(
  (select started_at from atum_private.matrix_pet_visits where owner = current_setting('t.wf_owner')::uuid),
  current_setting('t.wf_started')::timestamptz,
  'primary assistant creation preserves original Work-first visit started_at');
select is(
  (select ends_at from atum_private.matrix_pet_visits where owner = current_setting('t.wf_owner')::uuid),
  current_setting('t.wf_ends')::timestamptz,
  'primary assistant creation preserves original Work-first visit ends_at');
select is(
  (atum.matrix_pet_read(current_setting('t.wf_owner')::uuid, current_setting('t.wf_assistant')::uuid, '[]'::jsonb)->>'access'),
  'visiting', 'legacy matrix_pet_read sees visiting access after Work-first visit');
select is(
  (atum.matrix_pet_read(current_setting('t.wf_owner')::uuid, current_setting('t.wf_assistant')::uuid, '[]'::jsonb)->'pet'->'ref'->>'slug'),
  'gigi', 'legacy matrix_pet_read sees Gigi after Work-first visit');
select is(
  (atum.matrix_pet_read(current_setting('t.wf_owner')::uuid, current_setting('t.wf_assistant')::uuid, '[]'::jsonb)->>'visitEndsAt')::timestamptz,
  current_setting('t.wf_ends')::timestamptz,
  'legacy matrix_pet_read returns original Work-first visitEndsAt');
select is(
  (atum.matrix_pet_catalog(current_setting('t.wf_owner')::uuid, current_setting('t.wf_assistant')::uuid, '[]'::jsonb)->'visit'->>'state'),
  'visiting', 'legacy matrix_pet_catalog reports visiting after Work-first visit');
select is(
  (atum.matrix_pet_catalog(current_setting('t.wf_owner')::uuid, current_setting('t.wf_assistant')::uuid, '[]'::jsonb)->'items'->0->>'access'),
  'visiting', 'legacy matrix_pet_catalog marks Gigi visiting after Work-first visit');
select is(
  (atum.matrix_pet_visit_start(current_setting('t.wf_owner')::uuid, current_setting('t.wf_assistant')::uuid)->>'startedAt')::timestamptz,
  current_setting('t.wf_started')::timestamptz,
  'legacy matrix_pet_visit_start preserves original Work-first startedAt');
select is(
  (atum.matrix_pet_visit_start(current_setting('t.wf_owner')::uuid, current_setting('t.wf_assistant')::uuid)->>'endsAt')::timestamptz,
  current_setting('t.wf_ends')::timestamptz,
  'legacy matrix_pet_visit_start preserves original Work-first endsAt');

set local role service_role;
create temporary table wf_extra_agent on commit drop as select atum.matrix_agent_create_begin(current_setting('t.wf_owner')::uuid,
  '06080000-0000-4000-8000-0000000000a2', 'Secondary Helper') r;
select set_config('t.wf_extra', (atum.matrix_agent_create_finish(current_setting('t.wf_owner')::uuid,
  '06080000-0000-4000-8000-0000000000a2', 'https://work-pet-0608.example', 'mas-wf-extra',
  '@' || (select r->>'username' from wf_extra_agent) || ':work-pet-0608.example')->'agent'->>'id'), true);
reset role;
select is(
  (atum.matrix_pet_read(current_setting('t.wf_owner')::uuid, current_setting('t.wf_extra')::uuid, '[]'::jsonb)->'access'),
  'null'::jsonb, 'secondary assistant does not gain Gigi visit access from Work-first visit');
select is(
  (atum.matrix_pet_catalog(current_setting('t.wf_owner')::uuid, current_setting('t.wf_extra')::uuid, '[]'::jsonb)->'items'->0->>'access'),
  'available', 'secondary assistant catalog keeps Gigi available rather than visiting');
select is(
  (atum.matrix_pet_catalog(current_setting('t.wf_owner')::uuid, current_setting('t.wf_extra')::uuid, '[]'::jsonb)->'visit'->>'state'),
  'none', 'secondary assistant catalog keeps visit state none');

-- 11. Gift owner visit start stays null (no spurious visit when Gigi is already gifted)
update atum_private.matrix_pet_visits set gift_slugs = array['gigi'], started_at = null, ends_at = null
  where owner = current_setting('t.owner')::uuid;
select is(
  atum.matrix_work_pet_visit_start(current_setting('t.owner')::uuid) - 'serverTime',
  jsonb_build_object('startedAt', null, 'endsAt', null),
  'gifted Gigi owner does not start a timed visit');
select is(
  (atum.matrix_work_pet_catalog(current_setting('t.owner')::uuid, '[]'::jsonb)->'visit'->>'state'),
  'owned', 'Work catalog reports owned visit state for gifted Gigi');

-- Rejected operations left owner revision at 5
select is((select revision from atum_private.account_preferences where owner_principal = current_setting('t.owner')::uuid),
  5::bigint, 'rejected writes leave owner revision unchanged');

select * from finish();
rollback;
