begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select to_regclass('atum_private.company_private_cos_erasure_intents') is not null as erasure_available \gset
\if :erasure_available
select no_plan();
select has_function('atum','company_private_cos_erasure_inventory',array['uuid','jsonb'],'native inventory extends existing erasure authority');
select ok(not has_function_privilege('authenticated','atum.company_private_cos_erasure_inventory(uuid,jsonb)','execute')
  and not has_table_privilege('service_role','atum_private.company_erasure_generations','insert,update,delete'),
  'neither a user nor worker can manufacture native generation history directly');
select ok(not has_function_privilege('service_role','atum_private.company_private_cos_erasure_worker_pre_0470(uuid,jsonb)','execute'),
  'native completeness cannot bypass the guarded worker through its predecessor');
\ir fixtures/0467_company_host.seed.sql

select is((select count(*)::int from atum_private.company_erasure_generations where company=current_setting('d0.company')::uuid),2,
  'actual company and pair native runtime inserts both record independent generation history');
update atum_private.agent_runtime set home_root='/fixture/'||agent::text||'/home',desired='stopped'
  where owner=current_setting('d0.company')::uuid;
select set_config('d5.pair',(select membership_incarnation::text from atum_private.company_private_cos_bindings
  where agent=current_setting('d0.pair')::uuid),true);
update atum_private.company_private_cos_pairs set state='retired',greeting_state='retired',
  retired_at=statement_timestamp()-interval '31 days',purge_at=statement_timestamp()-interval '1 day'
  where membership_incarnation=current_setting('d5.pair')::uuid;
update atum_private.company_private_cos_identity_jobs set state='retired',teardown_state='complete'
  where membership_incarnation=current_setting('d5.pair')::uuid;
