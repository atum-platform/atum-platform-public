begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(31);

select ok((select relrowsecurity from pg_class where oid='atum_private.matrix_pet_visits'::regclass),
  'pet visits retain RLS');
select ok(not has_table_privilege('service_role','atum_private.matrix_pet_visits','SELECT,INSERT,UPDATE,DELETE'),
  'service code has no direct visit-ledger access');
select ok(not has_table_privilege('authenticated','atum_private.matrix_pet_draft_rounds','SELECT,INSERT,UPDATE,DELETE'),
  'untrusted callers have no draft-ledger access');
select ok(has_function_privilege('service_role','atum.matrix_pet_catalog(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_pet_catalog(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_pet_catalog(uuid,uuid,jsonb)','EXECUTE'),
  'pet catalog is service-only');
select ok((select pg_get_functiondef('atum_private.matrix_pet_owner(uuid)'::regprocedure)
  like '%principal_identities%' and pg_get_functiondef('atum_private.matrix_pet_owner(uuid)'::regprocedure) ilike '%for share of p%'),
  'private pet owner check share-locks the active principal identity');

select set_config('test.pet_owner',atum.matrix_resolve_principal('https://pets-0171.example','owner')->>'principal',true);
select set_config('test.pet_other',atum.matrix_resolve_principal('https://pets-0171.example','other')->>'principal',true);
set local role service_role;
select set_config('test.pet_agent',atum.matrix_assign_agent(current_setting('test.pet_owner')::uuid,
  'https://pets-0171.example','mas-owner','@owner:pets-0171.example')::text,true);
select set_config('test.pet_other_agent',atum.matrix_assign_agent(current_setting('test.pet_other')::uuid,
  'https://pets-0171.example','mas-other','@other:pets-0171.example')::text,true);
reset role;
select set_config('test.pet_assistant',(select id::text from atum.assistants where principal=current_setting('test.pet_agent')::uuid),true);
select set_config('test.pet_other_assistant',(select id::text from atum.assistants where principal=current_setting('test.pet_other_agent')::uuid),true);

select is((atum.matrix_pet_read(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid,'[]'::jsonb)->'pet'),
  'null'::jsonb,'creation default does not make Gigi owned before first appearance');
select is((atum.matrix_pet_catalog(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid,'[]'::jsonb)
  ->'visit'->>'state'),'none','a new owner has no clock-started visit on read');
select ok((atum.matrix_pet_visit_start(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid)->>'endsAt') is not null,
  'first appearance records a server-side visit deadline');
select is((atum.matrix_pet_catalog(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid,'[]'::jsonb)
  ->'visit'->>'state'),'visiting','Gigi is visible only during the server-side visit');
