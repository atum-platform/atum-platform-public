begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

select ok(has_function_privilege('service_role', fn, 'execute')
  and not has_function_privilege('ledger_monitor', fn, 'execute')
  and not has_function_privilege('authenticated', fn, 'execute')
  and not has_function_privilege('anon', fn, 'execute')
  and not has_function_privilege('public', fn, 'execute')
  and (select prosecdef and proconfig = '{"search_path=pg_catalog, pg_temp"}' from pg_proc where oid = fn::regprocedure),
  fn || ' is a pinned service-only function')
from unnest(array['atum.admin_mc_counts()', 'atum.admin_mc_people(text,text,text,jsonb,integer,jsonb)',
  'atum.admin_mc_activity(timestamptz,integer)', 'atum.admin_mc_incidents()']) as fn;
select ok(not exists (
  select from unnest(array['public','anon','authenticated','service_role','ledger_monitor']) as role_name
  where has_function_privilege(role_name, 'atum.admin_mc_watchdog_scan(boolean)', 'execute')
), 'the scanner runs only under the migration or monitor definer');
-- CI postgres cannot SET ROLE to the monitor login. Check its effective privileges
-- directly, then exercise the same SECURITY DEFINER RPCs as the test connection.
select ok(has_schema_privilege('ledger_monitor', 'atum', 'usage')
  and not has_table_privilege('ledger_monitor', 'atum_private.admin_incidents', 'select')
  and not has_table_privilege('service_role', 'atum_private.admin_incidents', 'select'),
  'the monitor receives a narrow queue only');
select ok(has_function_privilege('ledger_monitor', fn, 'execute')
  and not has_function_privilege('service_role', fn, 'execute')
  and not has_function_privilege('authenticated', fn, 'execute')
  and not has_function_privilege('anon', fn, 'execute')
  and not has_function_privilege('public', fn, 'execute')
  and (select prosecdef and proconfig = '{"search_path=pg_catalog, pg_temp"}' from pg_proc where oid = fn::regprocedure),
  fn || ' is a pinned monitor-only function')
from unnest(array['atum.admin_mc_monitor_claim(boolean,boolean)', 'atum.admin_mc_monitor_sent(uuid[])']) as fn;

-- Exercise the same seeding entry point used by the migration.
insert into atum.principals (id,kind,created_at)
values ('05630000-0000-4000-8000-000000000004','human',now()-interval '26 hours');
select atum.admin_mc_watchdog_scan(true);
select ok(exists (select from atum_private.admin_incidents
  where dedupe_key = 'signup_stall' and closed_at is null and notified_at = now()),
  'seeding records an open pre-existing episode as already notified');
select is((select count(*) from atum.admin_mc_monitor_claim(true)),0::bigint,
  'a first monitor poll does not claim seeded episodes');
delete from atum.principals where id = '05630000-0000-4000-8000-000000000004';
select atum.admin_mc_watchdog_scan();

\ir fixtures/0435_admin_people.seed.sql
insert into atum_private.matrix_proton_topup_orders (
  owner, idempotency_key, pack_id, amount_vnd, paid_micro_protons, bonus_micro_protons,
  checkout_origin, payee_principal, purchased_by, status, created_at, paid_at)
select owner, gen_random_uuid(), pack_id, amount_vnd, paid_micro_protons, bonus_micro_protons,
  checkout_origin, payee_principal, purchased_by, status, now() - age, now() - age
