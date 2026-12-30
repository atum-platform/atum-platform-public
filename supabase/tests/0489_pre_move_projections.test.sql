begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
update atum.assistants set is_default=true where principal=current_setting('f.agent')::uuid;
insert into atum_private.owner_time_zones(owner,zone) values(current_setting('f.owner')::uuid,'Asia/Ho_Chi_Minh') on conflict(owner) do nothing;
insert into atum_private.canonical_rooms(owner,agent,room_id) values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'!pre-move:test') on conflict(owner,agent) where agent is not null do update set room_id=excluded.room_id;
select atum.cloud_controller_agent_routine_inventory('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
 '{"profile":"atum.controller-routine-inventory/1","generation":1,"schedules":[]}'::jsonb);
select atum_private.ensure_default_routines(current_setting('f.agent')::uuid);
update atum_private.agent_routines set enabled=false where id=(select routine from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid and seed_key='hoi_tham');
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
 values(current_setting('f.owner')::uuid,1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',40),1,
 array[
    'openid',
    'https://www.googleapis.com/auth/userinfo.email',
    'https://www.googleapis.com/auth/gmail.readonly',
    'https://www.googleapis.com/auth/gmail.send',
    'https://www.googleapis.com/auth/calendar.calendarlist.readonly',
    'https://www.googleapis.com/auth/calendar.events',
    'https://www.googleapis.com/auth/drive.readonly',
    'https://www.googleapis.com/auth/gmail.modify',
    'https://www.googleapis.com/auth/calendar',
    'https://www.googleapis.com/auth/drive',
    'https://www.googleapis.com/auth/contacts.readonly',
    'https://www.googleapis.com/auth/spreadsheets',
    'https://www.googleapis.com/auth/documents'],now());
-- Real rows with real foreign keys, not empty-schema assertions. A skipped warmup
-- with a delivery receipt demonstrates that delivery, not outcome/index progression, wins.
insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,skip_reason,expires_at,kind,sweep_warmup_index,published_event,execution_home,sweep_settings_revision,sweep_policy_version,sweep_claim_request,sweep_claim_fingerprint)
 values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,
 'sys_followup_sweep_v1',1000,repeat('a',64),120000,'!pre-move:test','skipped','stopped',now(),'warmup_nudge',1,'$delivered','cloud',1,2,gen_random_uuid(),repeat('b',64));
create function pg_temp.behaviours() returns jsonb language sql as $$ select atum_private.pre_move_behaviours(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) $$;
create function pg_temp.accounts() returns jsonb language sql as $$ select atum_private.pre_move_accounts(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) $$;
insert into atum_private.first_run_google(owner,assistant,state,google_revision)
 select owner_principal,id,'cancelled',1 from atum.assistants where principal=current_setting('f.agent')::uuid;
