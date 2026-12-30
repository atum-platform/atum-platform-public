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
    and current_setting('t5.room_plan')::jsonb->>'roomName'='Chief of Staff'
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
select set_config('t5.home_commit',gen_random_uuid()::text,true);
select is(atum.company_private_cos_controller(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.executor')::uuid,'commit',jsonb_build_object('schemaVersion',1,
    'requestId',gen_random_uuid(),'taskId',current_setting('t5.storage_run')::jsonb->>'taskId',
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'authorityEpoch',1,'contextEpoch',1,'homeGeneration',1,'profileDigest',repeat('a',64),
    'holderId',current_setting('t5.holder')::uuid,'homeEpoch',1,
    'leaseToken',current_setting('t5.lease_token'),'homeCommitId',current_setting('t5.home_commit')::uuid,
    'leaseGeneration',1,'expectedGeneration',0,'home',jsonb_build_object('generation',1,
      'manifestKey','v1/'||current_setting('t5.company')||'/'||
        (select agent from atum_private.company_private_cos_identity_jobs
          where executor=current_setting('t5.executor')::uuid)::text||'/generations/1.manifest',
      'manifestSha256',repeat('1',64),'sizeBytes',123,'imageDigest','sha256:'||repeat('2',64),
      'configDigest','sha256:'||repeat('3',64),'quiesced',true)))->>'homeGeneration','1',
  'R4 private commit advances the existing cloud home authority');
select set_config('t5.outbox',gen_random_uuid()::text,true);
select set_config('t5.outbox_result',atum.company_private_cos_controller(
  current_setting('t5.controller')::uuid,repeat('7',64),current_setting('t5.executor')::uuid,'outbox',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'taskId',current_setting('t5.storage_run')::jsonb->>'taskId',
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'authorityEpoch',1,'contextEpoch',1,'homeGeneration',1,'profileDigest',repeat('a',64),
    'holderId',current_setting('t5.holder')::uuid,'homeEpoch',1,
    'leaseToken',current_setting('t5.lease_token'),'leaseGeneration',1,
    'outbox',jsonb_build_object('outboxId',current_setting('t5.outbox')::uuid,'kind','answer',
      'bodySha256',repeat('4',64),'bodyKey','v1/'||current_setting('t5.company')||'/'||
        (select agent from atum_private.company_private_cos_identity_jobs
          where executor=current_setting('t5.executor')::uuid)::text||'/outbox/'||current_setting('t5.outbox'))))::text,true);
select is((select o.state||'/'||m.state from atum_private.cloud_agent_outbox o
  join atum_private.company_ai_outbox_commits m on m.outbox=o.outbox_id
  where o.outbox_id=current_setting('t5.outbox')::uuid),'committed/committed',
  'R4 private output enters the existing cloud and Company AI outbox authorities');
select is(atum.company_private_cos_controller(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.executor')::uuid,'published',jsonb_build_object('schemaVersion',1,
    'requestId',gen_random_uuid(),'taskId',current_setting('t5.storage_run')::jsonb->>'taskId',
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'authorityEpoch',1,'contextEpoch',1,'homeGeneration',1,'profileDigest',repeat('a',64),
    'holderId',current_setting('t5.holder')::uuid,'homeEpoch',1,
    'leaseToken',current_setting('t5.lease_token'),'outboxId',current_setting('t5.outbox')::uuid,
    'transactionId',current_setting('t5.outbox_result')::jsonb->>'transactionId',
    'eventId','$t5-storage-published','recovering',false))->>'eventId','$t5-storage-published',
  'R4 private publication transitions the existing outbox authority');
rollback to r4_shared_home_outbox;

select set_config('t5.metered',pg_temp.t5_claim_and_reserve('$t5-metered')::text,true);
select is((select scope_kind from atum_private.company_funding_reservations
  where task=(current_setting('t5.metered')::jsonb->>'taskId')::uuid),'company_private_cos',
  'R2 private work uses the canonical Company AI funding reservation table');
