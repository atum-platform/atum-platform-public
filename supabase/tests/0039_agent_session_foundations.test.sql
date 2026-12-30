begin;
create extension if not exists pgtap with schema extensions;
select plan(39);

select has_table('atum','agent_sessions','agent sessions exist');
select has_table('atum','agent_session_leases','session leases exist');
select has_table('atum','agent_session_events','session audit exists');
select has_column('atum','agent_sessions','current_request_id','future request pointer is allocated');
select ok((select is_nullable='YES' from information_schema.columns
  where table_schema='atum' and table_name='agent_sessions' and column_name='current_request_id'),
  'the future request pointer remains nullable across the 0039 to 0040 handoff');
select ok((select relrowsecurity from pg_class where oid='atum.agent_sessions'::regclass),'sessions use RLS');
select ok((select relrowsecurity from pg_class where oid='atum.agent_session_leases'::regclass),'leases use RLS');
select ok((select relrowsecurity from pg_class where oid='atum.agent_session_events'::regclass),'events use RLS');
select ok(not has_table_privilege('service_role','atum.agent_sessions','SELECT'),'service role cannot read sessions directly');
select ok(not has_table_privilege('service_role','atum.agent_session_leases','INSERT'),'service role cannot mint leases directly');
select ok(not has_table_privilege('authenticated','atum.agent_session_events','SELECT'),'browser cannot inspect session audit directly');
select ok(not has_function_privilege('service_role','atum.agent_session_is_live(uuid)','EXECUTE'),'liveness helper is private');
select ok(not has_function_privilege('service_role','atum.agent_session_accepts_reconciliation(uuid)','EXECUTE'),'reconciliation helper is private');
select ok(not has_function_privilege('service_role','atum.observe_agent_session(uuid)','EXECUTE'),'observer is private');
select ok((select pg_get_expr(adbin,adrelid) like '%agent%' from pg_attrdef
  where adrelid='atum.device_credentials'::regclass
    and adnum=(select attnum from pg_attribute where attrelid='atum.device_credentials'::regclass and attname='scopes')),
  'new credentials receive the agent scope by default');

select set_config('test.p6_owner',gen_random_uuid()::text,true);
select set_config('test.p6_other',gen_random_uuid()::text,true);
select set_config('test.p6_pairing',gen_random_uuid()::text,true);
select set_config('test.p6_installation',gen_random_uuid()::text,true);
select set_config('test.p6_conversation',gen_random_uuid()::text,true);
select set_config('test.p6_message',gen_random_uuid()::text,true);
insert into auth.users(id,email,created_at,updated_at) values
  (current_setting('test.p6_owner')::uuid,'p6-owner@example.test',now(),now()),
  (current_setting('test.p6_other')::uuid,'p6-other@example.test',now(),now());
insert into atum.device_pairings(id,user_id,display_name,code_digest,state,expires_at)
values(current_setting('test.p6_pairing')::uuid,current_setting('test.p6_owner')::uuid,
  'P6 Mac',decode(repeat('11',32),'hex'),'issued',now()+interval '5 minutes');
insert into atum.device_installations(
  id,user_id,pairing_id,installation_nonce_digest,display_name,client_version
) values(
  current_setting('test.p6_installation')::uuid,current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_pairing')::uuid,decode(repeat('12',32),'hex'),'P6 Mac','0.7.7'
);
insert into atum.device_credentials(installation_id,credential_digest,expires_at)
values(current_setting('test.p6_installation')::uuid,decode(repeat('13',32),'hex'),now()+interval '7 days');
insert into atum.conversations(id,user_id)
values(current_setting('test.p6_conversation')::uuid,current_setting('test.p6_owner')::uuid);
insert into atum.conversation_participants(conversation_id,participant_type,user_id,display_name)
values(current_setting('test.p6_conversation')::uuid,'user',current_setting('test.p6_owner')::uuid,'P6 Owner');
insert into atum.messages(id,conversation_id,sender_type,sender_id,content)
values(current_setting('test.p6_message')::uuid,current_setting('test.p6_conversation')::uuid,
  'user',current_setting('test.p6_owner'),'dọn dẹp ổ đĩa giúp mình');

select ok(array_position((select scopes from atum.device_credentials
  where installation_id=current_setting('test.p6_installation')::uuid),'agent') is not null,
  'existing-style live credentials carry the backfilled agent scope');

select set_config('test.p6_unclaimed',gen_random_uuid()::text,true);
insert into atum.agent_sessions(
  id,user_id,device_installation_id,conversation_id,origin_message_id,hard_expires_at
) values(
  current_setting('test.p6_unclaimed')::uuid,current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_installation')::uuid,current_setting('test.p6_conversation')::uuid,
  current_setting('test.p6_message')::uuid,now()+interval '8 hours'
);
select ok(atum.agent_session_is_live(current_setting('test.p6_unclaimed')::uuid),'fresh unclaimed session is live inside the claim window');
delete from atum.agent_sessions where id=current_setting('test.p6_unclaimed')::uuid;
insert into atum.agent_sessions(
  id,user_id,device_installation_id,conversation_id,origin_message_id,hard_expires_at,opened_at
) values(
  current_setting('test.p6_unclaimed')::uuid,current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_installation')::uuid,current_setting('test.p6_conversation')::uuid,
  current_setting('test.p6_message')::uuid,now()+interval '8 hours',now()-interval '91 seconds'
);
select ok(not atum.agent_session_is_live(current_setting('test.p6_unclaimed')::uuid),'unclaimed session dies after the claim window');
select is((atum.observe_agent_session(current_setting('test.p6_unclaimed')::uuid)).terminal_reason,
  'claim_window_expired','observer records the claim-window reason');
