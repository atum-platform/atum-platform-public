begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.file_status() returns jsonb language sql as $$
  select atum.cloud_file_status(current_setting('f.owner')::uuid)
$$;
create function pg_temp.acquire(runtime_revision text, capabilities jsonb, definition_revision integer) returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'lease',current_setting('f.executor')::uuid,
    jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
      'readiness',jsonb_build_object('runtimeRevision',runtime_revision,'capabilities',capabilities,'definitionRevision',definition_revision)))
$$;
create function pg_temp.release(lease_token uuid) returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'lease',current_setting('f.executor')::uuid,
    jsonb_build_object('operation','release','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',lease_token))
$$;

select is(pg_temp.file_status(),jsonb_build_object('agents',jsonb_build_array(jsonb_build_object(
  'agentPrincipal',current_setting('f.agent')::uuid,'available',true))),
  'an active Drive-mapped owner sees only its files-ready agent');
select is((select array_agg(k order by k) from jsonb_object_keys(pg_temp.file_status()) k),array['agents'],
  'status has no owner/runtime metadata');
select is((select array_agg(k order by k) from jsonb_object_keys(pg_temp.file_status()->'agents'->0) k),array['agentPrincipal','available'],
  'agent status has no executor or lease token');
select ok(not has_table_privilege('service_role','atum_private.cloud_file_lease_attestations','SELECT,INSERT,UPDATE,DELETE')
  and not has_function_privilege('authenticated','atum.cloud_file_status(uuid)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_file_status(uuid)','EXECUTE'),
  'readiness evidence and its projection are service-only');

select set_config('f.other',atum.matrix_resolve_principal('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Z')->>'principal',true);
select is(atum.cloud_file_status(current_setting('f.other')::uuid),'{"agents":[]}'::jsonb,
  'a different owner cannot observe this owner agent');
select throws_ok($$select atum.cloud_file_status('00000000-0000-4000-8000-000000000000'::uuid)$$,
  'P0001','matrix_denied','an unknown owner is explicitly denied');

update atum_private.cloud_runtime_revisions set active=false where revision='64d4840438';
select is(pg_temp.file_status()->'agents'->0->>'available','false','a disabled runtime cannot report files ready');
update atum_private.cloud_runtime_revisions set active=true where revision='64d4840438';
select is(pg_temp.file_status()->'agents'->0->>'available','true','restoring the exact active runtime restores readiness');

update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
select is(pg_temp.file_status()->'agents'->0->>'available','false','a stale lease cannot report files ready');
create temporary table replaced as select atum.matrix_executor_lease(current_setting('f.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),'protocol',2)) r;
select is(pg_temp.file_status()->'agents'->0->>'available','false','a replacement term without a matching attestation cannot report files ready');
create temporary table renewed as select pg_temp.acquire('64d4840438','["browser","files","models","shell"]'::jsonb,7) r;
select is(pg_temp.file_status()->'agents'->0->>'available','true','a successful renewed acquire writes a matching attestation');
select pg_temp.release((select (r->>'leaseToken')::uuid from renewed));
select is(pg_temp.file_status()->'agents'->0->>'available','false','a released lease cannot report files ready');

update atum_private.cloud_runtime_revisions set active=false where revision='64d4840438';
insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active)
  values('64d4840439','["browser","models","shell"]',8,true);
create temporary table non_files as select pg_temp.acquire('64d4840439','["browser","models","shell"]'::jsonb,8) r;
select is(pg_temp.file_status()->'agents'->0->>'available','false','a live runtime without files cannot report ready');
select ok(not exists(select 1 from jsonb_object_keys(pg_temp.file_status()->'agents'->0) k where k in ('executor','leaseToken','runtimeRevision','capabilities')),
  'the owner response never discloses private attestation fields');

select * from finish();
rollback;
