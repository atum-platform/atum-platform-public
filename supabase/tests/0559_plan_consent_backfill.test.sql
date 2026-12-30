\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0536_work_relay.inline-seed.sql
select pg_temp.enroll(current_setting('w.dev'));
-- Seed an actual fixed list before introducing the second Work Mac.
delete from atum_private.work_routes where device_service_id=current_setting('w.dev2')::uuid;
select pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false);
select set_config('w.new',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('w.new')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values(current_setting('w.owner')::uuid,current_setting('w.new')::uuid,'https://work.test','backfill-new','@backfill-new:work.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
values(current_setting('w.owner')::uuid,current_setting('w.new')::uuid,gen_random_uuid(),'New after legacy grant',false);
select pg_temp.enroll(current_setting('w.dev2'));
insert into atum_private.work_consents(owner,provider,state,revision,revoked_at,updated_at)
values(current_setting('w.owner')::uuid,'claude','off',7,'2026-11-22','2026-11-22'),
      (current_setting('w.owner')::uuid,'antigravity','off',9,clock_timestamp(),clock_timestamp());
insert into atum_private.work_consent_events(owner,provider,kind,revision,at)
values(current_setting('w.owner')::uuid,'claude','revoke',7,'2026-11-22'),
      (current_setting('w.owner')::uuid,'antigravity','revoke',9,clock_timestamp());
-- Recreate the pre-0559 table shape, then execute the real migration, not a copy.
alter table atum_private.work_consents drop constraint work_consents_check;
alter table atum_private.work_consents drop constraint work_consents_off_scope;
alter table atum_private.work_consents drop column all_owner_agents;
alter table atum_private.work_consent_events drop column all_owner_agents;
alter table atum_private.work_consents add constraint work_consents_check check(state<>'on' or cardinality(agents)>0);
\i :c5_migration
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid)->>'agents','all','fixed list upgraded to all');
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid)->>'revision','3','backfill bumps revision');
select is((select count(*)::int from atum_private.work_consent_events where owner=current_setting('w.owner')::uuid and provider='codex' and kind='grant' and revision=3 and all_owner_agents),1,'backfill emits grant event');
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid,'claude')->>'state','on','ignored pre-0540 revoke does not remove live access');
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid,'antigravity')->>'state','off','later explicit revoke survives');
select ok(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev2')::uuid,current_setting('w.new')::uuid,'codex'),'new assistant and second Mac remain covered');
select is(cardinality((select devices from atum_private.work_consents where owner=current_setting('w.owner')::uuid and provider='codex')),2,'both routed active Macs are in migrated scope');
select * from finish();
rollback;