select set_config('d5.worker',gen_random_uuid()::text,true);
select set_config('d5.claim',atum.company_private_cos_erasure_claim(current_setting('d5.worker')::uuid,10)::text,true);
select set_config('d5.erasure',current_setting('d5.claim')::jsonb#>>'{items,0,erasureId}',true);
select set_config('d5.operation',gen_random_uuid()::text,true);
select is(current_setting('d5.claim')::jsonb#>'{items,0,nativeRequired}','true'::jsonb,
  'native coverage is required even with no witness or published backup inventory');

create function pg_temp.step(op text,extra jsonb default '{}'::jsonb) returns jsonb language sql as $$
  select atum.company_private_cos_erasure_worker(current_setting('d5.worker')::uuid,
    jsonb_build_object('operation',op,'erasureId',current_setting('d5.erasure'))||extra)
$$;
create function pg_temp.inventory(rev integer) returns jsonb language sql as $$
  select jsonb_build_object('revision',rev,'sealed',true,'scope',jsonb_build_object('kind','pair',
    'companyId',i.company,'pairId',i.membership_incarnation,'incarnation',p.membership_epoch),
    'objectStores',jsonb_build_array(jsonb_build_object('bucket','native-backups','prefix',i.company::text||'/'||i.agent::text||'/')),
    'runtimes',(select jsonb_agg(jsonb_build_object('runtime',jsonb_build_object('hostId',g.host,'agentId',g.agent,'runtimeGeneration',g.generation),
      'items',jsonb_build_array(jsonb_build_object('kind','home','ref',g.home_ref),
        jsonb_build_object('kind','local_snapshot','ref','sha256:'||repeat('b',64)),
        jsonb_build_object('kind','derived','ref','native-recall:'||g.agent::text||':'||g.generation),
        jsonb_build_object('kind','backup_object','ref','s3://native-backups/'||i.company::text||'/'||i.agent::text||'/restore/1794528000000000001/private.zip','version','data-version-1'))))
      from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent))
  from atum_private.company_private_cos_erasure_intents i join atum_private.company_private_cos_pairs p using(membership_incarnation)
  where i.erasure_id=current_setting('d5.erasure')::uuid
$$;
create function pg_temp.report() returns jsonb language sql as $$
  select jsonb_build_object('report',jsonb_build_object('inventoryRevision',native_inventory->'revision','verified',true,
    'missingItems','[]'::jsonb,'unexpectedItems','[]'::jsonb,'witnessOperations',jsonb_build_array(jsonb_build_object(
      'operationId',current_setting('d5.operation'),'sha256',repeat('a',64)))))
  from atum_private.company_private_cos_erasure_intents where erasure_id=current_setting('d5.erasure')::uuid
$$;

select pg_temp.step('fenced');
select throws_ok('select pg_temp.step(''complete'')','P0001','matrix_denied','no native inventory can complete from legacy state');
select lives_ok($$select atum.company_private_cos_erasure_inventory(current_setting('d5.erasure')::uuid,pg_temp.inventory(1))$$,
  'trusted producer registers exact generation/home/snapshot/backup-version/derived inventory');
select lives_ok($$select atum.company_private_cos_erasure_inventory(current_setting('d5.erasure')::uuid,pg_temp.inventory(1))$$,
  'same inventory revision replay is idempotent');
select throws_ok($$select atum.company_private_cos_erasure_inventory(current_setting('d5.erasure')::uuid,
  jsonb_set(pg_temp.inventory(2),'{runtimes,0,items}','[]'::jsonb))$$,'22023','matrix_invalid','empty runtime inventory cannot seal');
select throws_ok($$select atum.company_private_cos_erasure_inventory(current_setting('d5.erasure')::uuid,
  jsonb_set(pg_temp.inventory(2),'{runtimes,0,items}',jsonb_build_array(pg_temp.inventory(2)#>'{runtimes,0,items,0}')))$$,
  '22023','company_erasure_inventory_incomplete','an inventory update cannot drop backup versions or derived data');
select throws_ok($$select atum.company_private_cos_erasure_inventory(current_setting('d5.erasure')::uuid,
  jsonb_set(pg_temp.inventory(2),'{scope,incarnation}','2'::jsonb))$$,'22023','matrix_invalid','higher rejoin incarnation cannot replace removed pair inventory');
select pg_temp.step('native_inventory',pg_temp.report());
select throws_ok('select pg_temp.step(''complete'')','P0001','matrix_denied','verified host item coverage cannot self-ACK local cleanup or bypass settle');
select throws_ok($$select pg_temp.step('native_inventory',jsonb_set(pg_temp.report(),'{report,witnessOperations,0,sha256}',to_jsonb(repeat('c',64))))$$,
  'PT409','matrix_request_conflict','a stable witness operation cannot change its effect after replay/restart');
select lives_ok($$select pg_temp.step('native_inventory',pg_temp.report())$$,'identical witness operation replay survives worker restart');

-- Existing cleanup ACK is separate. This fixture exercises the old trusted seam;
-- D1 supplies the native authenticated transport, not this erasure worker.
select atum.company_private_cos_controller(current_setting('d0.controller')::uuid,repeat('c',64),
  (select executor from atum_private.company_private_cos_bindings where membership_incarnation=current_setting('d5.pair')::uuid),
  'erasure',jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','local_cleanup',
    'membershipIncarnation',current_setting('d5.pair'),'homeId',(select home from atum_private.company_private_cos_bindings
      where membership_incarnation=current_setting('d5.pair')::uuid),'erasureId',current_setting('d5.erasure')));
select pg_temp.step('backup_capture','{"snapshotIds":[],"policyEnabled":true,"volumeTagged":true}');
select pg_temp.step('storage_empty','{"deletedVersions":7}');
select throws_ok('select pg_temp.step(''complete'')','P0001','matrix_denied','local ACK plus delete count still waits for settle and backup verification');
update atum_private.company_private_cos_erasure_intents set settle_until=clock_timestamp()-interval '1 second'
  where erasure_id=current_setting('d5.erasure')::uuid;
select pg_temp.step('storage_reverified');
select pg_temp.step('backup_inventory','{"remainingSnapshotIds":[],"lateSnapshotIds":["snap-bbb"],"policyEnabled":true,"volumeTagged":true}');
select throws_ok('select pg_temp.step(''complete'')','P0001','matrix_denied','late snapshot remains pending even with a native witness');
select pg_temp.step('backup_inventory','{"remainingSnapshotIds":[],"lateSnapshotIds":[],"policyEnabled":true,"volumeTagged":true}');
select is(pg_temp.step('complete')->>'state','verified_complete','native coverage plus independent settled storage/backup checks completes existing intent');
select throws_ok($$select atum.agent_home_restore(current_setting('d0.company')::uuid,current_setting('d0.pair')::uuid,
  jsonb_build_object('homeId',(select home from atum_private.company_private_cos_bindings where membership_incarnation=current_setting('d5.pair')::uuid),
    'sourceGeneration',1,'observedEraseEpoch',0))$$,'42501','agent_home_tombstoned','backup restore cannot resurrect a tombstoned home');
select throws_ok($$update atum_private.agent_runtime set desired='running' where agent=current_setting('d0.pair')::uuid$$,
  '42501','agent_home_tombstoned','a restored native process cannot regain authority after tombstone');

select set_config('d5.late',jsonb_set(pg_temp.inventory(2),'{runtimes,0,items}',
  (pg_temp.inventory(2)#>'{runtimes,0,items}')||jsonb_build_array(jsonb_build_object('kind','local_snapshot','ref','sha256:'||repeat('d',64))))::text,true);
select atum.company_private_cos_erasure_inventory(current_setting('d5.erasure')::uuid,current_setting('d5.late')::jsonb);
select is((select state from atum_private.company_private_cos_erasure_intents where erasure_id=current_setting('d5.erasure')::uuid),
  'fenced_pending','late restored snapshot reopens physical erasure after tombstone');
select ok(exists(select 1 from atum_private.agent_home_tombstones where agent_principal=current_setting('d0.pair')::uuid),
  'reopened physical work never removes its durable restore fence');
select is((select native_report is null and storage_empty_at is null from atum_private.company_private_cos_erasure_intents
  where erasure_id=current_setting('d5.erasure')::uuid),true,'late copy invalidates prior witness verification and full settle');
select throws_ok('select pg_temp.step(''complete'')','P0001','matrix_denied','late-copy pending work cannot reuse the old completed receipt');

update atum_private.agent_runtime set generation=generation+1 where agent=current_setting('d0.pair')::uuid;
select is((select native_inventory->>'sealed' from atum_private.company_private_cos_erasure_intents
  where erasure_id=current_setting('d5.erasure')::uuid),'false','a new runtime generation unseals the inventory until producer reconciliation');
select is((select count(*)::int from atum_private.company_erasure_generations where agent=current_setting('d0.pair')::uuid),2,
  'old and restored native generations remain in independent platform history');
select throws_ok($$select pg_temp.step('native_inventory',jsonb_set(pg_temp.report(),'{report,inventoryRevision}','2'::jsonb))$$,
  'P0001','matrix_denied','completion CAS refuses a witness for a stale inventory revision');

update atum_private.company_memberships set admission_epoch=2 where company=current_setting('d0.company')::uuid and member=current_setting('d0.member')::uuid;
select atum.company_private_cos_ensure(current_setting('d0.member')::uuid,current_setting('d0.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'));
select is((select native_inventory#>>'{scope,pairId}' from atum_private.company_private_cos_erasure_intents
  where erasure_id=current_setting('d5.erasure')::uuid),current_setting('d5.pair'),'rejoin leaves old cleanup bound to old pair, not the new home');
select is((select state from atum_private.company_private_cos_erasure_intents where erasure_id=current_setting('d5.erasure')::uuid),
  'fenced_pending','higher rejoin incarnation leaves old verification pending');
-- A worker restart/report replacement cannot forget an independently discovered
-- object version; only the trusted producer can reconcile it into inventory.
select set_config('d5.unknown',jsonb_build_object('runtime',null,'item',jsonb_build_object(
  'kind','backup_object','ref','s3://native-backups/'||current_setting('d0.company')||'/'||current_setting('d0.pair')||'/work/late/orphan.zip',
  'version','orphan-version'))::text,true);
select pg_temp.step('native_inventory',jsonb_set(jsonb_set(pg_temp.report(),'{report,verified}','false'::jsonb),
  '{report,unexpectedItems}',jsonb_build_array(current_setting('d5.unknown')::jsonb)));
select pg_temp.step('native_inventory',jsonb_set(pg_temp.report(),'{report,verified}','false'::jsonb));
select is(jsonb_array_length(atum.company_private_cos_erasure_refresh(current_setting('d5.erasure')::uuid)->'nativeUnexpectedItems'),1,
  'restart/report replacement retains unknown exact version in refresh');
select is((select jsonb_array_length(native_discoveries) from atum_private.company_private_cos_erasure_intents
  where erasure_id=current_setting('d5.erasure')::uuid),1,'discovery history is append-only');
select throws_ok('select pg_temp.step(''complete'')','P0001','matrix_denied','unresolved durable discovery cannot complete');
select is(atum_private.company_erasure_unexpected(jsonb_build_object('runtimes',jsonb_build_array(jsonb_build_object(
  'runtime',jsonb_build_object('hostId',current_setting('d0.company')),'items',jsonb_build_array(current_setting('d5.unknown')::jsonb->'item')))),
  jsonb_build_array(current_setting('d5.unknown')::jsonb)),'[]'::jsonb,'trusted exact inventory accounts for unknown-runtime discovery');
select * from finish();
\else
select plan(1);
select skip('0404 erasure authority deliberately held',1);
select * from finish();
\endif
rollback;
