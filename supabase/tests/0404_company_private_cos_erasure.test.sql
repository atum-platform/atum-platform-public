begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(has_function_privilege('service_role','atum.company_private_cos_erasure_claim(uuid,integer)','execute')
  and has_function_privilege('service_role','atum.company_private_cos_erasure_worker(uuid,jsonb)','execute')
  and not has_function_privilege('authenticated','atum.company_private_cos_erasure_claim(uuid,integer)','execute')
  and not has_table_privilege('service_role','atum_private.company_private_cos_erasure_intents','select,insert,update,delete'),
  'erasure storage is reachable only through narrow trusted RPCs');
-- The production-shaped history intentionally omitted the ledger operator.
-- A temporary no-grants role makes the boundary assertions comparable.
do $$ begin
 if not exists(select 1 from pg_roles where rolname='ledger_operator') then
   create role ledger_operator nologin;
 end if;
end $$;
select ok(to_regprocedure('atum.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)') is null
    and to_regprocedure('atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)') is not null
    and not has_function_privilege('ledger_operator',
      'atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)','execute')
    and not has_function_privilege('service_role',
      'atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)','execute')
    and not has_function_privilege('authenticated',
      'atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)','execute'),
  'legacy controller predecessor is private and executable by no API or ledger role');
select ok(not exists(select 1 from pg_proc p
    cross join lateral aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) acl
    where p.oid='atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)'::regprocedure
      and acl.privilege_type='EXECUTE' and acl.grantee<>p.proowner),
  'legacy predecessor ACL grants execute to no role or PUBLIC beyond its owner');
-- The CI session owns the role but is not a member; join it for this rolled-back transaction only (0190 pattern).
grant ledger_operator to current_user;
set local role ledger_operator;
-- pgTAP lives in a schema ledger_operator cannot use: capture the outcome under the role,
-- assert after reset (0190 pattern).
do $legacy$ begin
  perform atum_private.company_private_cos_controller_pre_0404(
    gen_random_uuid(),repeat('0',64),gen_random_uuid(),'erase','{}'::jsonb);
  perform set_config('t5e.legacy_call','succeeded',true);
exception when others then perform set_config('t5e.legacy_call',sqlstate,true);
end $legacy$;
reset role;
select is(current_setting('t5e.legacy_call'),'42501',
  'ledger_operator cannot directly invoke the legacy erase/purge controller');

select set_config('t5e.issuer','https://private-cos-erasure.test/'||gen_random_uuid(),true);
create temp table t5e_people(name text primary key,id uuid) on commit drop;
insert into t5e_people select n,(atum.matrix_resolve_principal(
  current_setting('t5e.issuer'),'t5e'||n||replace(gen_random_uuid()::text,'-',''))->>'principal')::uuid
  from unnest(array['owner','member']) n;
create function pg_temp.p(text) returns uuid language sql as $$
  select id from t5e_people where name=$1
$$;
select atum.matrix_human_user_record(pg_temp.p('member'),current_setting('t5e.issuer'),
  (select subject from atum.principal_identities where principal=pg_temp.p('member')
    and issuer=current_setting('t5e.issuer')),'@t5e_member:matrix.invalid');
