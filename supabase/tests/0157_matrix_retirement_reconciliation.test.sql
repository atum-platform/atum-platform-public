begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(12);

select ok(has_function_privilege('service_role','atum.matrix_agents_projection(uuid)','EXECUTE')
  and not has_function_privilege('public','atum.matrix_agents_projection(uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_agents_projection(uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agents_projection(uuid)','EXECUTE'),
  'the roster remains service-only');
select set_config('test.owner',(atum.matrix_resolve_principal('https://retirement.example','owner')->>'principal'),true);
select set_config('test.other',(atum.matrix_resolve_principal('https://retirement.example','other')->>'principal'),true);
select set_config('test.root',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://retirement.example','root','@root:retirement.example')::text,true);
select set_config('test.other_root',atum.matrix_assign_agent(current_setting('test.other')::uuid,
  'https://retirement.example','other-root','@other:retirement.example')::text,true);
select is(atum.matrix_agents_projection(current_setting('test.owner')::uuid)->0->'retired_agents','[]'::jsonb,
  'a fresh owner has an explicit empty retirement list');

create temporary table main_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.owner')::uuid,'15700000-0000-4000-8000-000000000001','Main') r;
create temporary table main_agent on commit drop as select atum.matrix_agent_create_finish(
  current_setting('test.owner')::uuid,'15700000-0000-4000-8000-000000000001',
  'https://retirement.example','main','@'||(select r->>'username' from main_begin)||':retirement.example') r;
select set_config('test.main',(select r->'agent'->>'principal' from main_agent),true);
-- The independently authorized product-default transition is fixture setup,
-- not a new transition or client-writable grant supplied by this migration.
-- Since 0192 only the default may be called Atum, so the demoted root takes another name.
update atum.assistants set is_default=false,display_name='Root' where principal=current_setting('test.root')::uuid;
update atum.assistants set is_default=true where principal=current_setting('test.main')::uuid;
select atum.matrix_agent_retire(current_setting('test.owner')::uuid,
  (select id from atum.assistants where principal=current_setting('test.root')::uuid));
create temporary table roster on commit drop as select atum.matrix_agents_projection(current_setting('test.owner')::uuid) r;
select is(jsonb_array_length((select r from roster)),1,'retired agents remain outside the active roster');
select is((select r->0->>'principal' from roster),current_setting('test.main'),'Main stays the active product default');
select is((select (r->0->>'is_default')::boolean from roster),true,'the product-default flag is retained');
select is(jsonb_array_length((select r->0->'retired_agents' from roster)),1,'the default carries one explicit tombstone');
select is((select r->0->'retired_agents'->0->>'principal' from roster),current_setting('test.root'),
  'the tombstone names the retired physical root');
select is((select r->0->'retired_agents'->0->>'status' from roster),'retired','the lifecycle status is authoritative');
select is((select r->0->'retired_agents'->0->>'matrixUser' from roster),'@root:retirement.example',
  'the retained Matrix identity names the historical participant');
select ok((select r->0->'retired_agents'->0 ?& array['id','identity_id','display_name','avatar','is_default',
  'lifecycle_revision','identity_revision','definition_revision'] from roster),'the tombstone is a complete typed owner projection');
select is(atum.matrix_agents_projection(current_setting('test.other')::uuid)->0->'retired_agents','[]'::jsonb,
  'another owner never receives these tombstones');
update atum.principals set state='suspended' where id=current_setting('test.owner')::uuid;
select throws_ok($$select atum.matrix_agents_projection(current_setting('test.owner')::uuid)$$,'P0001','matrix_denied',
  'a suspended owner cannot read active records or tombstones');
select * from finish();
rollback;
