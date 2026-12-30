-- 0251: with dispatch naming the whole line-up, a cloud turn runs the agent's chosen alias whatever funds it
-- (here the owner is on the Proton wallet), the per-turn hold bounds every alias, and the Default-only fence still
-- refuses. The migration's own guards and forward effect are proved on cloned databases by scripts/test-cloud-native.sh
-- (a fresh replay has no dispatch row, so the migration is a no-op there); this file proves what the row then allows.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('m.digest',(select policy_digest from atum_private.matrix_model_policy where singleton),true);
create function pg_temp.choose(n integer,rev bigint,model text,effort text) returns jsonb language sql as $$
  select atum.matrix_model_choice_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.1','requestId',('25100000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,
      'expectedRevision',rev,'policyDigest',current_setting('m.digest'),
      'choice',jsonb_build_object('v',2,'source','atum','model',model,'effort',effort))) $$;
create function pg_temp.grant() returns jsonb language sql as $$
  select atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) $$;

select is(atum.cloud_entitlement(current_setting('f.owner')::uuid)->>'effective','paid',
  'the owner is funded by the Proton wallet, the source this change opens');

-- The state after 0251 on production: its ceiling and the line-up aliases.
update atum_private.cloud_dispatch_policy
  set model_ceiling_micro_protons=43514496000,aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb;

select ok((select bool_and(max_turn_micro_protons<=(select model_ceiling_micro_protons from atum_private.cloud_dispatch_policy))
    from atum_private.matrix_model_catalog where active),
  'the per-turn hold covers the largest turn of every line-up alias');
select is((select grant_row->>'state'||':'||(grant_row->>'alias')||':'||(grant_row->>'model')
    from (select pg_temp.grant() grant_row) s),'active:default:nguyet-thuc',
  'an agent that never chose runs on the neutral default alias, which is Nguyệt Thực');
select ok((select bool_and(m->'eligibility'->>'state'='ready')
    from jsonb_array_elements(atum.matrix_model_choice_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->'models') m),
  'both line-up models are offered as ready to a wallet-funded owner');

select is(pg_temp.choose(1,0,'nhat-thuc','high')->>'revision','1','a wallet-funded owner can choose Nhật Thực');
select is((select grant_row->>'state'||':'||(grant_row->>'alias')||':'||(grant_row->>'model')||':'||(grant_row->>'effort')
    from (select pg_temp.grant() grant_row) s),'active:nhat-thuc:nhat-thuc:high',
  'the cloud grant carries the chosen alias, model and effort under wallet funding');
select is((select (grant_row->>'contextBudget')::integer||'/'||(grant_row->>'outputBudget')::integer||'/'||(grant_row->>'maxTurnMicroProtons')::bigint
    from (select pg_temp.grant() grant_row) s),'120000/65536/43514496000',
  'the Nhật Thực grant is bounded by its catalogue row: window, output and the largest turn');
select ok((select (grant_row->>'maxTurnMicroProtons')::bigint<=(select model_ceiling_micro_protons from atum_private.cloud_dispatch_policy)
    from (select pg_temp.grant() grant_row) s),'a Sol turn fits inside its hold');

-- A hold below the largest turn never lets a turn exceed the hold: the grant is cut to the ceiling.
update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=600;
select is((select (grant_row->>'maxTurnMicroProtons')::bigint from (select pg_temp.grant() grant_row) s),600::bigint,
  'with a smaller hold the grant maximum is the hold, never the catalogue figure');
update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=43514496000;

select is(pg_temp.choose(2,1,'nguyet-thuc','medium')->>'revision','2','the owner can move back to Nguyệt Thực');
select is((select grant_row->>'alias' from (select pg_temp.grant() grant_row) s),'nguyet-thuc','and the grant follows');

-- The Default-only fence (the state 0251's rollback restores) refuses a saved named choice and an unsaved agent still runs.
update atum_private.cloud_dispatch_policy set aliases='["default"]'::jsonb;
select is((select grant_row->>'state'||':'||(grant_row->>'reason') from (select pg_temp.grant() grant_row) s),
  'unavailable:model_not_allowed','a Default-only fence refuses a named alias, funding notwithstanding');
select is(pg_temp.choose(3,2,'nhat-thuc','low')->'_modelChoiceError'->>'reason','model_unavailable',
  'and the choice route refuses what dispatch refuses');

select * from finish();
rollback;