select set_config('t5e.company',atum.company_workspace_command_v11(pg_temp.p('owner'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','T5 erasure'))#>>'{company,id}',true);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('t5e.company')::uuid,pg_temp.p('member'),'member','active',
  pg_temp.p('owner'),clock_timestamp(),1);
select set_config('t5e.ensure',atum.company_private_cos_ensure(pg_temp.p('member'),
  current_setting('t5e.company')::uuid,jsonb_build_object('schemaVersion',1,
    'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'))::text,true);
select set_config('t5e.incarnation',current_setting('t5e.ensure')::jsonb#>>'{pair,membershipIncarnation}',true);
select set_config('t5e.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('t5e.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('t5e.controller')::uuid,repeat('8',64));
update atum_private.company_private_cos_identity_jobs set controller=current_setting('t5e.controller')::uuid
  where membership_incarnation=current_setting('t5e.incarnation')::uuid;
select set_config('t5e.executor',(select executor::text from atum_private.company_private_cos_identity_jobs
  where membership_incarnation=current_setting('t5e.incarnation')::uuid),true);
select atum.company_private_cos_identity_provisioned(
  current_setting('t5e.controller')::uuid,repeat('8',64),current_setting('t5e.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'membershipIncarnation',current_setting('t5e.incarnation'),
    'issuer',current_setting('t5e.issuer'),'masUser','T5ERASURE','matrixUser','@t5e-private:matrix.invalid'));
select atum.company_channel_manager_assign(current_setting('t5e.controller')::uuid,repeat('8',64),
  current_setting('t5e.issuer'),'T5ERASUREMANAGER','@t5e-manager:matrix.invalid');
update atum_private.company_channel_manager set session_state='active',trust='active',
  session_id='T5ERASUREMANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour';
select atum.company_private_cos_room_plan(current_setting('t5e.controller')::uuid,repeat('8',64),
  current_setting('t5e.executor')::uuid,jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5e.incarnation')));
select atum.company_private_cos_identity_bound(current_setting('t5e.controller')::uuid,repeat('8',64),
  current_setting('t5e.executor')::uuid,jsonb_build_object('schemaVersion',1,
    'membershipIncarnation',current_setting('t5e.incarnation'),'issuer',current_setting('t5e.issuer'),
    'masUser','T5ERASURE','matrixUser','@t5e-private:matrix.invalid','roomId','!t5e-private:matrix.invalid',
    'profileDigest',repeat('a',64)));
update atum_private.company_private_cos_pairs set state='ready'
  where membership_incarnation=current_setting('t5e.incarnation')::uuid;

select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5e.controller'),repeat('8',64),current_setting('t5e.executor'),'erasure',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','observe',
    'membershipIncarnation',current_setting('t5e.incarnation'),'homeId',(select home
      from atum_private.company_private_cos_identity_jobs where executor=current_setting('t5e.executor')::uuid))),
  'P0001','matrix_denied','not-due erasure authorization is refused');

\if :{?d2_early_purge}
select set_config('t5e.deletion',gen_random_uuid()::text,true);
insert into atum_private.account_deletion_requests(id,principal,idempotency_key,body_digest,recovery_bearer_hash,
 status_token_hash,mas_subject,completes_by,apple_code_presented)
 select current_setting('t5e.deletion')::uuid,pg_temp.p('member'),'t5e-erasure',repeat('a',64),
 repeat('c',64),repeat('b',64),subject,clock_timestamp()+interval '29 days',false
 from atum.principal_identities where principal=pg_temp.p('member');
update atum.principals set state='deleting' where id=pg_temp.p('member');
select atum.account_deletion_confirm_lock(current_setting('t5e.deletion')::uuid,repeat('b',64));
update atum_private.company_private_cos_pairs set state='retired',greeting_state='retired',
 retired_at=statement_timestamp(),purge_at=statement_timestamp()+interval '30 days'
 where membership_incarnation=current_setting('t5e.incarnation')::uuid;
select atum_private.account_deletion_operator_authorize_cos(current_setting('t5e.deletion')::uuid,
 'd2-verification',current_setting('t5e.incarnation')::uuid,'d2-test-legal-gate');
select is(atum.company_private_cos_work(current_setting('t5e.controller')::uuid,repeat('8',64),null)
 #>>'{purge,0,membershipIncarnation}',current_setting('t5e.incarnation'),
 'the existing controller discovers the exact gated pair early');
\elif :{?d2_deletion_schedule}
-- 0586: ordinary deletion schedule with no early-purge approval.
select is(atum_private.account_deletion_cos_verification_margin(),interval '14 days',
 'the verification margin is 14 days');
select is(atum_private.account_deletion_cos_due_at('2027-01-02 00:00+00','2027-02-01 00:00+00','2027-01-31 00:00+00'),
 '2027-01-17 00:00+00'::timestamptz,'a retirement after acceptance is due at the deadline minus the margin');
select is(atum_private.account_deletion_cos_due_at('2026-11-01 00:00+00','2026-12-01 00:00+00','2027-01-31 00:00+00'),
 '2026-12-01 00:00+00'::timestamptz,'an earlier ordinary 30-day hold keeps its own due date');
select is(atum_private.account_deletion_cos_due_at('2027-01-25 00:00+00','2027-02-24 00:00+00','2027-01-31 00:00+00'),
 '2027-01-25 00:00+00'::timestamptz,'a late retirement is due immediately, never before retirement');
select set_config('t5e.deletion',gen_random_uuid()::text,true);
insert into atum_private.account_deletion_requests(id,principal,idempotency_key,body_digest,recovery_bearer_hash,
 status_token_hash,mas_subject,completes_by,apple_code_presented)
 select current_setting('t5e.deletion')::uuid,pg_temp.p('member'),'t5e-schedule',repeat('a',64),
 repeat('c',64),repeat('b',64),subject,clock_timestamp()+interval '29 days',false
 from atum.principal_identities where principal=pg_temp.p('member');
update atum.principals set state='deleting' where id=pg_temp.p('member');
select atum.account_deletion_confirm_lock(current_setting('t5e.deletion')::uuid,repeat('b',64));
update atum_private.company_private_cos_pairs set state='retired',greeting_state='retired',
 retired_at=statement_timestamp(),purge_at=statement_timestamp()+interval '30 days'
 where membership_incarnation=current_setting('t5e.incarnation')::uuid;
select is((select count(*)::integer from atum_private.account_deletion_cos_approvals),0,
 'no early-purge approval exists');
select is(jsonb_array_length(atum.company_private_cos_work(current_setting('t5e.controller')::uuid,repeat('8',64),null)
 ->'purge'),0,'a fresh acceptance is not yet due under the bounded schedule');
select ok((select s.due_at=r.completes_by-interval '14 days' and s.due_at<s.hold_until
   and s.verify_by=r.completes_by-interval '7 days'
 from atum_private.account_deletion_operator_cos_schedule(current_setting('t5e.deletion')::uuid) s
 join atum_private.account_deletion_requests r on r.id=current_setting('t5e.deletion')::uuid
 where s.pair=current_setting('t5e.incarnation')::uuid),
 'the operator schedule bounds the due date by the deadline minus the margin');
select is((select s.overdue from atum_private.account_deletion_operator_cos_schedule(current_setting('t5e.deletion')::uuid) s
 where s.pair=current_setting('t5e.incarnation')::uuid),'{}'::text[],'a fresh acceptance raises no overdue signal');
-- Each schedule input has its own deadline, distinct from backup verification.
-- Deadline 2027-01-31: schedule_by 2027-01-17, verify_by 2027-01-24.
select is(atum_private.account_deletion_cos_overdue('2027-01-31 00:00+00',null,null,null,null,null,null,
  '2027-01-17 00:00+00'),array['mas_confirmation','retirement'],
 'an unconfirmed request and an unretired pair are overdue at the deadline minus the margin');
select is(atum_private.account_deletion_cos_overdue('2027-01-31 00:00+00','2027-01-01 00:00+00',null,null,null,null,null,
  '2027-01-16 23:59+00'),'{}'::text[],'nothing is overdue before the deadline minus the margin');
select is(atum_private.account_deletion_cos_overdue('2027-01-31 00:00+00','2027-01-01 00:00+00',
  '2027-01-02 00:00+00','2027-02-01 00:00+00',null,null,null,'2027-01-18 00:00+00'),array['local_cleanup'],
 'local cleanup is overdue one day after the bounded due date');
select is(atum_private.account_deletion_cos_overdue('2027-01-31 00:00+00','2027-01-01 00:00+00',
  '2027-01-02 00:00+00','2027-02-01 00:00+00','2027-01-17 06:00+00','overdue',null,'2027-01-20 00:00+00'),
 array['backup_verification'],'an overdue backup is its own signal');
select is(atum_private.account_deletion_cos_overdue('2027-01-31 00:00+00','2027-01-01 00:00+00',
  '2027-01-02 00:00+00','2027-02-01 00:00+00','2027-01-17 06:00+00','pending',null,'2027-01-24 00:00+00'),
 array['purge_confirmation'],'an unpurged pair is overdue at verify_by');
select is(atum_private.account_deletion_cos_overdue('2027-01-31 00:00+00',null,null,null,null,'overdue',
  '2027-01-20 00:00+00','2027-01-30 00:00+00'),'{}'::text[],'a purged pair raises nothing');
-- Age the acceptance by 20 days: the bounded due date has passed, the 30-day hold has not.
update atum_private.account_deletion_requests set requested_at=clock_timestamp()-interval '20 days',
 completes_by=clock_timestamp()+interval '9 days' where id=current_setting('t5e.deletion')::uuid;
select is(atum.company_private_cos_work(current_setting('t5e.controller')::uuid,repeat('8',64),null)
 #>>'{purge,0,membershipIncarnation}',current_setting('t5e.incarnation'),
 'ordinary due deletion work is claimable with zero early approvals');
select is((select s.overdue from atum_private.account_deletion_operator_cos_schedule(current_setting('t5e.deletion')::uuid) s
 where s.pair=current_setting('t5e.incarnation')::uuid),'{}'::text[],
 'a pair retired just now is due now and its cleanup is not yet overdue');
-- Backdate the retirement two days, keeping the 30-day hold: due_at is then two
-- days ago and local cleanup is a day late.
update atum_private.company_private_cos_pairs set retired_at=retired_at-interval '2 days',
 purge_at=purge_at-interval '2 days' where membership_incarnation=current_setting('t5e.incarnation')::uuid;
select is((select s.overdue from atum_private.account_deletion_operator_cos_schedule(current_setting('t5e.deletion')::uuid) s
 where s.pair=current_setting('t5e.incarnation')::uuid),array['local_cleanup'],
 'a due pair without local cleanup a day later is flagged before any backup check');
select is((select count(*)::integer from atum_private.account_deletion_cos_approvals),0,
 'claiming ordinary due work writes no approval');
\else
update atum_private.company_private_cos_pairs set state='retired',greeting_state='retired',
  retired_at=statement_timestamp()-interval '31 days',purge_at=statement_timestamp()-interval '1 day'
  where membership_incarnation=current_setting('t5e.incarnation')::uuid;
\endif
update atum_private.company_private_cos_identity_jobs set state='retired',teardown_state='complete'
  where membership_incarnation=current_setting('t5e.incarnation')::uuid;

select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5e.controller'),repeat('8',64),current_setting('t5e.executor'),'erasure',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','observe',
    'membershipIncarnation',current_setting('t5e.incarnation'),'homeId',gen_random_uuid())),
  'P0001','matrix_denied','wrong home binding is refused');