select is((select compute_billing_version from atum.cloud_admission_reservations c
  join atum_private.company_funding_reservations f on f.cloud_admission_reservation=c.id
  where f.task=(current_setting('t5.metered')::jsonb->>'taskId')::uuid),1::smallint,
  'R2 private reserve captures P3 compute rate and combined ceiling authority');
select set_config('t5.admission',(select cloud_admission_reservation::text
  from atum_private.company_funding_reservations
  where task=(current_setting('t5.metered')::jsonb->>'taskId')::uuid),true);
select is(atum.cloud_admission_model_reserve(current_setting('t5.admission')::uuid,
  't5-model-call','default',1000000)->>'state','reserved',
  'R2 private model call is a child of the canonical cloud admission');
select atum.cloud_admission_charge(current_setting('t5.admission')::uuid,'t5-model-call',500000);
select set_config('t5.settled',atum.company_private_cos_controller(
  current_setting('t5.controller')::uuid,repeat('7',64),current_setting('t5.executor')::uuid,'receipt',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'taskId',current_setting('t5.metered')::jsonb->>'taskId','outcome','answered','computeSeconds',10))::text,true);
select ok((select charged>500000 from atum_private.company_funding_reservations
  where task=(current_setting('t5.metered')::jsonb->>'taskId')::uuid),
  'R2 private settlement derives model actual plus P3 compute instead of trusting a charge');
select is((select count(*) from ledger.usage_lines where source_reference=
  'cloud_turn:'||current_setting('t5.admission')),1::bigint,
  'R2 private settlement records the canonical P3 compute usage line');
select is((select company_used from atum_private.company_funding_usage_0395(
    current_setting('t5.company')::uuid,pg_temp.p('member'))),
  (select charged from atum_private.company_funding_reservations
    where task=(current_setting('t5.metered')::jsonb->>'taskId')::uuid),
  'R2 shared-first admission calculation counts existing private usage');
savepoint r2_channel_first_usage;
update atum_private.company_funding_reservations set scope_kind='company_channel',
  membership_incarnation=null,channel=(select id from atum_private.company_channels
    where company=current_setting('t5.company')::uuid and system_key='default'),
  channel_admission_generation=1
  where task=(current_setting('t5.metered')::jsonb->>'taskId')::uuid;
select is((select company_used from atum_private.company_funding_usage_0395(
    current_setting('t5.company')::uuid,pg_temp.p('member'))),
  (select charged from atum_private.company_funding_reservations
    where task=(current_setting('t5.metered')::jsonb->>'taskId')::uuid),
  'R2 private-first admission calculation counts existing company-channel usage');
rollback to r2_channel_first_usage;

savepoint r2_leave_release;
insert into atum_private.company_private_cos_allowances(company,member,allowance_micro_protons,updated_by)
values(current_setting('t5.company')::uuid,pg_temp.p('member'),90000000000,pg_temp.p('owner'))
on conflict(company,member) do update set allowance_micro_protons=excluded.allowance_micro_protons;
select set_config('t5.leave_reserved',pg_temp.t5_claim_and_reserve('$t5-leave-reserved')::text,true);
select set_config('t5.leave_hold',(select hold::text from atum_private.company_funding_reservations
  where task=(current_setting('t5.leave_reserved')::jsonb->>'taskId')::uuid),true);
update atum_private.company_memberships set state='removed',accepted_at=null
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member');
select is((select state from ledger.holds where id=current_setting('t5.leave_hold')::uuid),'settled',
  'R2 leave releases an undispatched private hold immediately');
select is((select charged from ledger.holds where id=current_setting('t5.leave_hold')::uuid),0::bigint,
  'R2 leave release charges zero');
rollback to r2_leave_release;

savepoint r2_leave_finalize;
insert into atum_private.company_private_cos_allowances(company,member,allowance_micro_protons,updated_by)
values(current_setting('t5.company')::uuid,pg_temp.p('member'),90000000000,pg_temp.p('owner'))
on conflict(company,member) do update set allowance_micro_protons=excluded.allowance_micro_protons;
select set_config('t5.leave_dispatched',pg_temp.t5_claim_and_reserve('$t5-leave-dispatched')::text,true);
update atum_private.company_ai_runs set state='dispatched'
  where task=(current_setting('t5.leave_dispatched')::jsonb->>'taskId')::uuid;
