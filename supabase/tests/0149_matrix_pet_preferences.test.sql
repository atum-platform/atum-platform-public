begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(47);

select ok((select relrowsecurity from pg_class where oid='atum_private.account_preferences'::regclass),'preference ledger retains RLS');
select ok(not has_table_privilege(r,'atum_private.account_preferences','SELECT,INSERT,UPDATE,DELETE'),r||' has no direct preference access')
  from unnest(array['anon','authenticated','service_role']) r;
select ok(has_function_privilege('service_role',f,'EXECUTE') and not has_function_privilege('anon',f,'EXECUTE')
  and not has_function_privilege('authenticated',f,'EXECUTE') and not has_function_privilege('public',f,'EXECUTE'),f||' is service-only')
  from unnest(array['atum.matrix_read_agent_pet(uuid,uuid)','atum.matrix_write_agent_pet(uuid,uuid,bigint,jsonb)']) f;
select ok(prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'],'definer search path is pinned for '||proname)
  from pg_proc where oid in ('atum.matrix_read_agent_pet(uuid,uuid)'::regprocedure,
    'atum.matrix_write_agent_pet(uuid,uuid,bigint,jsonb)'::regprocedure,'atum_private.matrix_seed_default_pet()'::regprocedure);

select set_config('test.owner',atum.matrix_resolve_principal('https://pets.example','owner')->>'principal',true);
select set_config('test.other',atum.matrix_resolve_principal('https://pets.example','other')->>'principal',true);
select set_config('test.other_issuer',atum.matrix_resolve_principal('https://other-pets.example','owner')->>'principal',true);
set local role service_role;
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://pets.example','mas-pet','@pet:pets.example')::text,true);
reset role;
select set_config('test.assistant',(select id::text from atum.assistants where principal=current_setting('test.agent')::uuid),true);
select is((select count(*) from auth.users where id=current_setting('test.owner')::uuid),0::bigint,'Matrix preference has no shadow auth user');
select is((atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid)->>'agent'),
  current_setting('test.agent'),'preference belongs to the stable agent principal');
-- 0171 hides the seeded Gigi until the first native appearance starts its
-- server-side visit. Retain this test's original seed/provenance invariants
-- against the private preference row; 0171 exercises timed public visibility.
select is((select snapshot->'assistants'->current_setting('test.agent')->'pet'
  from atum_private.account_preferences where owner_principal=current_setting('test.owner')::uuid),
  '{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}'::jsonb,'new main agent receives the Gigi creation seed');
select is((select pet_provenance->>current_setting('test.agent')
  from atum_private.account_preferences where owner_principal=current_setting('test.owner')::uuid),
  'default','creation provenance is server-owned');

set local role service_role;
select lives_ok($$select atum.matrix_assign_agent(current_setting('test.owner')::uuid,'https://pets.example','mas-pet','@pet:pets.example')$$,'repeated enrollment is safe');
select is((atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid)->>'revision'),'1','enrollment and reads never reseed');
select throws_ok($$select atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,1,
  '{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}')$$,'42501','pet_not_owned','legacy pet RPC cannot grant the launch visit as ownership');
select is((atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,1,
  '{"ref":null,"enabled":false,"scale":1}')->>'revision'),'2','explicit clear of the default is a real revision');
select is((atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid)->>'provenance'),'explicit','client selection changes provenance');
select is((atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,2,
  '{"ref":null,"enabled":false,"scale":1}')->>'revision'),'2','current explicit no-op does not churn revisions');
select throws_ok($$select atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,1,
  '{"ref":null,"enabled":false,"scale":1}')$$,'PT409','revision_conflict','even identical stale writes must refresh');
select is((atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid)->>'revision'),'2','clear/off persists without an unchecked bundle grant');
select lives_ok($$select atum.matrix_assign_agent(current_setting('test.owner')::uuid,'https://pets.example','mas-pet','@pet:pets.example')$$,'re-enrollment after off succeeds');
select is((atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid)->'pet'),
  '{"ref":null,"enabled":false,"scale":1}'::jsonb,'off survives re-enrollment');

