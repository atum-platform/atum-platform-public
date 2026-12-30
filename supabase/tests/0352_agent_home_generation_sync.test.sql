-- 0352: cloud HomeStore writes and portable placement generations stay atomic.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

select ok((select prosecdef and proconfig=array['search_path=pg_catalog, pg_temp']
    from pg_proc where oid='atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)'::regprocedure),
  'the synchronized writer keeps its security-definer and pinned search path');
select ok(not has_function_privilege('service_role',
    'atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)','EXECUTE')
    and not has_function_privilege('authenticated',
      'atum_private.agent_home_generation_reconcile()','EXECUTE')
    and not has_function_privilege('anon',
      'atum_private.agent_home_generation_reconcile()','EXECUTE'),
  'the writer and repair helper remain private');

-- Exercise the real cloud enrollment/lease shape, materialize a placement at
-- generation 7, then advance HomeStore through the shared ordinary-write helper.
\ir ../../scripts/cloud-file-test-fixture.sql
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');
insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,
  manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,
  committed_lease_generation,committed_invocation,committed_at)
values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,7,
  'v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/7.manifest',
  repeat('7',64),700,'sha256:'||repeat('1',64),'sha256:'||repeat('2',64),false,6,1,null,clock_timestamp());
select set_config('g.home',atum.matrix_agent_home_read(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'homeId',true);

select is(atum_private.cloud_agent_home_write(current_setting('f.owner')::uuid,
    current_setting('f.agent')::uuid,jsonb_build_object('generation',8,
      'manifestKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/8.manifest',
      'manifestSha256',repeat('8',64),'sizeBytes',800,
      'imageDigest','sha256:'||repeat('3',64),'configDigest','sha256:'||repeat('4',64),
      'quiesced',false),2,null),8::bigint,
  'an ordinary cloud write advances the canonical pointer');
select is((select selected_generation::text||':'||rollback_floor_generation||':'||placement_revision
    from atum_private.agent_home_placements where home_id=current_setting('g.home')::uuid),
  '8:8:2','the same transaction advances a genesis-only placement and its rollback floor');
select is((select generation::text||':'||expected_placement_revision||':'||manifest_sha256
    from atum_private.agent_home_checkpoints where home_id=current_setting('g.home')::uuid and state='genesis'),
  '8:2:'||repeat('8',64),'the synthetic genesis checkpoint follows the synchronized cloud generation');
select is((atum_private.agent_home_ensure(current_setting('f.owner')::uuid,
    current_setting('f.agent')::uuid)).selected_generation,8::bigint,
  'agent_home_ensure succeeds after a cloud generation advance');

select is(pg_temp.err(format($q$select atum_private.cloud_agent_home_write(%L::uuid,%L::uuid,%L::jsonb,2,null)$q$,
    current_setting('f.owner'),current_setting('f.agent'),jsonb_build_object('generation',8,
      'manifestKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/8.manifest',
      'manifestSha256',repeat('8',64),'sizeBytes',800,
      'imageDigest','sha256:'||repeat('3',64),'configDigest','sha256:'||repeat('4',64),
      'quiesced',false)::text)),
  'PT409:agent_home_generation_conflict','a genuinely stale cloud writer still gets generation_conflict');
select is((select generation from atum_private.cloud_agent_home
    where agent_principal=current_setting('f.agent')::uuid),8::bigint,
  'the rejected stale writer leaves the cloud pointer unchanged');

-- Company AI materializes its placement/genesis before the first cloud pointer.
-- Generation 1 must create that pointer and replace the placeholder manifest
-- without being mistaken for pre-existing drift.
insert into atum.principals(id,kind) values
  ('35200000-0000-4000-8000-000000000011','organization'),
  ('35200000-0000-4000-8000-000000000012','agent');
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
  home_epoch,placement_revision,selected_generation,rollback_floor_generation)
values('35200000-0000-4000-8000-000000000013','35200000-0000-4000-8000-000000000011',
  '35200000-0000-4000-8000-000000000012','cloud',1,1,1,1);
insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,
  generation,parent_generation,producing_home_epoch,expected_placement_revision,manifest_sha256,
  upload_verified,state,committed_at)
values('35200000-0000-4000-8000-000000000014','35200000-0000-4000-8000-000000000013',
  '35200000-0000-4000-8000-000000000011','35200000-0000-4000-8000-000000000012',
  1,null,1,1,repeat('0',64),true,'genesis',clock_timestamp());
select is(atum_private.cloud_agent_home_write('35200000-0000-4000-8000-000000000011',
    '35200000-0000-4000-8000-000000000012',jsonb_build_object('generation',1,
      'manifestKey','v1/35200000-0000-4000-8000-000000000011/35200000-0000-4000-8000-000000000012/generations/1.manifest',
      'manifestSha256',repeat('1',64),'sizeBytes',100,
      'imageDigest','sha256:'||repeat('7',64),'configDigest','sha256:'||repeat('8',64),
      'quiesced',false),1,null),1::bigint,
  'a placement-first cloud agent can create its initial generation-1 pointer');
select is((select generation::text||':'||manifest_sha256||':'||expected_placement_revision
    from atum_private.agent_home_checkpoints where checkpoint_id='35200000-0000-4000-8000-000000000014'),
  '1:'||repeat('1',64)||':2','the initial pointer replaces the placement placeholder in the same transaction');

-- A production-shaped safe drift can be reconciled exactly once. The helper
-- carries the migration's one-time predicate and remains ungranted for an
-- operator-only, reproducible fixed-point check.
insert into atum.principals(id,kind) values
  ('35200000-0000-4000-8000-000000000001','human'),
  ('35200000-0000-4000-8000-000000000002','agent');
insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,
  manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,
  committed_lease_generation,committed_invocation,committed_at)
values('35200000-0000-4000-8000-000000000002','35200000-0000-4000-8000-000000000001',30,
  'v1/35200000-0000-4000-8000-000000000001/35200000-0000-4000-8000-000000000002/generations/30.manifest',
  repeat('a',64),3000,'sha256:'||repeat('5',64),'sha256:'||repeat('6',64),false,29,4,null,clock_timestamp());
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
  home_epoch,placement_revision,selected_generation,rollback_floor_generation)
values('35200000-0000-4000-8000-000000000003','35200000-0000-4000-8000-000000000001',
  '35200000-0000-4000-8000-000000000002','cloud',1,4,26,26);
insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,
  generation,parent_generation,producing_home_epoch,expected_placement_revision,manifest_sha256,
  upload_verified,state,committed_at)
values('35200000-0000-4000-8000-000000000004','35200000-0000-4000-8000-000000000003',
  '35200000-0000-4000-8000-000000000001','35200000-0000-4000-8000-000000000002',
  26,null,1,4,repeat('6',64),true,'genesis',clock_timestamp());

select is(atum_private.agent_home_generation_reconcile(),1::bigint,
  'the reconcile repairs one active genesis-only cloud placement');
select is((select selected_generation::text||':'||rollback_floor_generation||':'||placement_revision
    from atum_private.agent_home_placements where home_id='35200000-0000-4000-8000-000000000003'),
  '30:30:5','the reconcile advances both placement generations and its CAS revision');
select is((select generation::text||':'||expected_placement_revision||':'||manifest_sha256
    from atum_private.agent_home_checkpoints where checkpoint_id='35200000-0000-4000-8000-000000000004'),
  '30:5:'||repeat('a',64),'the reconcile moves the sole genesis checkpoint to the cloud pointer');
select is(atum_private.agent_home_generation_reconcile(),0::bigint,
  'a second reconcile is an idempotent no-op');

select * from finish();
rollback;