select set_config('t5e.observe',gen_random_uuid()::text,true);
select set_config('t5e.intent',atum.company_private_cos_controller(
  current_setting('t5e.controller')::uuid,repeat('8',64),current_setting('t5e.executor')::uuid,'erasure',
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('t5e.observe')::uuid,'operation','observe',
    'membershipIncarnation',current_setting('t5e.incarnation'),'homeId',(select home
      from atum_private.company_private_cos_identity_jobs where executor=current_setting('t5e.executor')::uuid)))::text,true);
select is(current_setting('t5e.intent')::jsonb->>'state','authorized','worker authorization binds one exact home');
select is(atum.company_private_cos_controller(current_setting('t5e.controller')::uuid,repeat('8',64),
  current_setting('t5e.executor')::uuid,'erasure',jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('t5e.observe')::uuid,'operation','observe',
    'membershipIncarnation',current_setting('t5e.incarnation'),'homeId',(select home
      from atum_private.company_private_cos_identity_jobs where executor=current_setting('t5e.executor')::uuid)))::text,
  current_setting('t5e.intent'),'authorization replay is byte-identical and keeps one erasure id');
select is((select count(*)::text from atum_private.company_private_cos_erasure_intents
  where membership_incarnation=current_setting('t5e.incarnation')::uuid),'1','replay creates no second intent');

