begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(4);

-- The gateway connects as ledger_service. EXECUTE on these functions (0159) is unusable without
-- USAGE on their schema; the test database user cannot assume ledger_service, so the privileges
-- that the gateway's call resolves against are asserted directly.
select ok(has_schema_privilege('ledger_service','atum','USAGE'), 'the gateway role can resolve atum functions');
select ok(has_function_privilege('ledger_service','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE'),
  'the gateway role can run the cloud model grant check');
select ok((select prosecdef from pg_proc where oid='atum.cloud_model_grant_check(text,uuid,text)'::regprocedure),
  'the grant check runs as its owner, so schema usage is all the gateway needs');
select ok(not has_table_privilege('ledger_service','atum.principals','SELECT'), 'usage grants no table access');

select * from finish();
rollback;