select set_config('t5.leave_dispatched_hold',(select hold::text from atum_private.company_funding_reservations
  where task=(current_setting('t5.leave_dispatched')::jsonb->>'taskId')::uuid),true);
update atum_private.company_memberships set state='removed',accepted_at=null
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member');
select is((select state from ledger.holds where id=current_setting('t5.leave_dispatched_hold')::uuid),'open',
  'R2 leave preserves only the dispatched reconciliation hold');
select lives_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5.controller'),repeat('7',64),current_setting('t5.executor'),'receipt',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'taskId',current_setting('t5.leave_dispatched')::jsonb->>'taskId','outcome','failed','computeSeconds',10)),
  'R2 retired pair permits narrow financial finalization');
select is((select state from ledger.holds where id=current_setting('t5.leave_dispatched_hold')::uuid),'settled',
  'R2 post-leave final receipt closes the hold');
select is((select charged from ledger.holds where id=current_setting('t5.leave_dispatched_hold')::uuid),0::bigint,
  'R2 failed post-leave finalization charges zero model and compute');
rollback to r2_leave_finalize;

savepoint r2_purge_witness;
update atum_private.company_private_cos_pairs set state='retired',greeting_state='retired',
  retired_at=statement_timestamp()-interval '31 days',purge_at=statement_timestamp()-interval '1 day'
  where membership_incarnation=(current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}')::uuid;
select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5.controller'),repeat('7',64),current_setting('t5.executor'),'purge',
  jsonb_build_object('requestId',gen_random_uuid())),
  'P0001','matrix_invalid','R2 purge refuses omitted deletion witnesses');
select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5.controller'),repeat('7',64),current_setting('t5.executor'),'purge',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'homeId',(select home from atum_private.company_private_cos_identity_jobs
      where executor=current_setting('t5.executor')::uuid),'eraseEpoch',1,
    'homeDeleted',null,'memoryDeleted',true)),
  'P0001','matrix_invalid','R2 purge refuses null deletion witnesses');
select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5.controller'),repeat('7',64),current_setting('t5.executor'),'purge',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'membershipIncarnation',current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}',
    'homeId',(select home from atum_private.company_private_cos_identity_jobs
      where executor=current_setting('t5.executor')::uuid),'eraseEpoch',1,
    'homeDeleted',false,'memoryDeleted',true)),
  'P0001','matrix_invalid','R2 purge refuses false deletion witnesses');
select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5.controller'),repeat('7',64),current_setting('t5.executor'),'purge',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'membershipIncarnation',gen_random_uuid(),'homeId',gen_random_uuid(),'eraseEpoch',999,
    'homeDeleted',true,'memoryDeleted',true)),
  'P0001','matrix_invalid','R2 legacy controller deletion assertions cannot select any incarnation or home');
select is(atum.alias_lookup(atum.alias_of((select principal from atum.matrix_agents where matrix_user='@t5-private-cos:matrix.invalid'))->>'handle')->>'state','unavailable','retired private CoS keeps alias but no longer resolves');
select is((select state from atum_private.company_private_cos_pairs
  where membership_incarnation=(current_setting('t5.first')::jsonb#>>'{pair,membershipIncarnation}')::uuid),
  'retired','R2 controller assertions alone leave the exact incarnation retired');
rollback to r2_purge_witness;

select set_config('t5.budget',gen_random_uuid()::text,true);
select is(atum.company_private_cos_budget_configure(pg_temp.p('owner'),
  current_setting('t5.company')::uuid,jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('t5.budget')::uuid,'memberPrincipal',pg_temp.p('member'),
    'expectedRevision',1,'allowanceMicroProtons',5000000))->>'revision','2',
  'an admin can set one finite member allowance with CAS');
select is(atum.company_private_cos_budget_configure(pg_temp.p('owner'),
  current_setting('t5.company')::uuid,jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('t5.budget')::uuid,'memberPrincipal',pg_temp.p('member'),
    'expectedRevision',1,'allowanceMicroProtons',5000000))->>'allowanceMicroProtons','5000000',
  'budget replay moves no revision');