select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5e.controller'),repeat('8',64),current_setting('t5e.executor'),'erase',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'membershipIncarnation',
    current_setting('t5e.incarnation'),'homeId',(select home from atum_private.company_private_cos_identity_jobs
      where executor=current_setting('t5e.executor')::uuid),'expectedPlacementRevision',1,
    'locations',jsonb_build_array(jsonb_build_object('kind','s3')),'homeDeleted',true)),
  'P0001','matrix_denied','controller homeDeleted assertion cannot authorize erasure');
select throws_ok(format('select atum.company_private_cos_controller(%L,%L,%L,%L,%L)',
  current_setting('t5e.controller'),repeat('8',64),current_setting('t5e.executor'),'purge',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'membershipIncarnation',
    current_setting('t5e.incarnation'),'homeId',(select home from atum_private.company_private_cos_identity_jobs
      where executor=current_setting('t5e.executor')::uuid),'eraseEpoch',2,'homeDeleted',true,'memoryDeleted',true)),
  'P0001','matrix_invalid','controller deletion booleans cannot complete purge');

select set_config('t5e.worker',gen_random_uuid()::text,true);
update atum_private.company_private_cos_erasure_intents set next_check_at=clock_timestamp()+interval '1 hour'
  where membership_incarnation=current_setting('t5e.incarnation')::uuid;