create temp table before_projection as select pg_temp.behaviours() b,pg_temp.accounts() c;
\if :{?projection_path}
\o :projection_path
select jsonb_build_object('behaviours',b,'accounts',c) from before_projection;
\o
\endif
select is((select b#>>'{value,firstLearning,state}' from before_projection),'cancelled','account-wide learning receipt retained');
select ok((select b#>'{value,firstLearning,accountReceipt}' ? 'googleRevision' from before_projection),'learning account revision retained');
-- Another owned agent must not inherit the main assistant's admitted learning state.
savepoint other_learning;
update atum_private.first_run_google set state='admitted' where owner=current_setting('f.owner')::uuid;
select is(pg_temp.behaviours()#>>'{value,firstLearning,state}','admitted','main assistant learning admitted');
select atum.matrix_agent_create_begin(current_setting('f.owner')::uuid,'48900000-0000-4000-8000-000000000003','Second pre-move')->>'username' as second_user \gset
select set_config('f.second_agent',atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,'48900000-0000-4000-8000-000000000003',
 'https://authority.test/','second-pre-move','@'||:'second_user'||':authority.test')->'agent'->>'principal',true);
create temp table second_projection as select atum_private.pre_move_behaviours(current_setting('f.owner')::uuid,current_setting('f.second_agent')::uuid) b;
select is((select b#>>'{value,firstLearning,state}' from second_projection),'not_started','second agent does not inherit admitted first learning');
select is((select b#>>'{value,firstLearning,accountReceipt,assistant}' from second_projection),(select id::text from atum.assistants where principal=current_setting('f.agent')::uuid),'other assistant account receipt retained');
select ok(not (select b#>'{value,seedReceipt,seeds}' ? 'first-learning' from second_projection),'second agent has no first-learning seed');
rollback to other_learning;
select is((select b->>'complete' from before_projection),'true','seeded behaviour inventory complete');
select is((select b#>'{value,warmup,deliveredIndices}' from before_projection),'[1]'::jsonb,'actual delivered index carried');
select ok((select b#>'{value,legacyOptOuts}' @> '[{"key":"morning-brief","state":"disabled"}]' from before_projection),'opt-out retained');
select ok((select b#>'{value,seedReceipt,seeds,morning-brief}' ? 'instructionVersion' from before_projection),'instruction identity carried');
select is((select c->'value' from before_projection),jsonb_build_array(jsonb_build_object('reference','google:'||current_setting('f.owner'),'eligible',true,'reconnect',false)),'Google access is agent-bound');
select is((select count(*) from before_projection,jsonb_object_keys(c) k),5::bigint,'exact envelope keys');
select ok((select b::text !~ '(refresh_ciphertext|secret_ciphertext|key_version|scopes|v1[.])' and c::text !~ '(refresh_ciphertext|secret_ciphertext|key_version|scopes|v1[.])' from before_projection),'no secret column, value or raw scopes output');
select throws_ok(format('select atum_private.pre_move_behaviours(%L,%L)',gen_random_uuid(),current_setting('f.agent')),'P0001','matrix_denied','foreign owner refused');
select throws_ok(format('select atum_private.pre_move_accounts(%L,%L)',current_setting('f.owner'),gen_random_uuid()),'P0001','matrix_denied','foreign agent refused');
update atum_private.agent_routines set instruction=instruction||' Updated owner preference.',revision=revision+1 where agent=current_setting('f.agent')::uuid;
select isnt(pg_temp.behaviours()->>'revision',(select b->>'revision' from before_projection),'instruction change changes completeness evidence');
update atum_private.google_connections set revision=revision+1 where owner=current_setting('f.owner')::uuid;
select isnt(pg_temp.accounts()->>'revision',(select c->>'revision' from before_projection),'connection change changes revision');
select isnt(pg_temp.behaviours()->>'revision',(select b->>'revision' from before_projection),'connection evidence included in behaviour revision');
insert into atum_private.provider_connections(owner,provider,revision,state,secret_ciphertext,key_version,connected_at)
 values(current_setting('f.owner')::uuid,'opencode_go',1,'connected','v1.'||repeat('d',16)||'.'||repeat('e',22)||'.'||repeat('f',40),1,now());
select is(jsonb_array_length(pg_temp.accounts()->'value'),2,'subscription provider included alongside Google');
select ok(exists(select 1 from jsonb_array_elements(pg_temp.accounts()->'value') x where x->>'reference' like 'opencode_go:%' and (x->>'eligible')::boolean),'account-wide subscription resolved to bound agent');
update atum_private.provider_connections set oauth_health='reconnect' where owner=current_setting('f.owner')::uuid;
select ok(exists(select 1 from jsonb_array_elements(pg_temp.accounts()->'value') x where x->>'reference' like 'opencode_go:%' and not (x->>'eligible')::boolean and (x->>'reconnect')::boolean),'reconnect changes eligibility without exposing authority');
select ok(pg_temp.accounts()::text !~ '(secret_ciphertext|key_version|v1[.])','subscription secret excluded');
select ok(not has_function_privilege('service_role','atum_private.pre_move_accounts(uuid,uuid)','execute'),'same private transport as existing readers');
select ok(not has_function_privilege('authenticated','atum_private.pre_move_behaviours(uuid,uuid)','execute'),'client denied');
select ok(not has_function_privilege('anon','atum_private.pre_move_accounts(uuid,uuid)','execute'),'anonymous denied');
select ok((select bool_and(provolatile='s' and prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp']) from pg_proc where oid in ('atum_private.pre_move_behaviours(uuid,uuid)'::regprocedure,'atum_private.pre_move_accounts(uuid,uuid)'::regprocedure)),'stable definer with pinned path');
delete from atum_private.agent_routines where id=(select routine from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid and seed_key='weekly_roundup');
select ok(pg_temp.behaviours()#>'{value,seedReceipt,tombstones}' @> '["weekly-roundup"]'::jsonb,'deleted seed retains tombstone');
update atum.assistants set is_default=false,display_name='Fixture agent' where principal=current_setting('f.agent')::uuid;
select ok(exists(select 1 from jsonb_array_elements(pg_temp.accounts()->'value') x where x->>'reference' like 'google:%' and (x->>'eligible')::boolean),'0290 grants Google to owned non-main agents too');
delete from atum_private.canonical_rooms where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid;
select is(pg_temp.behaviours()->>'complete','true','missing canonical room remains readable evidence');
select is(pg_temp.behaviours()#>'{value,ownerRoom}','null'::jsonb,'missing canonical room is explicit null');
select ok(exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x
 where x->>'id'='atum_chats' and x->>'retainedAccessible'='false' and x->>'reason'='unknown'),'missing room has no known disconnect/gate/placement explanation');
savepoint source_gate;
insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
 values(current_setting('f.owner')::uuid,1,jsonb_set(atum_private.agent_source_gate_default(),'{google}','false'),gen_random_uuid(),repeat('a',64));
select ok((select bool_and(x->>'retainedAccessible'='false' and x->>'reason'='gate_off') from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x where x->>'id' like 'google_%'),'ready Google stores explain owner gate off');
select is(pg_temp.behaviours()->>'complete','true','gate off stays complete');
rollback to source_gate;
delete from atum_private.owner_time_zones where owner=current_setting('f.owner')::uuid;
select is(pg_temp.behaviours()#>'{value,homeTimezone}','null'::jsonb,'missing timezone is explicit null');

-- Two independent statements, with no intervening writes, must agree.
create temp table stable_projection as select pg_temp.behaviours() b,pg_temp.accounts() c;
select is(pg_temp.behaviours()->>'revision',(select b->>'revision' from stable_projection),'behaviour revision stable across calls');
select is(pg_temp.accounts()->>'revision',(select c->>'revision' from stable_projection),'account revision stable across calls');
insert into atum_private.canonical_rooms(owner,agent,room_id) values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'!pre-move:test');
update atum_private.agent_sweep_state set source_cursors=jsonb_build_object('app:48900000-0000-4000-8000-000000000001:chat','cursor','mac_files','cursor'),source_cursor_bindings=jsonb_build_object(
 'app:48900000-0000-4000-8000-000000000001:chat',jsonb_build_object('connectionRef','matrix:'||current_setting('f.owner'),'scopeRef','matrix-room:fixture','descriptorRevision',1,'authorityRevision',1),
 'mac_files',jsonb_build_object('connectionRef','device:absent','scopeRef','home:absent','descriptorRevision',1,'authorityRevision',1))
 where agent=current_setting('f.agent')::uuid;
select is(pg_temp.behaviours()->>'complete','true','recognized inaccessible Mac store stays complete');
select ok(exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x where x->>'id' like 'app:%:chat' and (x->>'retainedAccessible')::boolean),'app-room Matrix binding remains accessible');
select ok(exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x where x->>'id'='mac_files' and not (x->>'retainedAccessible')::boolean),'Mac requires active home and device');
select ok(exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x
 where x->>'id'='mac_files' and x->>'reason'='placement_changed'),'stale Mac binding with cloud answering mode explains placement changed');
update atum_private.google_connections set state='disconnected',refresh_ciphertext=null,key_version=null,scopes='{}',connected_at=null where owner=current_setting('f.owner')::uuid;
select ok(exists(select 1 from jsonb_array_elements(pg_temp.accounts()->'value') x where x->>'reference' like 'google:%' and not (x->>'eligible')::boolean and not (x->>'reconnect')::boolean),'disconnected Google is explicit opt-out');
select is(pg_temp.behaviours()->>'complete','true','disconnected Google stays complete');
select ok(not exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x where x->>'id' like 'google_%'),'disconnected Google does not synthesize stores');
savepoint disconnected_binding;
update atum_private.agent_sweep_state set source_cursors=source_cursors||'{"google_mail":"old"}',
 source_cursor_bindings=source_cursor_bindings||jsonb_build_object('google_mail',jsonb_build_object(
 'connectionRef','google:'||current_setting('f.owner'),'scopeRef','google:'||current_setting('f.owner'),'descriptorRevision',1,'authorityRevision',1)) where agent=current_setting('f.agent')::uuid;
select ok(exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x
 where x->>'id'='google_mail' and x->>'retainedAccessible'='false' and x->>'reason'='owner_disconnected'),'historical Google binding explains owner disconnect');
select is(pg_temp.behaviours()->>'complete','true','disconnected historical binding stays complete');
rollback to disconnected_binding;
update atum_private.provider_connections set state='revoked',secret_ciphertext=null,key_version=null,connected_at=null,revoked_at=now() where owner=current_setting('f.owner')::uuid;
select ok(exists(select 1 from jsonb_array_elements(pg_temp.accounts()->'value') x where x->>'reference' like 'opencode_go:%' and not (x->>'eligible')::boolean and not (x->>'reconnect')::boolean),'revoked subscription does not request reconnect');
-- Real relay owner device, same reviewed native shape as 0336.
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
 identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
 matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select '48900000-0000-4000-8000-000000000001',current_setting('f.owner')::uuid,'Relay Mac','26.6.2',
 decode(repeat('51',91),'hex'),atum_private.key_id(decode(repeat('51',91),'hex')),
 decode(repeat('52',91),'hex'),atum_private.key_id(decode(repeat('52',91),'hex')),
 '@owner:authority.test','PRE-MOVE-MAC','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',now(),null;
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,location_device_service_id,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
 values('48900000-0000-4000-8000-000000000002',current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'mac','48900000-0000-4000-8000-000000000001',1,1,1,1);
update atum_private.agent_sweep_state set source_cursor_bindings=jsonb_set(source_cursor_bindings,'{mac_files}',jsonb_build_object(
 'connectionRef','device:48900000-0000-4000-8000-000000000001','scopeRef','home:48900000-0000-4000-8000-000000000002','descriptorRevision',1,'authorityRevision',1)) where agent=current_setting('f.agent')::uuid;
select ok(exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x where x->>'id'='mac_files' and (x->>'retainedAccessible')::boolean),'Mac source matches active owner device and native home');
savepoint mac_gate;
insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
 values(current_setting('f.owner')::uuid,1,jsonb_set(atum_private.agent_source_gate_default(),'{folders}','false'),gen_random_uuid(),repeat('a',64));
select ok(exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x
 where x->>'id'='mac_files' and x->>'retainedAccessible'='false' and x->>'reason'='gate_off'),'valid Mac binding explains folders gate off');
rollback to mac_gate;
savepoint cloud_placement;
update atum_private.agent_home_placements set location_kind='cloud',location_device_service_id=null where agent_principal=current_setting('f.agent')::uuid;
select ok(exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x
 where x->>'id'='mac_files' and x->>'retainedAccessible'='false' and x->>'reason'='placement_changed'),'Mac binding left on explicit cloud home explains placement changed');
select is(pg_temp.behaviours()->>'complete','true','changed placement stays complete');
rollback to cloud_placement;
-- Return to the fixture cloud placement before admitting cloud routine receipts.
delete from atum_private.agent_home_placements where agent_principal=current_setting('f.agent')::uuid;
insert into atum_private.chatgpt_relays(owner,device_service_id,revision,state,selected_at)
 values(current_setting('f.owner')::uuid,'48900000-0000-4000-8000-000000000001',1,'enabled',now());
select ok(pg_temp.accounts()->'value' @> jsonb_build_array(jsonb_build_object('reference','chatgpt_relay:'||current_setting('f.owner'),'eligible',true,'reconnect',true)),'pending ChatGPT carry is a reconnect obligation');
create temp table relay_revision as select pg_temp.accounts()->>'revision' r;
update atum_private.chatgpt_relays set revision=revision+1 where owner=current_setting('f.owner')::uuid;
select isnt(pg_temp.accounts()->>'revision',(select r from relay_revision),'relay row version changes revision');
insert into atum_private.provider_connections(owner,provider,revision,state,secret_ciphertext,key_version,connected_at)
 values(current_setting('f.owner')::uuid,'openai_codex',1,'connected','v1.'||repeat('d',16)||'.'||repeat('e',22)||'.'||repeat('f',40),1,now());
select ok(exists(select 1 from jsonb_array_elements(pg_temp.accounts()->'value') x where x->>'reference' like 'openai_codex:%' and (x->>'eligible')::boolean),'OpenAI Codex connection included');
select ok(exists(select 1 from jsonb_array_elements(pg_temp.accounts()->'value') x where x->>'reference' like 'chatgpt_relay:%' and not (x->>'reconnect')::boolean),'cloud Codex row resolves pending carry');
-- Native first-learning completion and published brief receipt.
update atum_private.first_run_google set state='admitted',routine=(select routine from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid and seed_key='hoi_tham') where owner=current_setting('f.owner')::uuid;
insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,expires_at,outcome,transaction_id,published_event)
select current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,
 atum_private.agent_routine_schedule_id(routine),2000,repeat('a',64),120000,'!pre-move:test','completed',now(),'answered',gen_random_uuid(),'$brief-delivered'
 from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid and seed_key='hoi_tham';
select is(pg_temp.behaviours()#>>'{value,firstLearning,state}','done','completed first learning retained');
select is(pg_temp.behaviours()#>>'{value,state,morning-brief,lastDeliveredWindow,publishedEvent}','$brief-delivered','last delivered brief window retained');
delete from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid and seed_key='weekly_roundup';
insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled) values('weekly_roundup',current_setting('f.agent')::uuid,false);
select ok(pg_temp.behaviours()#>'{value,legacyOptOuts}' @> '[{"key":"weekly-roundup","state":"disabled"}]'::jsonb,'pre-seed per-agent opt-out retained');
update atum_private.agent_sweep_state set enabled=false where agent=current_setting('f.agent')::uuid;
select ok(pg_temp.behaviours()#>'{value,legacyOptOuts}' @> '[{"key":"followup-sweep","state":"disabled"}]'::jsonb,'follow-up sweep off retained');
select is(pg_temp.behaviours()#>>'{value,eligible}','false','disabled sweep ineligible');
update atum_private.agent_sweep_state set enabled=true where agent=current_setting('f.agent')::uuid;
update atum_private.agent_sweep_policy set mode='all',canary_owner=null,canary_expires_at=null where singleton;
select is(pg_temp.behaviours()#>>'{value,eligible}','true','enrolled agent under all policy eligible');
update atum_private.agent_sweep_policy set mode='off' where singleton;
select is(pg_temp.behaviours()#>>'{value,eligible}','false','off policy ineligible');
update atum_private.agent_sweep_policy set mode='owner_canary',canary_owner=current_setting('f.agent')::uuid,canary_expires_at=now()+interval '1 hour' where singleton;
select is(pg_temp.behaviours()#>>'{value,eligible}','false','another owner canary ineligible');
insert into atum_private.agent_sweep_findings(owner,agent,occurrence,finding_hash,state,published_event,expires_at)
 select owner,agent,id,repeat('f',64),'sent','$offered',now()+interval '1 day' from atum_private.cloud_occurrences where published_event='$delivered';
select ok(pg_temp.behaviours()#>'{value,state,followup-sweep,recentFindings}' @> '[{"hash":"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff","state":"sent","event":"$offered"}]'::jsonb,'delivered sweep finding retained');
select ok(pg_temp.behaviours()#>'{value,state,quiet-suggestion,recentSuggestions}' @> '[{"hash":"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff","state":"sent","event":"$offered"}]'::jsonb,'same delivered offer protects quiet suggestion dedupe');
create temp table finding_revision as select pg_temp.behaviours()->>'revision' r;
update atum_private.agent_sweep_findings set expires_at=now() where agent=current_setting('f.agent')::uuid;
select is(pg_temp.behaviours()#>'{value,state,followup-sweep,recentFindings}','[]'::jsonb,'findings expiring exactly now excluded');
select is(pg_temp.behaviours()#>'{value,state,quiet-suggestion,recentSuggestions}','[]'::jsonb,'expired offers excluded from quiet suggestion dedupe');
select isnt(pg_temp.behaviours()->>'revision',(select r from finding_revision),'expiry changes projected revision');
create temp table expired_revision as select pg_temp.behaviours()->>'revision' r;
update atum_private.agent_sweep_findings set published_event='$expired-change',expires_at=now()-interval '1 day' where agent=current_setting('f.agent')::uuid;
select is(pg_temp.behaviours()->>'revision',(select r from expired_revision),'expired finding bookkeeping does not churn revision');
select ok(not exists(select 1 from jsonb_array_elements(pg_temp.behaviours()#>'{value,sourceStores}') x
 where x->>'retainedAccessible'='false' and (not (x ? 'reason') or x->>'reason' not in ('owner_disconnected','gate_off','placement_changed','unknown'))),'every inaccessible source carries a closed reason');
create temp table terminal_revision as select pg_temp.behaviours()->>'revision' r;
update atum_private.cloud_occurrences set updated_at=clock_timestamp(),expires_at=now()+interval '1 minute' where published_event='$delivered';
select is(pg_temp.behaviours()->>'revision',(select r from terminal_revision),'unrelated terminal lease bookkeeping does not churn revision');
insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled) values('unknown_seed',current_setting('f.agent')::uuid,false);
select is(pg_temp.behaviours()->>'complete','false','unrecognized seed evidence remains incomplete');
update atum_private.agent_sweep_policy set mode='all',canary_owner=null,canary_expires_at=null where singleton;
delete from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid;
select is(pg_temp.behaviours()#>>'{value,eligible}','false','never enrolled sweep is ineligible even with all policy');
select * from finish();
rollback;
