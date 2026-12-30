begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(has_function_privilege('service_role','atum.company_private_cos_read(uuid,uuid)','execute')
  and has_function_privilege('service_role','atum.company_private_cos_ensure(uuid,uuid,jsonb)','execute')
  and not has_function_privilege('authenticated','atum.company_private_cos_read(uuid,uuid)','execute')
  and not has_function_privilege('anon','atum.company_private_cos_ensure(uuid,uuid,jsonb)','execute'),
  'native private CoS RPCs are service-only');
select ok((case when exists(select 1 from pg_roles where rolname='ledger_operator') then has_function_privilege('ledger_operator','atum.company_funding_reserve_v2(uuid,bigint,integer)','execute') else true end)
  and not has_function_privilege('authenticated','atum.company_funding_reserve_v2(uuid,bigint,integer)','execute'),
  'private scope uses the existing company funding adapter');
select ok(not has_table_privilege('service_role','atum_private.company_private_cos_pairs','select,insert,update,delete')
  and not has_table_privilege('service_role','atum_private.company_ai_runs','select,insert,update,delete'),
  'pair and receipt storage is reachable only through narrow definer RPCs');

select set_config('t5.issuer','https://private-cos.test/'||gen_random_uuid(),true);
create temp table t5_people(name text primary key,id uuid) on commit drop;
insert into t5_people select n,(atum.matrix_resolve_principal(
  current_setting('t5.issuer'),'t5'||n||replace(gen_random_uuid()::text,'-',''))->>'principal')::uuid
  from unnest(array['owner','member','outsider']) n;
create function pg_temp.p(text) returns uuid language sql as $$
  select id from t5_people where name=$1
$$;
select atum.matrix_human_user_record(pg_temp.p('member'),current_setting('t5.issuer'),
  (select subject from atum.principal_identities where principal=pg_temp.p('member')
    and issuer=current_setting('t5.issuer')),'@t5_member:matrix.invalid');
