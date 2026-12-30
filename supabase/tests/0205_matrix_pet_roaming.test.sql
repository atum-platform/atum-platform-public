-- The Matrix roaming preference is a narrow owner-scoped projection.  It
-- defaults on without materialising a row and survives both pet selection and
-- default-assistant seeding.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(15);

select ok((select prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp']
  from pg_proc where oid='atum.matrix_pet_roaming_read(uuid)'::regprocedure),
  'roaming read keeps its definer and pinned search path');
select ok(not has_function_privilege(r,'atum.matrix_pet_roaming_read(uuid)','EXECUTE'),
  r||' cannot read a roaming preference directly')
  from unnest(array['anon','authenticated']) r;
select ok(has_function_privilege('service_role','atum.matrix_pet_roaming_read(uuid)','EXECUTE'),
  'only the Shell service can read a roaming preference');

select set_config('t.empty',atum.matrix_resolve_principal('https://pet-roaming-0205.example','empty')->>'principal',true);
select is(atum.matrix_pet_roaming_read(current_setting('t.empty')::uuid),
  jsonb_build_object('owner',current_setting('t.empty'),'revision',0,'petRoaming',true),
  'an absent preference defaults on without a write');
select is((select count(*) from atum_private.account_preferences where owner_principal=current_setting('t.empty')::uuid),
  0::bigint,'the default-on read never seeds a preference row');

select set_config('t.owner',atum.matrix_resolve_principal('https://pet-roaming-0205.example','owner')->>'principal',true);
set local role service_role;
select set_config('t.agent',atum.matrix_assign_agent(current_setting('t.owner')::uuid,
  'https://pet-roaming-0205.example','mas-owner','@owner:pet-roaming-0205.example')::text,true);
reset role;
select set_config('t.assistant',(select id::text from atum.assistants where principal=current_setting('t.agent')::uuid),true);
update atum_private.account_preferences
  set snapshot=snapshot||jsonb_build_object('app',jsonb_build_object('pet_roaming',false))
  where owner_principal=current_setting('t.owner')::uuid;
select is(atum.matrix_pet_roaming_read(current_setting('t.owner')::uuid)->'petRoaming','false'::jsonb,
  'an explicit off is returned exactly');
select is((atum.matrix_pet_write(current_setting('t.owner')::uuid,current_setting('t.assistant')::uuid,1,
  '{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}'::jsonb,
  '[{"itemId":"pet/gigi","petId":"gigi","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb)->>'revision'),'2',
  'a pet selection remains a normal revisioned write');
select is(atum.matrix_pet_roaming_read(current_setting('t.owner')::uuid)->'petRoaming','false'::jsonb,
  'a pet selection preserves the explicit roaming choice');

select set_config('t.seed_owner',atum.matrix_resolve_principal('https://pet-roaming-0205.example','seed')->>'principal',true);
insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
  values(current_setting('t.seed_owner')::uuid,3,
    '{"schema_version":1,"app":{"pet_roaming":false},"assistants":{"02050000-0000-4000-8000-0000000000a1":{"pet":{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1}}}}',
    '{"02050000-0000-4000-8000-0000000000a1":"explicit"}');
set local role service_role;
select set_config('t.seed_agent',atum.matrix_assign_agent(current_setting('t.seed_owner')::uuid,
  'https://pet-roaming-0205.example','mas-seed','@seed:pet-roaming-0205.example')::text,true);
reset role;
select is(atum.matrix_pet_roaming_read(current_setting('t.seed_owner')::uuid)->'petRoaming','false'::jsonb,
  'default-assistant seeding preserves the explicit roaming choice');
select is((select snapshot->'assistants'->'02050000-0000-4000-8000-0000000000a1'->'pet'->'ref'->>'slug'
  from atum_private.account_preferences where owner_principal=current_setting('t.seed_owner')::uuid),'cookie',
  'default-assistant seeding preserves existing assistant selections');
select is((select revision from atum_private.account_preferences where owner_principal=current_setting('t.seed_owner')::uuid),4::bigint,
  'default-assistant seeding increments the existing revision once');

select throws_ok($$insert into atum_private.account_preferences(owner_principal,revision,snapshot)
  values(current_setting('t.empty')::uuid,1,'{"schema_version":1,"app":{"pet_roaming":"false"},"assistants":{}}')$$,
  '23514',null,'a string cannot stand in for the roaming boolean');
select throws_ok($$insert into atum_private.account_preferences(owner_principal,revision,snapshot)
  values(current_setting('t.empty')::uuid,1,'{"schema_version":1,"app":{"appearance_mode":"dark"},"assistants":{}}')$$,
  '23514',null,'Matrix preferences admit no unrelated app setting');
select set_config('t.other',atum.matrix_resolve_principal('https://pet-roaming-0205.example','other')->>'principal',true);
select is(atum.matrix_pet_roaming_read(current_setting('t.other')::uuid),
  jsonb_build_object('owner',current_setting('t.other'),'revision',0,'petRoaming',true),
  'another owner cannot inherit a saved off choice');

select * from finish();
rollback;