select is(jsonb_array_length(atum.company_private_cos_erasure_claim(
  current_setting('t5e.worker')::uuid,10)->'items'),0,'claim skips an intent whose retry is not actionable');
update atum_private.company_private_cos_erasure_intents set next_check_at=clock_timestamp()
  where membership_incarnation=current_setting('t5e.incarnation')::uuid;
select is(jsonb_array_length(atum.company_private_cos_erasure_claim(
  current_setting('t5e.worker')::uuid,10)->'items'),1,'trusted worker claims the durable due intent');
select is(atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','fenced','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId'))
  ->>'state','fenced_pending','platform exposes fenced-pending before any deletion');
select throws_ok(format('select atum.company_private_cos_erasure_worker(%L,%L)',current_setting('t5e.worker'),
  jsonb_build_object('operation','storage_empty','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'deletedVersions',0)),'P0001','matrix_denied',
  'platform refuses deletion progress before the controller durably acknowledges its write fence');

select set_config('t5e.cleanup',gen_random_uuid()::text,true);
select ok((select response->>'localCleanup'='recorded' and response->>'writeFence'='recorded' from (
  select atum.company_private_cos_controller(current_setting('t5e.controller')::uuid,repeat('8',64),
    current_setting('t5e.executor')::uuid,'erasure',jsonb_build_object('schemaVersion',1,
      'requestId',current_setting('t5e.cleanup')::uuid,'operation','local_cleanup',
      'membershipIncarnation',current_setting('t5e.incarnation'),'homeId',(select home
        from atum_private.company_private_cos_identity_jobs where executor=current_setting('t5e.executor')::uuid),
      'erasureId',current_setting('t5e.intent')::jsonb->>'erasureId')) response) acknowledged),
  'controller atomically acknowledges durable no-further-writes plus local cleanup');
select is(atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','backup_capture','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'snapshotIds',jsonb_build_array('snap-aaa'),'policyEnabled',true,'volumeTagged',true))
  ->>'backupHealth','pending','cleanup-time inventory records snapshot identity including pending snapshots');
select is(atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','defer','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'reason','backup_unavailable','retrySeconds',3600))->>'state','fenced_pending',
  'unavailable snapshot inventory remains pending with bounded retry');
select is((select last_failure from atum_private.company_private_cos_erasure_intents
  where membership_incarnation=current_setting('t5e.incarnation')::uuid),'backup_unavailable',
  'inventory unavailability is a durable health signal');

select is(atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','storage_empty','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'deletedVersions',5))->>'state','fenced_pending','first empty listing starts the settle period');
select throws_ok(format('select atum.company_private_cos_erasure_worker(%L,%L)',current_setting('t5e.worker'),
  jsonb_build_object('operation','storage_reverified','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId')),
  'P0001','matrix_denied','storage cannot be reverified before the 24-hour settle period');
update atum_private.company_private_cos_erasure_intents
  set settle_until=clock_timestamp()-interval '1 second',next_check_at=clock_timestamp()
  where membership_incarnation=current_setting('t5e.incarnation')::uuid;
select ok((atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','storage_reverified','erasureId',
    current_setting('t5e.intent')::jsonb->>'erasureId'))->>'storageReverifiedAt') is not null,
  'empty version and current listings after settle record storage reverification');

select is(atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','backup_inventory','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'remainingSnapshotIds','[]'::jsonb,'lateSnapshotIds',jsonb_build_array('snap-bbb'),
    'policyEnabled',true,'volumeTagged',true))->>'backupHealth','pending',
  'a late-visible pre-cleanup snapshot is added by identity and blocks completion');
select throws_ok(format('select atum.company_private_cos_erasure_worker(%L,%L)',current_setting('t5e.worker'),
  jsonb_build_object('operation','complete','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId')),
  'P0001','matrix_denied','late-visible snapshot identity prevents completion');
select is(atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','backup_inventory','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'remainingSnapshotIds','[]'::jsonb,'lateSnapshotIds','[]'::jsonb,
    'policyEnabled',true,'volumeTagged',true))->>'backupHealth','verified',
  'all recorded and late-visible snapshot identities gone verifies backup inventory');