select set_config('t5.company',atum.company_workspace_command_v11(pg_temp.p('owner'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','T5 private CoS'))#>>'{company,id}',true);
insert into atum_private.company_memberships(
  company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('t5.company')::uuid,pg_temp.p('member'),'member','active',
  pg_temp.p('owner'),clock_timestamp(),1);

select is((select count(*)::text from atum_private.company_private_cos_pairs
  where company=current_setting('t5.company')::uuid and state='uncreated'),'2',
  'the membership hook creates one cheap uncreated pair per active human');
select is((select count(*)::text from atum_private.company_private_cos_identity_jobs
  where company=current_setting('t5.company')::uuid),'0',
  'sidebar-visible pairs provision no agent, room, executor or home');
select is(atum.company_private_cos_read(pg_temp.p('member'),current_setting('t5.company')::uuid)->>'state',
  'uncreated','GET is own-view and non-creating');
select throws_ok(format('select atum.company_private_cos_read(%L,%L)',pg_temp.p('outsider'),
  current_setting('t5.company')),'P0001','matrix_denied','an outsider cannot read a pair');
select throws_ok(format('select atum.company_private_cos_read(%L,%L)',pg_temp.p('owner'),gen_random_uuid()),
  'P0001','matrix_denied','a member cannot select another company');

select set_config('t5.ensure',gen_random_uuid()::text,true);
select set_config('t5.first',atum.company_private_cos_ensure(pg_temp.p('member'),
  current_setting('t5.company')::uuid,jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('t5.ensure')::uuid,'action','ensure','trigger','dm_open'))::text,true);
select is(current_setting('t5.first')::jsonb->>'state','preparing',
  'versioned async ensure queues work without inventing a Matrix binding');
select is(current_setting('t5.first')::jsonb->>'profile','atum.company-private-cos/1.1',
  'async ensure is explicitly versioned instead of violating frozen v1');
select is((select count(*)::text from atum_private.company_private_cos_identity_jobs
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member')),'1',
  'ensure reserves exactly one pair identity');
select is((select locale from atum_private.company_private_cos_pairs
  where membership_incarnation=(current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}')::uuid),'en',
  'R9 omitted ensure locale defaults the pair to English');
select atum.company_private_cos_ensure(pg_temp.p('member'),current_setting('t5.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'action','ensure',
    'trigger','first_company_visit','locale','ja'));
select is((select locale from atum_private.company_private_cos_pairs
  where membership_incarnation=(current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}')::uuid),'ja',
  'R9 optional ensure locale is stored on the membership incarnation');
select is(atum.company_private_cos_ensure(pg_temp.p('member'),current_setting('t5.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('t5.ensure')::uuid,
    'action','ensure','trigger','dm_open'))::text,current_setting('t5.first'),
  'a lost ensure response replays byte-for-byte');
select throws_ok(format('select atum.company_private_cos_ensure(%L,%L,%L)',pg_temp.p('member'),
  current_setting('t5.company'),jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('t5.ensure')::uuid,'action','ensure','trigger','first_company_visit')),
  'PT409','matrix_request_conflict','the same request cannot change trigger');
select is((select count(*)::text from atum_private.company_private_cos_identity_jobs
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('owner')),'0',
  'one member ensure does not provision an admin pair');

-- Review round 2: exercise the actual controller RPCs, not a source-shape
-- assertion. These are the regression names retained in the final handoff.
select set_config('t5.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('t5.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('t5.controller')::uuid,repeat('7',64));
savepoint assignments_round3;
insert into atum.cloud_trial_offers(
  version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(440,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity)
values('44000000-0000-4000-8000-000000000001',true,6);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('44000000-0000-4000-8000-000000000001',repeat('e',64));
select set_config('s.controller','44000000-0000-4000-8000-000000000001',true);
select set_config('s.a',atum.matrix_resolve_principal('https://capability.test/','TZ-OWNER-A')->>'principal',true);
select set_config('s.b',atum.matrix_resolve_principal('https://capability.test/','TZ-OWNER-B')->>'principal',true);
select set_config('s.a_agent',atum.matrix_assign_agent(current_setting('s.a')::uuid,
  'https://capability.test/','cap-a','@cap-a:capability.test')::text,true);
select set_config('s.b_agent',atum.matrix_assign_agent(current_setting('s.b')::uuid,
  'https://capability.test/','cap-b','@cap-b:capability.test')::text,true);
select set_config('s.req_a','44000000-0000-4000-8000-0000000000a1',true);
select set_config('s.req_b','44000000-0000-4000-8000-0000000000b1',true);
select atum.cloud_trial_decide(current_setting('s.a')::uuid,gen_random_uuid(),'accept',440,1);
select atum.cloud_trial_decide(current_setting('s.b')::uuid,gen_random_uuid(),'accept',440,1);
create temporary table s_enroll_a on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.a')::uuid,jsonb_build_object('requestId',current_setting('s.req_a'),'kind','cloud',
    'agentPrincipal',current_setting('s.a_agent'),'ownerDevice','cap-a-device','disclosureVersion',1)) r;
create temporary table s_enroll_b on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.b')::uuid,jsonb_build_object('requestId',current_setting('s.req_b'),'kind','cloud',
    'agentPrincipal',current_setting('s.b_agent'),'ownerDevice','cap-b-device','disclosureVersion',1)) r;
select set_config('s.a_enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll_a),true);
select set_config('s.b_enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll_b),true);


update atum_private.cloud_enrollments set controller=current_setting('s.controller')::uuid
 where owner in (current_setting('s.a')::uuid,current_setting('s.b')::uuid);
select atum.owner_language_report(current_setting('s.a')::uuid,'ja','explicit');
select is((select item->>'ownerLanguage' from jsonb_array_elements(atum.cloud_controller_assignments(
 current_setting('s.controller')::uuid,repeat('e',64),null)->'assignments') item
 where item->>'ownerPrincipal'=current_setting('s.a')),'ja','0442 preserves 0441 ownerLanguage');
select is(atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('e',64),null)-'companyAgentNative',
 atum.cloud_controller_assignments_pre_0442(current_setting('s.controller')::uuid,repeat('e',64),null),
 'assignments retain complete 0441 feed and cursor besides advertisement');
rollback to assignments_round3;
-- Read-only capability detection uses the existing controller credential, even
-- with no changed assignments. Invalid credentials still fail rather than look absent.
set local role service_role;
select is(atum.cloud_controller_assignments(current_setting('t5.controller')::uuid,repeat('7',64),null)->'companyAgentNative',
 '{"version":1}'::jsonb,'assignments advertise fenced native API without admission');
select is(atum.cloud_controller_assignments(current_setting('t5.controller')::uuid,repeat('7',64),9007199254740991)->'assignments',
 '[]'::jsonb,'empty incremental poll still has capability advertisement');
select throws_ok(format('select atum.cloud_controller_assignments(%L,%L,null)',current_setting('t5.controller'),repeat('0',64)),
 'P0001','matrix_denied','advertisement requires existing current assignment credential');
reset role;
select ok(not has_function_privilege('authenticated','atum.cloud_controller_assignments(uuid,text,bigint)','execute')
 and not has_function_privilege('service_role','atum.cloud_controller_assignments_pre_0442(uuid,text,bigint)','execute'),
 'advertisement adds no public or predecessor grants');
select lives_ok(format('select atum.company_private_cos_work(%L,%L,null)',
  current_setting('t5.controller'),repeat('7',64)),
  'R2 work feed returns its last ordered UUID cursor without max(uuid)');

-- Keep the remaining probes independent from the work-feed statement: an error
-- in that RPC rolls back its assignment update.
update atum_private.company_private_cos_identity_jobs set controller=current_setting('t5.controller')::uuid
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member');
select set_config('t5.executor',(select executor::text from atum_private.company_private_cos_identity_jobs
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member')),true);

savepoint r2_unbound_ready;
select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5.controller'),repeat('7',64),current_setting('t5.executor'),'custody',
  jsonb_build_object('requestId',gen_random_uuid(),'operation','ready')),
  'P0001','matrix_invalid','R2 custody is closed until C-T5 wires the existing custody authority');
rollback to r2_unbound_ready;

savepoint r2_noop_commit;
select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5.controller'),repeat('7',64),current_setting('t5.executor'),'commit',
  jsonb_build_object('requestId',gen_random_uuid(),'runId',gen_random_uuid())),
  'P0001','matrix_invalid','R2 nonexistent commit is rejected instead of acknowledged');
