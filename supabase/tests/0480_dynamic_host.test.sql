begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select set_config('s.owner',atum.matrix_resolve_principal('https://dynamic.invalid','OWNER')->>'principal',true);
select set_config('s.agent',atum.matrix_assign_agent(current_setting('s.owner')::uuid,'https://dynamic.invalid','AGENT','@agent:dynamic.invalid')::text,true);
select set_config('s.owner2',atum.matrix_resolve_principal('https://dynamic.invalid','OWNER2')->>'principal',true);
select set_config('s.agent2',atum.matrix_assign_agent(current_setting('s.owner2')::uuid,'https://dynamic.invalid','AGENT2','@agent2:dynamic.invalid')::text,true);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',999,true) on conflict do nothing;
insert into atum_private.agent_runtime_hosts values('48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64));
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
 values('48000000-0000-4000-8000-000000000001',2,true,'image:test','/owners','binding');
select atum.agent_runtime_provision(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid);
select atum.agent_runtime_provision(current_setting('s.owner2')::uuid,current_setting('s.agent2')::uuid);
update atum_private.agent_runtime_placements set state='active',room_id='!room:dynamic.invalid' where owner=current_setting('s.owner')::uuid;
update atum_private.agent_runtime_placements set state='active',room_id='!room2:dynamic.invalid' where owner=current_setting('s.owner2')::uuid;
insert into atum_private.assistant_definitions(assistant_id,definition)
 select id,'{"schema_version":1,"model_alias":"nguyet-thuc","soul":"A helpful persona","reasoning":null,"skills":[]}'::jsonb from atum.assistants where owner_principal in (current_setting('s.owner')::uuid,current_setting('s.owner2')::uuid);
select is(jsonb_array_length(atum.agent_runtime_host_discovery('48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64))->'owners'),2,'two owners discovered on same host');
select is(jsonb_array_length(atum.agent_runtime_host_enrollments()->0->'owners'),2,'Shell enrollment sees both owners');
select throws_ok($$select atum.agent_runtime_host_discovery('48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('b',64))$$,'P0001','runtime_host_denied','wrong digest refused');
select set_config('s.account',(atum.agent_runtime_host_account('48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64),current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,1))::text,true);
select is(current_setting('s.account')::jsonb->>'ownerLanguage','en','missing language preference uses documented default even when 0441 is held');
select to_regclass('atum_private.owner_languages') is not null as language_available \gset
\if :language_available
select atum.owner_language_report(current_setting('s.owner')::uuid,'en','explicit');
select is(atum.agent_runtime_host_account('48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64),current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,1)->>'ownerLanguage','en','installed owner language is read live');
\else
select skip('0441 owner language authority deliberately held',1);
\endif
select is(current_setting('s.account')::jsonb->>'persona','A helpful persona','persona from definition');
select is(current_setting('s.account')::jsonb->>'model','nguyet-thuc','model from definition');
select is(current_setting('s.account')::jsonb->>'googleConnected','false','Google not guessed');
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
 values(current_setting('s.owner')::uuid,1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,array[
  'openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly','https://www.googleapis.com/auth/gmail.send',
  'https://www.googleapis.com/auth/calendar.calendarlist.readonly','https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],now());
select is(atum.agent_runtime_host_account('48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64),current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,1)->>'googleConnected','true','Google connection is live on the next read');
insert into atum_private.first_run_google(owner,assistant,state) select owner_principal,id,'admitted' from atum.assistants where principal=current_setting('s.agent')::uuid;
select is(atum.agent_runtime_host_account('48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64),current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,1)->>'firstLearningAdmitted','true','admission changes without host restart');
select is(current_setting('s.account')::jsonb->>'firstLearningAdmitted','false','admission not guessed');
select is(current_setting('s.account')::jsonb->>'ownerRoom','!room:dynamic.invalid','placement room projected');
select ok(not (current_setting('s.account')::jsonb ?| array['sealedSession','sealed_session','digest']),'custody never projected');
select throws_ok(format('select atum.agent_runtime_host_account(%L,%L,%L,%L,%L,1)','48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64),current_setting('s.owner2'),current_setting('s.agent')),'P0001','runtime_binding_invalid','foreign owner refused');
select throws_ok(format('select atum.agent_runtime_host_account(%L,%L,%L,%L,%L,2)','48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64),current_setting('s.owner'),current_setting('s.agent')),'P0001','runtime_binding_invalid','stale generation refused');
update atum_private.agent_runtime_placements set state='revoked' where owner=current_setting('s.owner2')::uuid;
select is(jsonb_array_length(atum.agent_runtime_host_discovery('48000000-0000-4000-8000-000000000001','48000000-0000-4000-8000-000000000002',repeat('a',64))->'owners'),1,'revocation removed from discovery');
select ok(not has_function_privilege('authenticated','atum.agent_runtime_host_enrollments()','execute'),'client cannot enumerate hosts');
select ok(has_function_privilege('service_role','atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)','execute'),'platform projection callable');
select * from finish();
rollback;
