begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create temporary table notice_owner as select (atum.matrix_resolve_principal('https://notice-pgtap.test','owner')->>'principal')::uuid id;
create temporary table notice_agent as select atum.matrix_assign_agent((select id from notice_owner),'https://notice-pgtap.test','notice-agent','@notice:notice-pgtap.test') id;
create temporary table notice_enroll as select atum.matrix_executor_begin((select id from notice_owner),'20600000-0000-4000-9000-000000000099','enroll') r;
select atum.matrix_executor_finish((select id from notice_owner),'20600000-0000-4000-9000-000000000099',
  (select (r->>'operationId')::uuid from notice_enroll),'NoticePgSession',clock_timestamp()+interval '1 hour');
create temporary table notice_lease as select atum.matrix_executor_lease((select id from notice_owner),
  '{"operation":"acquire","executorId":"20600000-0000-4000-9000-000000000099","protocol":2}') r;
create function pg_temp.notice_input() returns jsonb language sql as $$
  select jsonb_build_object('operation','claim','executorId','20600000-0000-4000-9000-000000000099',
    'leaseToken',(select r->>'leaseToken' from notice_lease),'roomId','!notice:notice-pgtap.test',
    'day',(clock_timestamp() at time zone 'UTC')::date,'dailyTurns',1);
$$;
select is(atum.matrix_group_notice((select id from notice_owner),pg_temp.notice_input())->>'state','not_paused','empty canonical room does not reserve');
select is((select count(*) from atum_private.matrix_group_room_policies where owner=(select id from notice_owner)),0::bigint,'free arbitrary-room request creates no policy rows');
select atum.matrix_invocation((select id from notice_owner),jsonb_build_object('operation','claim',
  'executorId','20600000-0000-4000-9000-000000000099','roomId','!notice:notice-pgtap.test','eventId','$spent',
  'requestHash',repeat('a',64),'senderDevice','OWNER','protocol',2,'admission','automatic',
  'leaseToken',(select r->>'leaseToken' from notice_lease),'group',jsonb_build_object('mode','meeting','dailyTurns',1)));
create temporary table notice_grant as select atum.matrix_group_notice((select id from notice_owner),pg_temp.notice_input()) r;
select is((select r->>'state' from notice_grant),'publish','exhausted canonical cap grants publication');
select is(atum.matrix_group_notice((select id from notice_owner),pg_temp.notice_input()),(select r from notice_grant),'lost claim ACK has identical binding and transaction');
select is(atum.matrix_group_notice((select id from notice_owner),pg_temp.notice_input()||'{"dailyTurns":2}')->>'state','not_paused','raised cap refuses paused copy');
select throws_ok(format('select atum.matrix_group_notice(%L::uuid,%L::jsonb)',(select id from notice_owner),pg_temp.notice_input()||'{"owner":"forged"}'),'P0001','matrix_invalid','client cannot write authority fields');
select throws_ok(format('select atum.matrix_group_notice(%L::uuid,%L::jsonb)',(select id from notice_owner),pg_temp.notice_input()||'{"leaseToken":"20600000-0000-4000-8000-000000000001"}'),'P0001','matrix_denied','wrong lease cannot publish');
select atum.matrix_group_notice((select id from notice_owner),(pg_temp.notice_input()-'dailyTurns')||'{"operation":"published","publishedEvent":"$notice"}');
select is(atum.matrix_group_notice((select id from notice_owner),pg_temp.notice_input())->>'eventId','$notice','canonical receipt suppresses another notice');
select is((select count(*) from atum.matrix_invocations where owner=(select id from notice_owner)),1::bigint,'notice created no invocation');
select ok(not has_function_privilege('authenticated','atum.matrix_group_notice(uuid,jsonb)','EXECUTE'),'authenticated direct RPC refused');
select ok(not has_function_privilege('anon','atum.matrix_group_notice(uuid,jsonb)','EXECUTE'),'anonymous RPC refused');
select ok(has_function_privilege('service_role','atum.matrix_group_notice(uuid,jsonb)','EXECUTE'),'only existing trusted route calls RPC');
select * from finish();
rollback;
