-- 0308: atum.cloud_seats() counts exactly the seats admission counts, and only for the monitor's read-only login.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

-- ── Surface and privileges ─────────────────────────────────────────────────────────────
select is((select p.provolatile::text from pg_proc p where p.oid='atum.cloud_seats()'::regprocedure),'s',
  'cloud_seats is STABLE, so it can only read');
select ok(has_function_privilege('ledger_monitor','atum.cloud_seats()','EXECUTE')
    and not has_function_privilege('service_role','atum.cloud_seats()','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_seats()','EXECUTE')
    and not has_function_privilege('anon','atum.cloud_seats()','EXECUTE')
    and not has_function_privilege('public','atum.cloud_seats()','EXECUTE'),
  'only ledger_monitor may run it');
select ok(has_schema_privilege('ledger_monitor','atum','USAGE')
    and not has_table_privilege('ledger_monitor','atum_private.cloud_enrollments','SELECT'),
  'the login resolves the name but has no table privilege');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
  where oid='atum.cloud_seats()'::regprocedure),'security definer with the pinned search path');

-- ── The numbers ───────────────────────────────────────────────────────────────────────
select is(atum.cloud_seats(),jsonb_build_object('profile','atum.cloud-seats/1','used',1,'capacity',2),
  'one trusted enrollment on the capacity-2 controller');
select is((atum.cloud_seats()->>'used')::bigint,
  (select count(*) from atum_private.cloud_enrollments e where e.controller='16100000-0000-4000-8000-000000000001'
    and e.state not in ('revoking','revoked')),'used is the count admission compares to capacity');
insert into atum_private.cloud_controllers(id,active,capacity) values('16100000-0000-4000-8000-000000000002',true,98);
select is((atum.cloud_seats()->>'capacity')::bigint,100::bigint,'capacity sums the active controllers');
insert into atum_private.cloud_controllers(id,active,capacity,retired_at)
  values('16100000-0000-4000-8000-000000000003',true,50,clock_timestamp());
insert into atum_private.cloud_controllers(id,active,capacity) values('16100000-0000-4000-8000-000000000004',false,50);
select is((atum.cloud_seats()->>'capacity')::bigint,100::bigint,'a retired or inactive controller adds no capacity');
update atum_private.cloud_enrollments set state='revoking';
select is((atum.cloud_seats()->>'used')::bigint,0::bigint,'a revoking enrollment has released its seat');
update atum_private.cloud_enrollments set state='revoked';
select is((atum.cloud_seats()->>'used')::bigint,0::bigint,'a revoked enrollment holds no seat');
update atum_private.cloud_enrollments set state='active';
select is((atum.cloud_seats()->>'used')::bigint,1::bigint,'an active enrollment holds one');
update atum_private.cloud_controllers set retired_at=clock_timestamp() where id='16100000-0000-4000-8000-000000000001';
select is((atum.cloud_seats()->>'used')::bigint,0::bigint,'a seat on a retired controller is not counted against live capacity');
select is((select array_agg(k order by k) from jsonb_object_keys(atum.cloud_seats()) k),array['capacity','profile','used'],
  'counts only: three keys, no identifier');

select * from finish();
rollback;