from atum_private.matrix_proton_topup_orders
cross join (values (interval '8 days'), (interval '5 minutes')) ages(age)
where owner = current_setting('f.owner')::uuid;
insert into atum.principals (id,kind,created_at)
values ('05630000-0000-4000-8000-000000000005','human',now()-interval '27 hours'),
       ('05630000-0000-4000-8000-000000000001','human',now()-interval '25 hours'),
       ('05630000-0000-4000-8000-000000000002','human',now()-interval '23 hours'),
       ('05630000-0000-4000-8000-000000000003','human',
         (date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh') at time zone 'Asia/Ho_Chi_Minh') - interval '1 second');
insert into atum_private.principal_handle_names(principal,display_name,source)
select id,'MC fixture ' || right(id::text,1),'matrix_profile'
from atum.principals where id::text like '05630000%' and right(id::text,1) in ('1','2','3');

-- A recent scheduled invocation for Chi must not make her active.
insert into atum.matrix_invocations (room,event,agent,owner,executor,request_hash,sender_device,agent_device,
  fence,state,expires_at,created_at)
values ('!chi:test','$atum-occurrence-fixture','43500000-0000-4000-8000-0000000a0003',current_setting('p.expired')::uuid,
  '43500000-0000-4000-8000-0000000e0003',repeat('d',64),'ATUM_SCHEDULE','CHIMAC',
  gen_random_uuid(),'completed',now()+interval '1 hour',now()-interval '1 minute');

-- One healthy baseline, one sufficiently large window with three recent failures.
insert into atum_private.app_bot_turns (app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,
  sender_principal,payer_principal,room_kind,invocation_kind,profile,state,outcome_code,created_at,updated_at)
select '337ead93-5add-4977-b4c9-88a6cdc531bc','!mc:atum.test','$mc-'||n,repeat('b',64), at,
  '@mc:atum.test','D','05630000-0000-4000-8000-000000000001','05630000-0000-4000-8000-000000000001',
  'direct','direct','atum.turn-memory/1',case when n<=3 then 'failed' else 'published' end,
  case when n<=3 then 'app_timeout' else 'reply' end, at, at
from generate_series(1,30) n
cross join lateral (select now() - case when n<=10 then interval '2 minutes' else interval '2 hours' end as at) v;

-- Late intake must not make an old message look freshly sent.
insert into atum_private.app_bot_turns (app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,
  sender_principal,payer_principal,room_kind,invocation_kind,profile,state,outcome_code,created_at,updated_at)
values ('337ead93-5add-4977-b4c9-88a6cdc531bc','!mc:atum.test','$mc-delayed',repeat('b',64),now()-interval '1 hour',
  '@mc:atum.test','D','05630000-0000-4000-8000-000000000002','05630000-0000-4000-8000-000000000002',
  'direct','direct','atum.turn-memory/1','refused','sent_before_link',now()-interval '1 minute',now()-interval '1 minute');

-- An old answer prevents a new first-answer event. An old turn can still
-- produce a current failure, which is indexed by its outcome time.
insert into atum_private.app_bot_turns (app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,
  sender_principal,payer_principal,room_kind,invocation_kind,profile,state,outcome_code,created_at,updated_at)
select '337ead93-5add-4977-b4c9-88a6cdc531bc','!mc:atum.test','$mc-timeline-'||label,repeat('b',64),
  now()-interval '10 days', '@mc:atum.test','D','05630000-0000-4000-8000-000000000002',
  '05630000-0000-4000-8000-000000000002','direct','direct','atum.turn-memory/1',state,code,
  now()-interval '10 days',now()-age
from (values ('old', 'published', 'reply', interval '10 days'),
             ('repeat', 'published', 'reply', interval '1 hour'),
             ('late-fail', 'failed', 'app_unavailable', interval '1 hour')) as sample(label,state,code,age);

select set_config('mc.cursor', atum.admin_mc_people('all','MC fixture','name',null,1)->>'nextCursor', true);
select is(current_setting('mc.cursor')::jsonb->>'sort_name','mc fixture 1','name cursor carries its sort key');
update atum_private.principal_handle_names set display_name = 'MC fixture Z'
where principal = '05630000-0000-4000-8000-000000000001';
select is(atum.admin_mc_people('all','MC fixture','name',current_setting('mc.cursor')::jsonb,1)->'rows'->0->>'name',
  'MC fixture 2','name cursor continues after the original key when the anchor is renamed');
update atum_private.principal_handle_names set display_name = 'MC fixture 1'
where principal = '05630000-0000-4000-8000-000000000001';

select ledger.settle_usage((ledger.hold(current_setting('f.owner')::uuid, 5000000, 'usage',
  'mc-check-hold')->>'hold')::uuid, 2000000, 'mc-check-usage');
select is((atum.admin_mc_people('all','@linh')->'rows'->0->'protons'->>'balance')::numeric,
  (ledger._balances(current_setting('f.owner')::uuid)->>'available')::numeric / 1000000,
  'wallet balance is in Protons');
select is((atum.admin_mc_people('all','@linh')->'rows'->0->'protons'->>'spent7d')::numeric, 2::numeric,
  'seven-day spend is the final debit in Protons, excluding the released hold');

set local role service_role;
select is(atum.admin_mc_people('all','MC fixture','name',null,1)->>'total','3','search total precedes server pagination');
select is(atum.admin_mc_people('all','MC fixture','name',
  (atum.admin_mc_people('all','MC fixture','name',null,1)->>'nextCursor')::jsonb,1)->'rows'->0->>'name',
  'MC fixture 2','name cursor continues with the next person');
select is(atum.admin_mc_people('active_now','MC fixture')->>'total','1','app sender is active');
select is(atum.admin_mc_people('active_now','Chi Lê')->>'total','0','scheduled invocation is excluded');
select is(atum.admin_mc_people('stuck','MC fixture 1')->>'total','1','an answered person without a handle is still stuck after 24h');
select is(atum.admin_mc_people('stuck','MC fixture 2')->>'total','0','an unsigned handle under 24h is not stuck');
select is(atum.admin_mc_people('stuck','@bao')->>'total','1','an old signup with a handle and no first answer is stuck');
select is(atum.admin_mc_people('new_today','MC fixture 3')->>'total','0','the local day excludes the second before midnight');
select is(atum.admin_mc_people('failing','MC fixture')->'rows'->0->'lastFailure'->>'code','app_timeout',
  'app failures use a stable code');
select is(atum.admin_mc_people('spent_money','@linh')->>'total','1','paid top-up qualifies as spent money');
select is(atum.admin_mc_people('all','Linh')->'rows'->0->'assistants'->0->>'status','unknown','status awaits S2');
select is(atum.admin_mc_people('all','Linh')->'rows'->0->>'surface',null,'last-turn client surface is unknown');
select is(atum.admin_mc_people('all','an-email@example.test','name',null,50,
  '{"issuer":"https://authority.test/","subjects":["01JDRVCMPNXQ7R8S9T0V2W3X4Y"]}')->>'total','1','MAS email match is applied before paging');
select is(atum.admin_mc_people('all','an-email@example.test','name',null,50,
  '{"issuer":"https://other.test/","subjects":["01JDRVCMPNXQ7R8S9T0V2W3X4Y"]}')->>'total','0','MAS subjects are issuer scoped');
select is((atum.admin_mc_counts()->>'newToday')::bigint,
  (select count(*) from atum.principals where kind='human' and created_at between
    (date_trunc('day',now() at time zone 'Asia/Ho_Chi_Minh') at time zone 'Asia/Ho_Chi_Minh') and now()),
  'counts anchor today to Vietnam midnight');
select ok(atum.admin_mc_activity(now()-interval '3 hours') @> '[{"kind":"turn_failed","problem":true}]',
  'recent failures appear as problems');
select ok(atum.admin_mc_activity(now()-interval '3 hours') @>
  '[{"kind":"first_answer","userId":"05630000-0000-4000-8000-000000000001"}]',
  'the activity window includes a real first answer');
select ok(not (atum.admin_mc_activity(now()-interval '3 hours') @>
  '[{"kind":"first_answer","userId":"05630000-0000-4000-8000-000000000002"}]'),
  'an earlier answer outside the window suppresses a repeat inside it');
select ok(atum.admin_mc_activity(now()-interval '3 hours') @>
  '[{"kind":"turn_failed","userId":"05630000-0000-4000-8000-000000000002"}]',
  'an old turn with a recent outcome appears in the failure window');
select is(jsonb_array_length(atum.admin_mc_activity(now()-interval '30 days',1)),1,'activity respects its limit');
select ok((atum.admin_mc_activity(now()-interval '30 days')::text || atum.admin_mc_people()::text) not like
  '%SECRET%', 'top-up checkout and Google ciphertext never surface');
reset role;
select ok(atum.admin_mc_watchdog_scan() >= 4,'scanner detects new incidents');
select is((select count(*) from atum_private.admin_incidents where kind='signup_stall' and closed_at is null),
  1::bigint, 'multiple stalled signups share one open episode');
select ok(exists (select from atum_private.admin_incidents
  where kind='signup_stall' and notified_at is null and person is null
    and split_part(detail, ' ', 1)::integer >= 2 and detail like '%Sample by signup age:%'),
  'the new aggregate episode includes the count and a non-identifying sample');
select results_eq(
  $$select dedupe_key from atum_private.admin_incidents where kind='topup_not_credited' and closed_at is null$$,
  $$select 'topup_not_credited:matrix:' || id from atum_private.matrix_proton_topup_orders
    where owner=current_setting('f.owner')::uuid and paid_at=now()-interval '2 days'$$,
  'only the uncredited payment between seven days and fifteen minutes old opens an incident');
set local role service_role;
select ok(atum.admin_mc_incidents() @> '[{"kind":"signup_stall"},{"kind":"turn_failures"},{"kind":"app_failure_rate"},{"kind":"topup_not_credited"}]',
  'all four live signals are visible');
select ok(atum.admin_mc_incidents()::text not like '%assistant_crashloop%', 'crashloop stays dormant');
reset role;

select is((select count(*) from atum.admin_mc_monitor_claim(false)),0::bigint,'scan still runs with Telegram unconfigured');
create temporary table first_claim (alert jsonb);
insert into first_claim select atum.admin_mc_monitor_claim(false, true);
select results_eq($$select distinct alert->>'level' from first_claim$$, $$values ('P1'::text)$$,
  'an email-only monitor can claim P1 incidents');
insert into first_claim select atum.admin_mc_monitor_claim(true);
select ok((select count(*) >= 4 from first_claim),'configured monitor can claim an incident batch');
select ok(not exists (select from first_claim where alert ?| array['userId','person','dedupe_key']),
  'Telegram claims omit person identity');
select is((select count(*) from atum.admin_mc_monitor_claim(true)),0::bigint,'overlapping poll cannot send again');
select lives_ok($$select atum.admin_mc_monitor_sent(array(select (alert->>'id')::uuid from first_claim))$$,
  'monitor records successful delivery');

update atum_private.admin_incidents set cooldown_until=now()-interval '1 second';
select is((select count(*) from atum.admin_mc_monitor_claim(true)),0::bigint,
  'an acknowledged open episode stays quiet after cooldown');
select ledger.topup(owner,paid_micro_protons,'matrix-payos:'||order_code,'mc-credit-repair:'||id)
from atum_private.matrix_proton_topup_orders where owner=current_setting('f.owner')::uuid and status='paid';
select atum.admin_mc_watchdog_scan();
select ok(exists (select from atum_private.admin_incidents where kind='topup_not_credited' and closed_at is not null),
  'exact beneficiary and order ledger credit resolves the incident');
select ok(not (atum.admin_mc_activity() @> '[{"kind":"topup_not_credited"}]'),
  'resolved top-up discrepancy leaves the current stream');

-- The 0560 suite also runs at its own migration ceiling. With D1 present,
-- advance through the real trigger-guarded states while the profile still exists.
select to_regclass('atum_private.account_deletion_requests') is not null as has_d1 \gset
\if :has_d1
insert into atum.principals (id,kind)
values ('05600000-0000-4000-8000-000000000001','human');
insert into atum_private.principal_handle_names(principal,display_name,source)
values ('05600000-0000-4000-8000-000000000001','MC deletion fixture','matrix_profile');
set local role service_role;
select is(atum.admin_mc_people('all','MC deletion fixture')->>'total','1',
  'the profile is visible before deletion');
reset role;

insert into atum_private.account_deletion_requests
  (principal,idempotency_key,body_digest,recovery_bearer_hash,mas_subject,status_token_hash,
   requested_at,completes_by,apple_code_presented)
values ('05600000-0000-4000-8000-000000000001','mc-deletion',repeat('a',64),repeat('b',64),
  'MC_DELETION_SUBJECT',repeat('c',64),now(),now()+interval '1 day',false);
update atum.principals set state='deleting' where id='05600000-0000-4000-8000-000000000001';
set local role service_role;
select ok(report->'rows' = '[]'::jsonb and report->>'total' = '0'
  and report->'filterCounts'->>'all' = '0', 'pending deletion excludes the profile and its filter count')
from (select atum.admin_mc_people('all','MC deletion fixture') as report) result;
reset role;

update atum_private.account_deletion_requests
set state='completed', mas_subject=null, mas_lock_confirmed_at=now(), completed_at=now()
where principal='05600000-0000-4000-8000-000000000001';
update atum.principals set state='deleted' where id='05600000-0000-4000-8000-000000000001';
set local role service_role;
select is(atum.admin_mc_people('all','MC deletion fixture')->'rows','[]'::jsonb,
  'completed deletion keeps the profile out of the list');
reset role;
\endif

select * from finish();
rollback;