create temporary table extra_pet_agent on commit drop as select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '14900000-0000-4000-8000-000000000001','Pet Tester') r;
select set_config('test.extra',(atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '14900000-0000-4000-8000-000000000001','https://pets.example','mas-extra',
  '@'||(select r->>'username' from extra_pet_agent)||':pets.example')->'agent'->>'id'),true);
select is((atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.extra')::uuid)->'pet'),'null'::jsonb,'additional/imported agent has no fabricated pet');
select is((atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.extra')::uuid)->'provenance'),'null'::jsonb,'absent choice has no provenance');
select is((atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.extra')::uuid,2,
  '{"ref":null,"enabled":false,"scale":1.2}')->>'revision'),'3','additional agent shares the owner revision');
select is((atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid)->'pet'),
  '{"ref":null,"enabled":false,"scale":1}'::jsonb,'another agent edit preserves the main agent off choice');
select throws_ok($$select atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,2,
  '{"ref":null,"enabled":false,"scale":1}')$$,'PT409','revision_conflict','cross-agent stale edit cannot hide a concurrent edit');

select throws_ok(format($$select atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,3,%L::jsonb)$$,pet),
  '42501','pet_not_owned','unverified references have no content authority: '||pet)
  from unnest(array['{"ref":{"kind":"personal","pet_id":"14900000-0000-4000-8000-000000000009"},"enabled":true,"scale":1}',
  '{"ref":{"kind":"catalog","item_id":"paid-pet"},"enabled":true,"scale":1}',
  '{"ref":{"kind":"petdex","slug":"remote-pet"},"enabled":true,"scale":1}',
  '{"ref":{"kind":"bundled","slug":"nonexistent"},"enabled":true,"scale":1}']) pet;
select throws_ok(format($$select atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,3,%L::jsonb)$$,pet),
  'P0001','matrix_invalid','malformed setting rejected: '||pet)
  from unnest(array['null','{}','{"ref":null,"enabled":"yes","scale":1}','{"ref":null,"enabled":true,"scale":0}',
    '{"ref":null,"enabled":true,"scale":4}','{"ref":null,"enabled":true,"scale":1,"provenance":"default"}']) pet;
select throws_ok($$select atum.matrix_write_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,9223372036854775807,
  '{"ref":null,"enabled":true,"scale":1}')$$,'P0001','matrix_invalid','unsafe bigint revision rejected without overflow');
select throws_ok(format($$select atum.matrix_read_agent_pet(%L::uuid,current_setting('test.assistant')::uuid)$$,o),
  'P0001','matrix_not_found','foreign owner cannot read pet') from unnest(array[current_setting('test.other'),current_setting('test.other_issuer')]) o;
select throws_ok($$select atum.matrix_write_agent_pet(current_setting('test.other')::uuid,current_setting('test.assistant')::uuid,3,
  '{"ref":null,"enabled":true,"scale":1}')$$,'P0001','matrix_not_found','foreign owner cannot overwrite pet');
reset role;

update atum.principals set state='suspended' where id=current_setting('test.owner')::uuid;
select throws_ok($$select atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid)$$,
  'P0001','matrix_denied','suspended owner denied');
update atum.principals set state='active' where id=current_setting('test.owner')::uuid;
update atum.principals set state='suspended' where id=current_setting('test.agent')::uuid;
select throws_ok($$select atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid)$$,
  'P0001','matrix_denied','suspended agent denied');
update atum.principals set state='active' where id=current_setting('test.agent')::uuid;
update atum.assistants set status='retired' where id=current_setting('test.extra')::uuid;
select throws_ok($$select atum.matrix_read_agent_pet(current_setting('test.owner')::uuid,current_setting('test.extra')::uuid)$$,
  'P0001','matrix_not_found','retired agent denied');
select is(atum.desktop_read_account_preferences(current_setting('test.owner')::uuid)->'snapshot','{"schema_version":1}'::jsonb,'legacy route cannot read Matrix preference by principal');
select is((select revision from atum_private.account_preferences where owner_principal=current_setting('test.owner')::uuid),3::bigint,'rejected reads/writes leave state unchanged');
select * from finish();
rollback;