select is(atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','storage_empty','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'deletedVersions',1))->>'backupHealth','pending',
  'an object reappearing after settle restarts the full settle and invalidates backup completion');
select throws_ok(format('select atum.company_private_cos_erasure_worker(%L,%L)',current_setting('t5e.worker'),
  jsonb_build_object('operation','complete','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId')),
  'P0001','matrix_denied','reappearing object prevents completion');
update atum_private.company_private_cos_erasure_intents
  set settle_until=clock_timestamp()-interval '1 second',next_check_at=clock_timestamp()
  where membership_incarnation=current_setting('t5e.incarnation')::uuid;
select atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','storage_reverified','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId'));
select atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','backup_inventory','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'remainingSnapshotIds','[]'::jsonb,'lateSnapshotIds','[]'::jsonb,
    'policyEnabled',true,'volumeTagged',true));
select is(atum.company_private_cos_erasure_worker(current_setting('t5e.worker')::uuid,
  jsonb_build_object('operation','complete','erasureId',current_setting('t5e.intent')::jsonb->>'erasureId'))
  ->>'state','verified_complete','completion requires the restarted settle plus empty storage and snapshot identities');
select ok(exists(select 1 from atum_private.agent_home_tombstones t
  join atum_private.company_private_cos_erasure_intents i on i.home=t.home_id and i.erasure_id=t.erasure_id
  where i.membership_incarnation=current_setting('t5e.incarnation')::uuid and t.status='complete'),
  'verified completion binds the generic tombstone to the same erasure id');

select set_config('t5e.purge',gen_random_uuid()::text,true);
select is(atum.company_private_cos_controller(current_setting('t5e.controller')::uuid,repeat('8',64),
  current_setting('t5e.executor')::uuid,'purge',jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('t5e.purge')::uuid,'membershipIncarnation',current_setting('t5e.incarnation'),
    'homeId',(select home from atum_private.company_private_cos_identity_jobs
      where executor=current_setting('t5e.executor')::uuid),
    'erasureId',current_setting('t5e.intent')::jsonb->>'erasureId',
    'eraseEpoch',(select erase_epoch from atum_private.company_private_cos_erasure_intents
      where membership_incarnation=current_setting('t5e.incarnation')::uuid)))->>'resource','purge',
  '/purge accepts only the trusted verified-complete receipt');
select is((select state from atum_private.company_private_cos_pairs
  where membership_incarnation=current_setting('t5e.incarnation')::uuid),'purged','trusted purge is terminal');

\if :{?d2_early_purge}
select ok(exists(select 1 from atum_private.company_private_cos_purge_receipts where
 membership_incarnation=current_setting('t5e.incarnation')::uuid
 and account_deletion_request=current_setting('t5e.deletion')::uuid
 and purged_at<purge_at and purge_at=retired_at+interval '30 days'),
 'verified early purge receipt preserves the original hold and exact approval');
\elif :{?d2_deletion_schedule}
select ok(exists(select 1 from atum_private.company_private_cos_purge_receipts where
 membership_incarnation=current_setting('t5e.incarnation')::uuid
 and account_deletion_scheduled_request=current_setting('t5e.deletion')::uuid
 and account_deletion_request is null
 and purged_at<purge_at and purge_at=retired_at+interval '30 days'),
 'scheduled purge receipt keeps the original hold and names the request, not an approval');
select ok(atum_private.account_deletion_cos_scheduled_request(current_setting('t5e.incarnation')::uuid,pg_temp.p('member')) is null
  and atum_private.account_deletion_cos_schedule_basis(current_setting('t5e.incarnation')::uuid,pg_temp.p('member'))
    =current_setting('t5e.deletion')::uuid,
 'a purged pair is no longer schedulable work, but its receipt basis still names the request');
select ok(position('pr.account_deletion_scheduled_request=p_request' in
  pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure))>0,
 'S10 accepts the receipt scheduled by the same request');
select is((select count(*)::integer from atum_private.account_deletion_cos_approvals),0,
 'the early-purge approval table stays empty through purge');
select is((select s.overdue from atum_private.account_deletion_operator_cos_schedule(current_setting('t5e.deletion')::uuid) s
 where s.pair=current_setting('t5e.incarnation')::uuid),'{}'::text[],'the purged pair clears every overdue signal');
\endif
select * from finish();
rollback;
