\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0536_work_relay.inline-seed.sql
select pg_temp.enroll(current_setting('w.dev'));
select pg_temp.report('connected',pg_temp.now_ms());
set local role service_role;
select pg_temp.cset('"all"'::jsonb,jsonb_build_array(current_setting('w.dev')),true)->>'agents' as consent_scope \gset
reset role;
select is(:'consent_scope'::text,'all','account grant persists all');
select is(pg_temp.cset('"all"'::jsonb,jsonb_build_array(current_setting('w.dev')),true)->>'revision','2','all grant retry is idempotent');
-- The fixture owner has two agents. Fund the next seat in the disposable ledger,
-- then exercise the same creation RPCs as Shell after consent was granted.
select ledger.topup(current_setting('w.owner')::uuid,60000000000,'test','new-consent-agent-seat');
select gen_random_uuid() as new_request \gset
set local role service_role;
select atum.matrix_agent_create_begin(current_setting('w.owner')::uuid,:'new_request','New consent agent',true)->>'username' as new_username \gset
select set_config('w.new',atum.matrix_agent_create_finish(current_setting('w.owner')::uuid,:'new_request',
  'https://work.test','consent-new','@'||:'new_username'||':work.test')->'agent'->>'principal',true);
reset role;
select ok(not exists(select 1 from atum_private.work_agent_state where agent_principal=current_setting('w.new')::uuid),'new agent has never synced to a Mac');
select ok(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.new')::uuid,'codex'),'new owner agent covered before any sync');
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.b1')::uuid,'codex'),'other owner excluded');
select ok(not atum_private.work_consent_covers(current_setting('w.other')::uuid,current_setting('w.dev')::uuid,current_setting('w.new')::uuid,'codex'),'foreign owner cannot use owner Mac');
select set_config('w.company',gen_random_uuid()::text,true);
select set_config('w.company_agent',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('w.company')::uuid,'organization'),(current_setting('w.company_agent')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values(current_setting('w.company')::uuid,current_setting('w.company_agent')::uuid,'https://work.test','consent-company','@consent-company:work.test');
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.company_agent')::uuid,'codex'),'company-owned Matrix identity is excluded');
select pg_temp.pull(0);
select ok(pg_temp.snap()->'agents' ? current_setting('w.new'),'legacy snapshot expands all as UUID array');
set local role service_role;
select atum.device_service_work_sync_pull_13(current_setting('w.owner')::uuid,jsonb_build_object(
  'operation','work_sync_pull','deviceServiceId',current_setting('w.dev'),'accountId',current_setting('w.owner'),
  'appliedSeq',0,'routeEpoch',1,'contract','1.3','planConsent',true)) as relay_sync \gset
reset role;
select ok((select p->'agents' ? current_setting('w.new') from jsonb_array_elements(:'relay_sync'::jsonb->'planConsents') p
  where p->>'provider'='codex'),'relay sync expands all');
update atum_private.work_agent_state set excluded=true where device_service_id=current_setting('w.dev')::uuid and agent_principal=current_setting('w.new')::uuid;
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.new')::uuid,'codex'),'per Mac exclusion wins');
update atum_private.work_agent_state set excluded=false where device_service_id=current_setting('w.dev')::uuid and agent_principal=current_setting('w.new')::uuid;
set local role service_role;
select pg_temp.crevoke()->>'state' as revoked_state \gset
reset role;
select is(:'revoked_state'::text,'off','all grant revoked');
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.new')::uuid,'codex'),'revocation wins over connected fact');
select ok(not (pg_temp.snap()->'agents' ? current_setting('w.new')),'revocation removes sync coverage');
select is(pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')))->>'state','on','old named grant still accepted');
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.new')::uuid,'codex'),'named grant does not extend');
select pg_temp.report('connected',pg_temp.now_ms(),'{"provider":"claude"}');
select is(atum.device_service_work_consent_revoke(current_setting('w.owner')::uuid,'{"operation":"work_consent_revoke","provider":"claude"}')->>'revision','1','revoke before first grant persists a tombstone');
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.a1')::uuid,'claude'),'tombstone overrides legacy connection authority');
select * from finish();
rollback;
