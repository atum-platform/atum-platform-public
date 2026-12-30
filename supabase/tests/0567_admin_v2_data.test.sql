begin isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
set search_path=public,extensions,pg_catalog;
select plan(51);

insert into atum.principals(id,kind,state,created_at) values
 ('56700000-0000-4000-8000-000000000001','human','active',now()-interval '5 days'),
 ('56700000-0000-4000-8000-000000000002','human','suspended',now()-interval '5 days'),
 ('56700000-0000-4000-8000-000000000003','human','active',now()-interval '5 days');

insert into atum_private.account_deletion_requests
  (principal,idempotency_key,body_digest,recovery_bearer_hash,status_token_hash,mas_subject,
   requested_at,completes_by,apple_code_presented)
select id,'admin-v2-test',repeat('a',64),encode(sha256(convert_to(id::text,'UTF8')),'hex'),
  repeat('b',64),'synthetic-proof',now(),now()+interval '1 day',false
from atum.principals where id in ('56700000-0000-4000-8000-000000000001','56700000-0000-4000-8000-000000000003');
update atum.principals set state='deleting' where id='56700000-0000-4000-8000-000000000003';

select is(atum_private.admin_mc_turn_key('!room:test','$event')::text, 'dbbe9b8a-634f-4c1f-ad85-2fc971238089','native Hermes turn key');
select is(atum.admin_mc_freshness()#>>'{counts,status}', 'unavailable','unobserved Synapse source');
select is(atum.admin_mc_reconciliation_snapshot(),null::jsonb,'no recorded checks yields no reconciliation');
select is(atum.admin_mc_release_snapshot()->'dmgFetches7d','null'::jsonb,'unobserved downloads');
select is(atum.admin_mc_release_snapshot()->'firstLaunches7d','null'::jsonb,'unobserved installs');

create temp table proof_clock as
select now()-interval '30 days' as since,
       date_trunc('hour',now())-interval '1 hour' as edge_to,
       greatest(date_trunc('day',now() at time zone 'Asia/Ho_Chi_Minh') at time zone 'Asia/Ho_Chi_Minh',
         now()-interval '1 second') as activity_at;

select atum.admin_mc_collect_synapse(since, now(), jsonb_build_array(
  jsonb_build_object('person','56700000-0000-4000-8000-000000000001','kind','client',
    'evidence','56700000-0000-4000-8000-000000000010','at',activity_at,'surface','mac'),
  jsonb_build_object('person','56700000-0000-4000-8000-000000000001','kind','answer',
    'evidence','56700000-0000-4000-8000-000000000011','at',activity_at),
  jsonb_build_object('person','56700000-0000-4000-8000-000000000001','kind','send',
    'evidence','56700000-0000-4000-8000-000000000013','at',activity_at),
  jsonb_build_object('person','56700000-0000-4000-8000-000000000003','kind','send',
    'evidence','56700000-0000-4000-8000-000000000012','at',activity_at)
), 30) from proof_clock;
select atum.admin_mc_collect_synapse(since,now(),jsonb_build_array(
  jsonb_build_object('person','56700000-0000-4000-8000-000000000001','kind','client',
    'evidence','56700000-0000-4000-8000-000000000010','at',activity_at-interval '1 hour','surface','mac'),
  jsonb_build_object('person','56700000-0000-4000-8000-000000000001','kind','answer',
    'evidence','56700000-0000-4000-8000-000000000011','at',now())
), 30) from proof_clock;
select is(atum.admin_mc_counts()->>'failedToday','0','native answers never enter App and legacy failures');
select lives_ok($$select atum.admin_mc_collect_synapse(now()-interval '1 day',statement_timestamp()+interval '10 seconds','[]',32)$$,
  'Synapse collector accepts bounded positive clock skew');
select is(atum.admin_mc_synapse_scope()->>'streamOrdering','32','collector returns its durable stream cursor');
select throws_ok($$select atum.admin_mc_collect_synapse(now()-interval '1 day',statement_timestamp()+interval '45 seconds','[]',32)$$,
  'P0001','invalid Synapse observation window','Synapse collector rejects excess skew');
select is(atum.admin_mc_counts()->>'turnsToday','1','replayed delivery counts once');
select is(atum.admin_mc_counts()->>'activeNow','1','client is active without a turn start');
select is(atum.admin_mc_counts()->>'activeToday','1','daily activity uses Vietnam midnight');
select is(atum.admin_mc_counts()#>>'{activeBySurface,mac}','1','one active Mac principal');
select is(atum.admin_mc_counts()->>'people',atum.admin_mc_people()->>'total','same People population');
select is(atum.admin_mc_people('active_now')#>>'{rows,0,surface}','mac','latest client tags row');
select is((atum.admin_mc_people('active_now')#>>'{rows,0,lastActiveAt}')::timestamptz,
  (select activity_at from proof_clock),'late repeat does not overwrite later client or earlier answer');
select is((atum.admin_user_detail('56700000-0000-4000-8000-000000000001')#>>'{profile,last_active_at}')::timestamptz,
  (select activity_at from proof_clock),'verified activity can advance the person detail last-active timestamp');
with detail as (select atum.admin_user_detail('56700000-0000-4000-8000-000000000001') as data)
select is(array[data#>>'{profile,turns_7d}',data#>>'{profile,messages_7d}',
                data#>>'{profile,turns_30d}',data#>>'{profile,messages_30d}'],
  array['0','0','0','0'], 'native receipts do not increment legacy profile counters') from detail;
select is(array[sum((day->>'turns')::integer),sum((day->>'messages')::integer)],
  array[0::bigint,0::bigint], 'native receipts do not increment the legacy daily series')
from jsonb_array_elements(atum.admin_user_detail('56700000-0000-4000-8000-000000000001')->'days') day;
select is(atum.admin_mc_freshness()#>>'{counts,status}', 'fresh','fresh collector watermark');

-- An App Bot burst counts in the reported failure cohort and shows its scope.
insert into atum_private.app_bot_turns (app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,
  sender_principal,payer_principal,room_kind,invocation_kind,profile,state,outcome_code,created_at,updated_at)
select '337ead93-5add-4977-b4c9-88a6cdc531bc','!mc-v2:atum.test','$mc-v2-'||n,repeat('b',64),activity_at,
  '@mc:atum.test','D','56700000-0000-4000-8000-000000000001','56700000-0000-4000-8000-000000000001',
  'direct','direct','atum.turn-memory/1','failed','app_timeout',activity_at,activity_at
from generate_series(1,3) n cross join proof_clock;
select is(atum.admin_mc_counts()->>'failedToday','3','App failures are included in today’s receipt count');
select atum.admin_mc_watchdog_scan();
select ok(exists (select from atum_private.admin_incidents
  where kind='turn_failures' and closed_at is null and detail like '%App + legacy failures · native not measured%'),
  'failure-burst watchdog identifies the same measured cohort');

select atum.admin_mc_collect_releases(edge_to-interval '7 days',edge_to,'1.2.3',jsonb_build_array(
 jsonb_build_object('hour',edge_to-interval '1 hour','path','/Atum-1.2.3.dmg','version','1.2.3',
 'status',200,'requests',7,'sample_interval',1),
 jsonb_build_object('hour',edge_to-interval '1 hour','path','/Atum-1.2.3.dmg','version','1.2.3',
 'status',206,'requests',4,'sample_interval',1))) from proof_clock;
select is(atum.admin_mc_release_snapshot()->>'dmgFetches7d','7','200 responses counted');
select is(atum.admin_mc_release_snapshot()->>'latestStableVersion','1.2.3','published stable version is known without installation telemetry');
select is(atum.admin_mc_release_snapshot()->>'dmgRangeRequests7d','4','206 range requests remain separate');
select is(atum.admin_mc_release_snapshot()->'dmgFetchesPrevious7d','null'::jsonb,'one week does not imply a previous baseline');
select atum.admin_mc_collect_releases(edge_to-interval '14 days',edge_to,'1.2.3',jsonb_build_array(
 jsonb_build_object('hour',edge_to-interval '1 hour','path','/Atum-1.2.3.dmg','version','1.2.3',
 'status',200,'requests',7,'sample_interval',1),
 jsonb_build_object('hour',edge_to-interval '7 days 1 hour','path','/Atum-1.2.3.dmg','version','1.2.3',
 'status',200,'requests',5,'sample_interval',1),
 jsonb_build_object('hour',edge_to-interval '7 days 1 hour','path','/Atum-1.2.3.dmg','version','1.2.3',
 'status',206,'requests',9,'sample_interval',1))) from proof_clock;
select is(atum.admin_mc_release_snapshot()->>'dmgFetchesPrevious7d','5','previous window counts only complete downloads');
select atum.admin_mc_reconcile_downloads(edge_to-interval '1 day',edge_to,6,false) from proof_clock;
select is((select count(*) from atum_private.admin_incidents where kind='dashboard_mismatch' and closed_at is null),
  0::bigint,'one edge mismatch does not page while append-only data settles');
select atum.admin_mc_reconcile_downloads(edge_to-interval '1 day',edge_to,6,false) from proof_clock;
select is((select count(*) from atum_private.admin_incidents where kind='dashboard_mismatch' and closed_at is null),
  1::bigint,'a second fresh mismatch opens a watchdog incident');
select is(atum.admin_mc_reconciliation_snapshot()#>>'{metrics,0,ok}','false','recorded values expose the mismatch');
select is(atum.admin_mc_reconciliation_snapshot()#>>'{metrics,0,classification}','independent','edge checks use a different vendor grain');
select atum_private.admin_mc_record_check('retired check',10,0);
update atum_private.admin_mc_checks set checked_at=statement_timestamp()-interval '16 minutes' where metric='retired check';
select atum.admin_mc_watchdog_scan();
select is((select count(*) from atum_private.admin_incidents where kind='dashboard_mismatch' and closed_at is null),
  1::bigint,'watchdog keeps recent mismatch and expires an abandoned check');
delete from atum_private.admin_mc_checks where metric='retired check';
select atum.admin_mc_reconcile_downloads(edge_to-interval '1 day',edge_to,7,false) from proof_clock;
select is((select count(*) from atum_private.admin_incidents where kind='dashboard_mismatch' and closed_at is null),
  0::bigint,'matching edge source closes the mismatch episode');
select is(jsonb_array_length(atum.admin_mc_reconciliation_snapshot()->'metrics'),1,'only the latest result per metric is exposed');
select is(atum.admin_mc_reconciliation_snapshot()#>>'{metrics,0,ok}','true','a later match replaces the previous mismatch');
select ok(has_function_privilege('service_role','atum.admin_mc_reconciliation_snapshot()','execute')
  and not has_function_privilege('anon','atum.admin_mc_reconciliation_snapshot()','execute')
  and not has_function_privilege('authenticated','atum.admin_mc_reconciliation_snapshot()','execute')
  and not has_function_privilege('ledger_monitor','atum.admin_mc_reconciliation_snapshot()','execute'),
  'reconciliation read is limited to the owner route service role');
select ledger.grant_promo('56700000-0000-4000-8000-000000000001',10000000,'test','mc-v2-usage-grant');
select set_config('mc_v2.operation',ledger.settle_usage((ledger.hold('56700000-0000-4000-8000-000000000001',
  5000000,'usage','mc-v2-hold')->>'hold')::uuid,2000000,'mc-v2-settle')->>'operation',true);
select is((atum.admin_mc_counts()#>>'{protonsUsed7d,total}')::numeric, 2::numeric, 'settled usage is counted');
select ledger.reverse(current_setting('mc_v2.operation')::uuid,'test','fixture','mc-v2-reverse-usage');
select ledger.reverse((select id from ledger.operations where idempotency_key='mc-v2-usage-grant'),
  'test','fixture','mc-v2-reverse-grant');
select is((atum.admin_mc_counts()#>>'{protonsUsed7d,total}')::numeric, 0::numeric,
  'usage reversal nets against spend while grant reversal only changes funding');
select lives_ok('select atum.admin_mc_reconcile()', 'scheduled verification reads live authority and records results');
select is((select count(*) from atum_private.admin_mc_checks where metric='turnsToday' and computed=independent),
  1::bigint,'answered-turn check matches a same-source delivery reduction');
select is((select classification from atum_private.admin_mc_checks where metric='turnsToday'), 'consistency', 'same-source rereads are consistency checks');
select is((select classification from atum_private.admin_mc_checks where metric='wallet balance'), 'independent', 'signed entries independently verify the wallet cache');
select ok(not has_function_privilege('authenticated','atum.admin_mc_release_snapshot()','execute')
  and not has_function_privilege('ledger_monitor','atum.admin_mc_synapse_scope()','execute')
  and has_function_privilege('atum_admin_activity_collector','atum.admin_mc_synapse_scope()','execute'),
  'source and owner privileges are separate');

select atum.admin_mc_observe_installation('56700000-0000-4000-8000-000000000001',
  '56700000-0000-4000-8000-000000000021','beta','arm64','1.2.1');
select is(atum.admin_mc_release_snapshot()->>'firstLaunches7d',null::text,'uninstrumented observations do not enable first-launch reporting');
select atum.admin_mc_observe_installation('56700000-0000-4000-8000-000000000001',
  '56700000-0000-4000-8000-000000000020','stable','arm64','1.2.2',true);
select atum.admin_mc_observe_installation('56700000-0000-4000-8000-000000000001',
  '56700000-0000-4000-8000-000000000021','beta','arm64','1.2.3',true);
select atum.admin_mc_observe_installation('56700000-0000-4000-8000-000000000001',
  '56700000-0000-4000-8000-000000000022','beta','arm64','1.2.2',false);
select atum.admin_mc_observe_installation('56700000-0000-4000-8000-000000000001',
  '56700000-0000-4000-8000-000000000020','stable','arm64','1.2.3');
select is(atum.admin_mc_release_snapshot()->>'firstLaunches7d','1','only a genuine first launch at or after telemetry start counts');
select is(atum.admin_mc_release_snapshot()->'firstLaunchesPrevious7d','null'::jsonb,'new install cohort has no prior-week baseline');
select is((select count(*) from atum_private.admin_mc_installation_versions where
  installation='56700000-0000-4000-8000-000000000020'),2::bigint,
  'the first launches of both versions remain observable');
select ok(atum.admin_mc_release_snapshot()->'versions' @> '[{"version":"1.2.2","dmgFetches7d":0}]',
  'a version without matched GETs reports zero in a covered period');
select is(jsonb_array_length(atum.admin_mc_topups_ict(7)->'days'),7,'top-up series fills seven ICT days');
select is(atum.admin_mc_release_snapshot()#>>'{adoption,count}','1','latest version counts for eligible stable ARM cohort');

update atum.principals set state='deleting' where id='56700000-0000-4000-8000-000000000001';
select is((select count(*) from atum_private.admin_mc_native_activity
  where person='56700000-0000-4000-8000-000000000001'),0::bigint,'deletion erases retained activity');
select * from finish();
rollback;