rollback to r2_noop_commit;

select atum.company_private_cos_identity_provisioned(
  current_setting('t5.controller')::uuid,repeat('7',64),current_setting('t5.executor')::uuid,
  jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'issuer',current_setting('t5.issuer'),'masUser','T5PRIVATECOS',
    'matrixUser','@t5-private-cos:matrix.invalid'));
select atum.company_channel_manager_assign(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.issuer'),'T5ROOMMANAGER','@t5-room-manager:matrix.invalid');
update atum_private.company_channel_manager set session_state='active',trust='active',
  session_id='T5ROOMMANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour';
select set_config('t5.room_plan',atum.company_private_cos_room_plan(
  current_setting('t5.controller')::uuid,repeat('7',64),current_setting('t5.executor')::uuid,
  jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}'))::text,true);
select is(current_setting('t5.room_plan')::jsonb->>'classification','company_private_cos',
  'R5 private room plan carries the desktop classification marker');
select is((current_setting('t5.room_plan')::jsonb#>>'{participants,0,userId}'),
  (select matrix_user from atum_private.human_matrix_users where principal=pg_temp.p('member')),
  'R5 room plan exposes only the exact pair member identity');
select is(jsonb_array_length(current_setting('t5.room_plan')::jsonb->'participants'),2,
  'R5 private room plan contains exactly the member and private CoS');
select ok(current_setting('t5.room_plan')::jsonb#>>'{roomVersion}'='11'
    and length(current_setting('t5.room_plan')::jsonb->>'roomName')>0
    and current_setting('t5.room_plan')::jsonb->'encrypted'='false'::jsonb
    and (current_setting('t5.room_plan')::jsonb#>>'{powerLevels,state_default}')::integer=100
    and (current_setting('t5.room_plan')::jsonb#>>'{powerLevels,invite}')::integer=100
    and (current_setting('t5.room_plan')::jsonb#>>'{powerLevels,kick}')::integer=100
    and (current_setting('t5.room_plan')::jsonb#>>'{powerLevels,ban}')::integer=100
    and (current_setting('t5.room_plan')::jsonb#>>'{powerLevels,redact}')::integer=100
    and not exists(select 1 from jsonb_each_text(
      current_setting('t5.room_plan')::jsonb#>'{powerLevels,events}') threshold
      where threshold.value::integer<>100),
  'R6 room plan freezes every protected state and membership threshold at manager power');
select set_config('t5.bound',atum.company_private_cos_identity_bound(
  current_setting('t5.controller')::uuid,repeat('7',64),current_setting('t5.executor')::uuid,
  jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'issuer',current_setting('t5.issuer'),'masUser','T5PRIVATECOS',
    'matrixUser','@t5-private-cos:matrix.invalid','roomId','!t5-private:matrix.invalid',
    'profileDigest',repeat('a',64)))::text,true);
select atum_private.ensure_principal_alias(current_setting('t5.company')::uuid);
select atum_private.ensure_principal_alias(pg_temp.p('member'));
select is(atum.company_private_cos_identity_bound_named(
  current_setting('t5.controller')::uuid,repeat('7',64),current_setting('t5.executor')::uuid,
  jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'issuer',current_setting('t5.issuer'),'masUser','T5PRIVATECOS',
    'matrixUser','@t5-private-cos:matrix.invalid','roomId','!t5-private:matrix.invalid',
    'profileDigest',repeat('a',64)),'Wendy')->'_handle'->>'handle',(select h from atum_private.alias_cos_candidates(atum.alias_of(current_setting('t5.company')::uuid)->>'handle',atum.alias_of(pg_temp.p('member'))->>'handle') h limit 1),
  'private CoS provisioning uses canonical company and member handles');
set constraints all immediate;
savepoint retired_private_company_handle;
update atum_private.company_workspaces set retired_at=clock_timestamp() where principal=current_setting('t5.company')::uuid;
select is((select atum_private.alias_principal_live(p) from atum.principals p join atum_private.company_private_cos_bindings b on b.agent=p.id where b.executor=current_setting('t5.executor')::uuid),false,'private CoS bound to retired company is not usable');
rollback to retired_private_company_handle;
select ok(atum.alias_directory_contacts(pg_temp.p('member'),array['@t5-private-cos:matrix.invalid'])->'contacts'->0->>'handle' is not null,'private CoS alias resolves without an assistant seat');
select is((atum.alias_directory_contacts(pg_temp.p('member'),array['@t5-private-cos:matrix.invalid'])->'contacts'->0->>'linked')::boolean,true,'paired member can resolve private CoS');
select is((atum.alias_directory_contacts(pg_temp.p('owner'),array['@t5-private-cos:matrix.invalid'])->'contacts'->0->>'linked')::boolean,false,'other company member is not linked to private CoS');
set constraints all deferred;
select ok(exists(select 1 from jsonb_array_elements(atum.company_private_cos_work(
    current_setting('t5.controller')::uuid,repeat('7',64),null)->'items') item
  where item->>'membershipIncarnation'=current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}'),
  'R4 bound pair remains in work feed while runtime/greeting work is pending');
update atum_private.company_private_cos_pairs set state='ready'
  where membership_incarnation=(current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}')::uuid;
select is(atum.company_private_cos_identity_bound(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.executor')::uuid,jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'issuer',current_setting('t5.issuer'),'masUser','T5PRIVATECOS',
    'matrixUser','@t5-private-cos:matrix.invalid','roomId','!t5-private:matrix.invalid',
    'profileDigest',repeat('a',64)))->>'state','ready',
  'R9 ready room bind replays the exact existing binding');
savepoint r10_recovery_rebind;
update atum_private.company_private_cos_pairs set state='preparing'
  where membership_incarnation=(current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}')::uuid;
update atum_private.company_private_cos_identity_jobs set state='provisioned'
  where executor=current_setting('t5.executor')::uuid;
select atum.company_private_cos_identity_bound(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.executor')::uuid,jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'issuer',current_setting('t5.issuer'),'masUser','T5PRIVATECOS',
    'matrixUser','@t5-private-cos:matrix.invalid','roomId','!t5-private:matrix.invalid',
    'profileDigest',repeat('a',64)));
select is((select state from atum_private.company_private_cos_identity_jobs
  where executor=current_setting('t5.executor')::uuid),'bound',
  'R10 recovered binding replay restores the identity job to bound');
rollback to r10_recovery_rebind;
update atum.matrix_executors set state='active',expires_at=clock_timestamp()+interval '1 hour'
  where id=current_setting('t5.executor')::uuid;
update atum_private.cloud_enrollments set state='active',trust='trusted'
  where executor=current_setting('t5.executor')::uuid;
select set_config('t5.greeting_intent',(select intent::text from atum_private.company_private_cos_greetings
  where membership_incarnation=(current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}')::uuid),true);
select set_config('t5.greeting_request',gen_random_uuid()::text,true);
select is(atum.company_private_cos_controller(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.executor')::uuid,'published',jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('t5.greeting_request')::uuid,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'intentId',current_setting('t5.greeting_intent')::uuid,'publishedEventId','$t5-greeting'))
  ->>'publishedEventId','$t5-greeting','R2 greeting publication performs one durable transition');
select is((select state||'/'||publication_count from atum_private.company_private_cos_greetings
  where intent=current_setting('t5.greeting_intent')::uuid),'published/1',
  'R2 greeting state records exactly one publication');
select is(atum.company_private_cos_controller(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.executor')::uuid,'published',jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('t5.greeting_request')::uuid,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'intentId',current_setting('t5.greeting_intent')::uuid,'publishedEventId','$t5-greeting'))
  ->>'publishedEventId','$t5-greeting','R2 greeting publication replay is idempotent');
select ok(exists(select 1 from jsonb_array_elements(atum.company_private_cos_work(
    current_setting('t5.controller')::uuid,repeat('7',64),null)->'items') item
  where item->>'membershipIncarnation'=current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}'),
  'R7 every bound ready pair remains visible after greeting and without active work');
select is(atum.company_private_cos_room_plan(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.executor')::uuid,jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}'))
  ->>'roomId','!t5-private:matrix.invalid','R7 ready room plan returns the exact bound room for resume');
select atum.company_funding_credit(current_setting('t5.company')::uuid,30000000000,
  't5-review-funds',gen_random_uuid());
insert into atum_private.cloud_dispatch_policy(singleton,model_ceiling_micro_protons,compute_seconds,aliases,active)
values(true,10317213000,120,'["default"]',true)
on conflict(singleton) do update set model_ceiling_micro_protons=excluded.model_ceiling_micro_protons,
  compute_seconds=excluded.compute_seconds,aliases=excluded.aliases,active=true;
update atum_private.company_funding_policy set enabled=true,task_limit=10317213000,compute_seconds=120,
  model_policy_digest=(select policy_digest from atum_private.matrix_model_policy where singleton)
where company=current_setting('t5.company')::uuid;

savepoint r2_fake_event;
select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5.controller'),repeat('7',64),current_setting('t5.executor'),'intake',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'executorId',current_setting('t5.executor'),'roomId','!t5-private:matrix.invalid',
    'eventId','$THIS_EVENT_DOES_NOT_EXIST')),
  'P0001','matrix_invalid','R2 SQL controller cannot accept caller-supplied intake facts');
rollback to r2_fake_event;

create function pg_temp.t5_intake(p_event text) returns jsonb language sql as $$
  select atum.company_private_cos_intake(current_setting('t5.controller')::uuid,repeat('7',64),
    jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
      'executorId',current_setting('t5.executor')::uuid,'roomId','!t5-private:matrix.invalid','eventId',p_event),
    jsonb_build_object('schemaVersion',1,'companyId',current_setting('t5.company'),
      'memberPrincipal',pg_temp.p('member'),'membershipIncarnation',
        current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
      'membershipEpoch',1,'authorityEpoch',1,'contextEpoch',1,'homeGeneration',1,
      'roomId','!t5-private:matrix.invalid','eventId',p_event,'threadRootEventId',p_event,
      'senderPrincipal',pg_temp.p('member'),'senderUserId',(select matrix_user
        from atum_private.human_matrix_users where principal=pg_temp.p('member')),
      'agentPrincipal',(select agent from atum_private.company_private_cos_identity_jobs
        where executor=current_setting('t5.executor')::uuid),
      'agentUserId','@t5-private-cos:matrix.invalid','eventType','m.room.message','messageType','m.text',
      'original',true,'mentionedAgent',true,'observedStreamPosition',10,'factsStreamPosition',10))
$$;
create function pg_temp.t5_claim_and_reserve(p_event text) returns jsonb language plpgsql as $$
declare intake jsonb;task_id uuid;ceiling bigint;duration integer;result_value jsonb;
begin
  intake:=pg_temp.t5_intake(p_event);task_id:=(intake->>'taskId')::uuid;
  update atum_private.company_ai_runs set state='claimed' where task=task_id;
  select least(p.task_limit,d.model_ceiling_micro_protons),least(p.compute_seconds,d.compute_seconds)
    into ceiling,duration from atum_private.company_funding_policy p
    join atum_private.cloud_dispatch_policy d on d.singleton and d.active
    where p.company=current_setting('t5.company')::uuid;
  result_value:=atum.company_funding_reserve_v2(task_id,ceiling,duration);
  return jsonb_build_object('taskId',task_id,'funding',result_value);
end $$;

savepoint r4_shared_home_outbox;
select set_config('t5.holder',gen_random_uuid()::text,true);
select set_config('t5.lease_token',replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-',''),true);
insert into atum_private.company_ai_leases(
  executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at)
values(current_setting('t5.executor')::uuid,1,1,current_setting('t5.holder')::uuid,
  current_setting('t5.lease_token'),1,clock_timestamp(),clock_timestamp()+interval '5 minutes');
select set_config('t5.storage_run',pg_temp.t5_intake('$t5-storage-authority')::text,true);
select set_config('t5.storage_dispatch',atum.company_private_cos_controller(
  current_setting('t5.controller')::uuid,repeat('7',64),current_setting('t5.executor')::uuid,'dispatched',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'taskId',current_setting('t5.storage_run')::jsonb->>'taskId',
    'seq',current_setting('t5.storage_run')::jsonb->'seq',
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'authorityEpoch',1,'contextEpoch',1,'homeGeneration',1,'profileDigest',repeat('a',64),
    'holderId',current_setting('t5.holder')::uuid,'homeEpoch',1,
    'leaseToken',current_setting('t5.lease_token')))::text,true);
select set_config('t5.grant_digest',encode(extensions.digest(convert_to(
  current_setting('t5.storage_dispatch')::jsonb->>'token','utf8'),'sha256'),'hex'),true);
select throws_ok(format('select atum.cloud_model_grant_check(%L,%L,%L)',
  current_setting('t5.grant_digest'),current_setting('t5.controller'),repeat('0',64)),
  'P0001','matrix_denied','R5 private grant refuses a bogus controller credential');
insert into atum_private.cloud_controller_credentials(controller,digest,retired_at)
values(current_setting('t5.controller')::uuid,repeat('8',64),clock_timestamp());
select throws_ok(format('select atum.cloud_model_grant_check(%L,%L,%L)',
  current_setting('t5.grant_digest'),current_setting('t5.controller'),repeat('8',64)),
  'P0001','matrix_denied','R5 private grant refuses a retired controller credential');
select is(atum.cloud_model_grant_check(current_setting('t5.grant_digest'),
  current_setting('t5.controller')::uuid,repeat('7',64))->>'state','active',
  'R5 private grant accepts only the current controller credential');

select set_config('fp.legacy',atum.cloud_model_grant_check(current_setting('t5.grant_digest'),
 current_setting('t5.controller')::uuid,repeat('7',64))::text,true);
select is(current_setting('fp.legacy')::jsonb->>'grantProfile','atum.company-private-cos/1','legacy dispatch retains v1');
create function pg_temp.fp_dispatch(p_holder uuid) returns jsonb language sql as $$
 select atum.company_agent_native_dispatch(current_setting('t5.controller')::uuid,repeat('7',64),
 current_setting('t5.executor')::uuid,(current_setting('t5.storage_run')::jsonb->>'taskId')::uuid,p_holder)
$$;
create function pg_temp.fp_home(p_input jsonb) returns jsonb language sql as $$
 select atum.company_agent_home(current_setting('t5.controller')::uuid,repeat('7',64),
 current_setting('t5.executor')::uuid,p_input)
$$;
grant execute on function pg_temp.fp_dispatch(uuid),pg_temp.fp_home(jsonb) to service_role;
set local role service_role;
select set_config('fp.dispatch',pg_temp.fp_dispatch(current_setting('t5.holder')::uuid)::text,true);
reset role;
select set_config('pc.dispatch',current_setting('fp.dispatch'),true);
select set_config('pc.body',jsonb_build_object('schemaVersion',1,
 'companyId',d#>'{binding,owner,companyId}','agentPrincipal',d#>'{binding,agentPrincipal}',
 'audience',case when d#>>'{binding,audience,kind}'='channel' then
 jsonb_build_object('kind','channel','channelId',d#>'{binding,audience,channelId}') else
 jsonb_build_object('kind','private','memberPrincipal',d#>'{binding,audience,memberPrincipal}',
 'membershipIncarnation',d#>'{binding,audience,membershipIncarnation}') end,
 'roomId',d#>'{binding,audience,roomId}','threadRootEventId',d#>'{session,threadRootEventId}',
 'taskId',d->'taskId','invocationId',d->'invocationId',
 'triggerEventId',(select trigger_event from atum_private.company_ai_runs where task=(d->>'taskId')::uuid),
 'disclosureEpoch',d#>'{binding,audience,disclosureEpoch}',
 'leaseToken',d#>'{lease,leaseToken}','leaseGeneration',d#>'{lease,leaseGeneration}')::text,true)
 from (select current_setting('pc.dispatch')::jsonb d) v;
create function pg_temp.pc(body jsonb) returns jsonb language sql as $$
 select atum.company_agent_presentation_cleanup(current_setting('t5.controller')::uuid,repeat('7',64),
 current_setting('t5.executor')::uuid,body)
$$;
grant execute on function pg_temp.pc(jsonb) to service_role;
select is(pg_temp.pc(current_setting('pc.body')::jsonb)->>'reason','task_not_terminal','running turn denied');
select atum.company_private_cos_stop(pg_temp.p('member'),
 current_setting('t5.company')::uuid,(current_setting('pc.body')::jsonb->>'taskId')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid()));
create temp table pc_money as select count(*) n from ledger.operations;
set local role service_role;
select is(pg_temp.pc(current_setting('pc.body')::jsonb)->>'allowed','true','own cleanup allowed after real Stop');
select is(pg_temp.pc(current_setting('pc.body')::jsonb),pg_temp.pc(current_setting('pc.body')::jsonb),'idempotent decision');
reset role;
select is((select count(*) from ledger.operations),(select n from pc_money),'cleanup has no ledger diff');
select is((select state from atum_private.company_ai_runs where task=(current_setting('pc.body')::jsonb->>'taskId')::uuid),'stopped','cleanup does not change stopped task');
select is(pg_temp.pc(current_setting('pc.body')::jsonb||jsonb_build_object(k,v))->>'allowed','false','wrong '||k||' denied')
 from (values ('companyId',to_jsonb(gen_random_uuid())),('agentPrincipal',to_jsonb(gen_random_uuid())),
 ('roomId','"!other:matrix.invalid"'::jsonb),('threadRootEventId','"$other"'::jsonb),
 ('taskId',to_jsonb(gen_random_uuid())),('invocationId',to_jsonb(gen_random_uuid())),
 ('triggerEventId','"$other"'::jsonb),('leaseToken',to_jsonb(repeat('x',43))),('leaseGeneration','99'::jsonb)) t(k,v);
select ok(not has_function_privilege('anon','atum.company_agent_presentation_cleanup(uuid,text,uuid,jsonb)','execute')
 and not has_function_privilege('authenticated','atum.company_agent_presentation_cleanup(uuid,text,uuid,jsonb)','execute')
 and not has_function_privilege('ledger_service','atum.company_agent_presentation_cleanup(uuid,text,uuid,jsonb)','execute'),'outsider member ledger cannot call');
select throws_ok(format('select atum.company_agent_presentation_cleanup(%L,%L,%L,%L)',
 current_setting('t5.controller'),repeat('0',64),current_setting('t5.executor'),current_setting('pc.body')),
 '42501','matrix_denied','outsider credential denied');
select is(atum.company_agent_presentation_cleanup(current_setting('t5.controller')::uuid,repeat('7',64),gen_random_uuid(),current_setting('pc.body')::jsonb)->>'allowed','false','other executor denied');
savepoint changed_epoch;
update atum_private.company_agent_audiences set disclosure_epoch=disclosure_epoch+1
 where home=(current_setting('pc.dispatch')::jsonb#>>'{lease,homeId}')::uuid;
select pg_temp.pc(current_setting('pc.body')::jsonb)->>'reason' as cleanup_result \gset
rollback to changed_epoch;
select is(:'cleanup_result'::text,'disclosure_stale','earlier epoch cleanup denied by frozen current-scope requirement');
savepoint expired_work;
update atum_private.company_agent_home_leases set expires_at=clock_timestamp()-interval '1 hour',state='released'
 where home=(current_setting('pc.dispatch')::jsonb#>>'{lease,homeId}')::uuid;
select pg_temp.pc(current_setting('pc.body')::jsonb)->>'allowed' as cleanup_result \gset
rollback to expired_work;
select is(:'cleanup_result'::text,'true','released expired work lease is not cleanup authority');
savepoint stale_incarnation;
update atum_private.company_memberships set admission_epoch=admission_epoch+1
 where company=current_setting('t5.company')::uuid and member=pg_temp.p('member');
select pg_temp.pc(current_setting('pc.body')::jsonb)->>'allowed' as cleanup_result \gset
rollback to stale_incarnation;
select is(:'cleanup_result'::text,'false','stale private membership incarnation denied');
select is(pg_temp.pc(current_setting('pc.body')::jsonb||jsonb_build_object('audience',
 (current_setting('pc.body')::jsonb->'audience')||jsonb_build_object('membershipIncarnation',gen_random_uuid())))->>'allowed','false','different private incarnation denied');
select * from finish();
rollback;