select throws_ok(format('select atum.company_private_cos_budget_configure(%L,%L,%L)',pg_temp.p('member'),
  current_setting('t5.company'),jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'memberPrincipal',pg_temp.p('member'),'expectedRevision',2,'allowanceMicroProtons',1)),
  'P0001','matrix_denied','ordinary members cannot administer allowances');
select throws_ok(format('select atum.company_private_cos_spend(%L,%L,current_date)',pg_temp.p('member'),
  current_setting('t5.company')),'P0001','matrix_denied','members cannot read admin aggregates');
select is(jsonb_array_length(atum.company_private_cos_spend(pg_temp.p('owner'),
  current_setting('t5.company')::uuid,current_date)->'totals'),1,
  'admin spend aggregates the private run by member');
select ok(not (atum.company_private_cos_spend(pg_temp.p('owner'),
  current_setting('t5.company')::uuid,current_date)->'totals'->0)
    ?| array['prompt','answer','roomId','eventId','taskTitle','toolArgs','reasoning'],
  'admin spend remains content-free after a metered run');

select set_config('t5.old_inc',(select membership_incarnation::text
  from atum_private.company_private_cos_pairs where company=current_setting('t5.company')::uuid
    and member=pg_temp.p('member') and state in ('uncreated','preparing','ready')),true);
update atum_private.company_memberships set state='removed',accepted_at=null
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member');
select is((select state from atum_private.company_private_cos_pairs
  where membership_incarnation=current_setting('t5.old_inc')::uuid),'retired',
  'leave retires the private CoS immediately');
select is((select purge_at-retired_at from atum_private.company_private_cos_pairs
  where membership_incarnation=current_setting('t5.old_inc')::uuid),interval '30 days',
  'retired private content has an exact 30-day purge deadline');
select throws_ok(format('select atum.company_private_cos_read(%L,%L)',pg_temp.p('member'),
  current_setting('t5.company')),'P0001','matrix_denied','leave revokes own-view immediately');
select is((select state from atum_private.company_private_cos_identity_jobs
  where membership_incarnation=current_setting('t5.old_inc')::uuid),'retired',
  'leave fences queued identity work');
select is(jsonb_array_length(atum.company_private_cos_work(current_setting('t5.controller')::uuid,
  repeat('7',64),null)->'teardown'),1,'R7 retired bound pair remains in teardown work');
select is(atum.company_private_cos_teardown_plan(current_setting('t5.controller')::uuid,repeat('7',64),
  current_setting('t5.executor')::uuid,jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5.old_inc')::uuid))->>'state','complete',
  'R7 teardown without a provider session completes through the existing revoke authority');
select is(jsonb_array_length(atum.company_private_cos_work(current_setting('t5.controller')::uuid,
  repeat('7',64),null)->'teardown'),0,'R7 completed teardown leaves the work feed');

update atum_private.company_memberships set state='active',accepted_at=clock_timestamp(),admission_epoch=2
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member');
select isnt((select membership_incarnation::text from atum_private.company_private_cos_pairs
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member')
    and state='uncreated'),current_setting('t5.old_inc'),
  'rejoin creates a fresh immutable incarnation');
select is((select count(*)::text from atum_private.company_private_cos_identity_jobs
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member')
    and state<>'retired'),'0','rejoin does not restore or eagerly recreate the old agent');
select throws_ok(format('select atum.company_private_cos_receipt(%L,%L,%L)',pg_temp.p('member'),
  current_setting('t5.company'),current_setting('t5.metered')::jsonb->>'taskId'),
  'P0001','matrix_denied','R2 rejoin cannot read an old-incarnation operational receipt');
select is((select count(*)::text from atum_private.company_private_cos_greetings
  where company=current_setting('t5.company')::uuid and member=pg_temp.p('member')),'2',
  'each membership incarnation owns exactly one deterministic greeting intent');

select * from finish();
rollback;