select is((atum.matrix_pet_catalog(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid,
  '[{"itemId":"pet/gigi","petId":"gigi","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb)->'items'->0->>'access'),'owned',
  'a fresh signed house-asset proof makes its matching bundled pet owned');
select is((atum.matrix_pet_write(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid,1,
  '{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}'::jsonb,
  '[{"itemId":"pet/gigi","petId":"gigi","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb)->>'revision'),'2',
  'paid bundled proof permits an explicit pet selection');
select throws_ok($$select atum.matrix_pet_write(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid,1,
  '{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}'::jsonb,
  '[{"itemId":"pet/gigi","petId":"gigi","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb)$$,'PT409','revision_conflict',
  'a stale pet selection cannot replace a paid selection');
select throws_ok($$select atum.matrix_write_agent_pet(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid,2,
  '{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1}'::jsonb)$$,'42501','pet_not_owned',
  'the legacy RPC cannot turn an unchecked unpaid bundle into ownership');

select set_config('test.personal_pet','01710000-0000-4000-8000-000000000001',true);
select set_config('test.personal_sha',repeat('a',64),true);
select lives_ok($$select atum.matrix_pet_stage(current_setting('test.pet_owner')::uuid,current_setting('test.personal_pet')::uuid,
  current_setting('test.personal_sha'),64,'Hatchling','private draft')$$,
  'a validated personal artifact can be staged under its Matrix owner');
select throws_ok($$select atum.matrix_pet_content(current_setting('test.pet_owner')::uuid,current_setting('test.personal_sha'),
  jsonb_build_array(jsonb_build_object('petId',current_setting('test.personal_pet'),'requestId',current_setting('test.personal_pet'),'sha256',current_setting('test.personal_sha'))))$$,
  'P0002','pet_not_found','an unconfirmed upload is not readable');
select lives_ok($$select atum.matrix_pet_content(current_setting('test.pet_owner')::uuid,current_setting('test.personal_sha'),'[]'::jsonb,true)$$,
  'the service can confirm the uploaded owner-scoped blob');
select is((atum.matrix_pet_content(current_setting('test.pet_owner')::uuid,current_setting('test.personal_sha'),
  jsonb_build_array(jsonb_build_object('petId',current_setting('test.personal_pet'),'requestId',current_setting('test.personal_pet'),'sha256',current_setting('test.personal_sha'))))->>'storage_path'),
  'p/'||current_setting('test.pet_owner')||'/'||current_setting('test.personal_sha')||'.json',
  'a paid personal proof returns only the derived private storage path');
select is((atum.matrix_pet_library(current_setting('test.pet_owner')::uuid,
  jsonb_build_array(jsonb_build_object('petId',current_setting('test.personal_pet'),'requestId',current_setting('test.personal_pet'),'sha256',current_setting('test.personal_sha'))))
  ->'pets'->0->>'pet_id'),current_setting('test.personal_pet'),'owner can list a confirmed, paid personal pet');
select is((atum.matrix_pet_library(current_setting('test.pet_other')::uuid,
  jsonb_build_array(jsonb_build_object('petId',current_setting('test.personal_pet'),'requestId',current_setting('test.personal_pet'),'sha256',current_setting('test.personal_sha'))))
  ->'pets'),'[]'::jsonb,'another owner cannot list a personal pet through a copied proof');
select throws_ok($$select atum.matrix_pet_content(current_setting('test.pet_other')::uuid,current_setting('test.personal_sha'),
  jsonb_build_array(jsonb_build_object('petId',current_setting('test.personal_pet'),'requestId',current_setting('test.personal_pet'),'sha256',current_setting('test.personal_sha'))))$$,
  'P0002','pet_not_found','another owner cannot read personal pet content through a copied proof');
select throws_ok($$select atum.matrix_pet_write(current_setting('test.pet_other')::uuid,current_setting('test.pet_other_assistant')::uuid,1,
  jsonb_build_object('ref',jsonb_build_object('kind','personal','pet_id',current_setting('test.personal_pet')),'enabled',true,'scale',1),
  jsonb_build_array(jsonb_build_object('petId',current_setting('test.personal_pet'),'requestId',current_setting('test.personal_pet'),'sha256',current_setting('test.personal_sha'))))$$,
  '42501','pet_not_owned','another owner cannot select a personal pet through a copied proof');

set local role authenticated;
select throws_ok($$select atum.matrix_pet_catalog(current_setting('test.pet_owner')::uuid,current_setting('test.pet_assistant')::uuid,'[]'::jsonb)$$,
  '42501','permission denied for function matrix_pet_catalog','authenticated callers cannot invoke private pet RPCs');
reset role;
select is(atum.matrix_pet_rounds_left(current_setting('test.pet_owner')::uuid),0,'subsidized drafts are disabled by default');
update atum_private.matrix_pet_subsidy_policy set enabled=true,daily_limit=1000 where singleton;
select set_config('test.draft_operation','01710000-0000-4000-8000-000000000002',true);
select set_config('test.draft_one',(atum.matrix_pet_draft_reserve(current_setting('test.pet_owner')::uuid,
  current_setting('test.draft_operation')::uuid,100)->>'reservation'),true);
select ok(current_setting('test.draft_one')::uuid is not null,'first draft call receives a durable reservation');
select set_config('test.draft_two',(atum.matrix_pet_draft_reserve(current_setting('test.pet_owner')::uuid,
  current_setting('test.draft_operation')::uuid,100)->>'reservation'),true);
select ok(current_setting('test.draft_two')::uuid is not null,'second draft call stays inside one bounded round');
select throws_ok($$select atum.matrix_pet_draft_reserve(current_setting('test.pet_owner')::uuid,
  current_setting('test.draft_operation')::uuid,100)$$,'42501','pet_draft_denied','a round cannot make a third provider call');
select is((atum.matrix_pet_draft_settle(current_setting('test.draft_one')::uuid,80)->>'amount')::bigint,80::bigint,
  'settlement records actual provider cost without a customer debit path');
select is((atum.matrix_pet_draft_settle(current_setting('test.draft_one')::uuid,80)->>'amount')::bigint,80::bigint,
  'same settlement is idempotent');
select throws_ok($$select atum.matrix_pet_draft_settle(current_setting('test.draft_one')::uuid,81)$$,
  'PT409','revision_conflict','a settlement cannot be rewritten');
update atum_private.matrix_pet_draft_rounds set expires_at=clock_timestamp()-interval '1 second'
  where operation=current_setting('test.draft_operation')::uuid;
select throws_ok($$select atum.matrix_pet_draft_reserve(current_setting('test.pet_owner')::uuid,
  current_setting('test.draft_operation')::uuid,1)$$,'42501','pet_draft_denied','an expired round cannot reserve another provider call');
select ok((select pg_get_functiondef('atum.matrix_pet_draft_reserve(uuid,uuid,bigint)'::regprocedure)
  not ilike '%proton%' and pg_get_functiondef('atum.matrix_pet_draft_settle(uuid,bigint)'::regprocedure) not ilike '%proton%'),
  'draft accounting contains no customer-wallet operation');

select * from finish();
rollback;