select is((select state from atum.agent_sessions where id=current_setting('test.p6_unclaimed')::uuid),
  'expired','claim-window observation persists');
select is((select count(*)::integer from atum.agent_session_events
  where session_id=current_setting('test.p6_unclaimed')::uuid and event_type='expired'),1,
  'expiry observation is audited once');
select throws_ok(format('update atum.agent_sessions set state=%L where id=%L::uuid','running',current_setting('test.p6_unclaimed')),
  '22023',null,'terminal sessions cannot reopen');
select ok(atum.agent_session_accepts_reconciliation(current_setting('test.p6_unclaimed')::uuid),
  'newly terminal session enters the reconciliation window');
select set_config('test.p6_old_terminal',gen_random_uuid()::text,true);
insert into atum.agent_sessions(
  id,user_id,device_installation_id,conversation_id,origin_message_id,state,terminal_reason,
  hard_expires_at,opened_at,last_seen_at,terminated_at,updated_at
) values(
  current_setting('test.p6_old_terminal')::uuid,current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_installation')::uuid,current_setting('test.p6_conversation')::uuid,
  current_setting('test.p6_message')::uuid,'expired','lease_expired',now()+interval '1 hour',
  now()-interval '6 minutes',now()-interval '6 minutes',now()-interval '5 minutes 1 second',now()
);
select ok(not atum.agent_session_accepts_reconciliation(current_setting('test.p6_old_terminal')::uuid),
  'reconciliation ends after five minutes');

select set_config('test.p6_leased',gen_random_uuid()::text,true);
insert into atum.agent_sessions(
  id,user_id,device_installation_id,conversation_id,origin_message_id,hard_expires_at
) values(
  current_setting('test.p6_leased')::uuid,current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_installation')::uuid,current_setting('test.p6_conversation')::uuid,
  current_setting('test.p6_message')::uuid,now()+interval '8 hours'
);
insert into atum.agent_session_leases(
  session_id,device_installation_id,lease_fence,boot_id,client_version,
  lease_token,claim_key_digest,lease_expires_at
) values(
  current_setting('test.p6_leased')::uuid,current_setting('test.p6_installation')::uuid,1,
  'boot-01','0.7.7',gen_random_uuid(),decode(repeat('21',32),'hex'),now()+interval '90 seconds'
);
select ok(atum.agent_session_is_live(current_setting('test.p6_leased')::uuid),'active fresh lease makes the session live');
update atum.agent_session_leases set
  claimed_at=now()-interval '2 minutes',lease_expires_at=now()-interval '1 second'
where session_id=current_setting('test.p6_leased')::uuid;
select ok(not atum.agent_session_is_live(current_setting('test.p6_leased')::uuid),'an expired lease kills liveness immediately');
select ok(not atum.agent_session_is_live(current_setting('test.p6_leased')::uuid),
  'a historical lease prevents the unclaimed-window disjunct from reviving the session');
select is((atum.observe_agent_session(current_setting('test.p6_leased')::uuid)).terminal_reason,
  'lease_expired','observer records lease expiry');
select is((select state from atum.agent_session_leases where session_id=current_setting('test.p6_leased')::uuid),
  'closed','observation closes the active lease without deleting it');

select throws_ok(format(
  'insert into atum.agent_sessions(user_id,device_installation_id,conversation_id,origin_message_id,hard_expires_at) values(%L::uuid,%L::uuid,%L::uuid,%L::uuid,now()+interval ''8 hours'')',
  current_setting('test.p6_other'),current_setting('test.p6_installation'),
  current_setting('test.p6_conversation'),current_setting('test.p6_message')),
  '23503',null,'composite device ownership prevents cross-owner sessions');
select throws_ok(format(
  'update atum.agent_sessions set lease_fence=0 where id=%L::uuid',current_setting('test.p6_leased')),
  '22023',null,'lease fences cannot move backward');
select throws_ok(format(
  'update atum.agent_sessions set user_id=%L::uuid where id=%L::uuid',current_setting('test.p6_other'),current_setting('test.p6_leased')),
  '22023',null,'session authority columns are immutable');
select throws_ok(format(
  'update atum.agent_session_events set details=%L::jsonb where session_id=%L::uuid','{}',current_setting('test.p6_leased')),
  '22023',null,'session audit is append-only');
select ok(exists(select 1 from pg_indexes where schemaname='atum' and indexname='agent_sessions_one_live_per_installation_idx'),
  'one-live-session index is structural');
select ok(exists(select 1 from pg_indexes where schemaname='atum' and indexname='agent_session_leases_one_active_idx'),
  'one-active-lease index is structural');
select ok(exists(select 1 from pg_constraint where conrelid='atum.agent_session_leases'::regclass
  and conname='agent_session_leases_session_device_fk'),'lease rows are composite-bound to the session device');
select ok(exists(select 1 from pg_constraint where conrelid='atum.agent_sessions'::regclass
  and conname='agent_sessions_terminal_state_check'),'terminal timestamp/state agreement is structural');
select ok(exists(select 1 from pg_constraint where conrelid='atum.agent_sessions'::regclass
  and conname='agent_sessions_terminal_reason_check'),'terminal reason agreement is structural');
select is((select authority_kind from atum.agent_sessions where id=current_setting('test.p6_leased')::uuid),
  'owner','authority kind is single-valued');

select * from finish();
rollback;
