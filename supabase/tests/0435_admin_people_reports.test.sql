begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- Grants and shape: two STABLE pinned security definers callable by service_role only, and
-- one internal facts helper nobody but the owner role may call.
select ok((select prosecdef and provolatile='s' and proconfig='{"search_path=pg_catalog, pg_temp"}'
  from pg_proc where oid=fn::regprocedure), fn||' is a stable pinned security definer')
from unnest(array['atum.admin_report_people(integer)','atum.admin_user_detail(uuid,integer,timestamptz,text)']) fn;
select ok(has_function_privilege('service_role',fn,'EXECUTE')
  and not has_function_privilege('anon',fn,'EXECUTE')
  and not has_function_privilege('authenticated',fn,'EXECUTE')
  and not has_function_privilege('public',fn,'EXECUTE'), fn||' is service_role only')
from unnest(array['atum.admin_report_people(integer)','atum.admin_user_detail(uuid,integer,timestamptz,text)']) fn;
select ok(not has_function_privilege('service_role','atum_private.admin_people_facts(uuid[])','EXECUTE')
  and not has_function_privilege('authenticated','atum_private.admin_people_facts(uuid[])','EXECUTE')
  and not has_function_privilege('anon','atum_private.admin_people_facts(uuid[])','EXECUTE'),
  'the facts helper is reachable only through the two reports');

\ir fixtures/0435_admin_people.seed.sql
-- Preserve an explicit historical trial in the report/timeline fixture. The new
-- compatibility acceptance no longer manufactures one.
insert into atum.cloud_trials(owner,offer_version,state,starts_at,ends_at,accepted_at)
 values(current_setting('f.owner')::uuid,161,'expired',clock_timestamp()-interval '8 days',
 clock_timestamp()-interval '1 day',clock_timestamp()-interval '8 days');

-- Browser roles are refused outright; service_role reads.
set local role authenticated;
select throws_ok('select atum.admin_report_people()', '42501', null, 'authenticated cannot list people');
select throws_ok($$select atum.admin_user_detail('43500000-0000-4000-8000-000000000002')$$, '42501', null,
  'authenticated cannot read a person');
reset role;
set local role anon;
select throws_ok('select atum.admin_report_people()', '42501', null, 'anon cannot list people');
reset role;
set local role service_role;
select lives_ok('select atum.admin_report_people()', 'service_role lists people');
select lives_ok($$select atum.admin_user_detail('43500000-0000-4000-8000-000000000002')$$, 'service_role reads a person');
reset role;

create temporary table people_report as select atum.admin_report_people() r;
create temporary table people_rows as select p from people_report, jsonb_array_elements(r->'people') p;
create function pg_temp.person(p_id text) returns jsonb language sql as $$
  select p from people_rows where p->>'id' = p_id
$$;

-- Directory: humans only (suspended included), newest first, totals over every human.
select is((select count(*) from people_rows), (select count(*) from atum.principals where kind = 'human'),
  'every human principal is listed');
select ok(pg_temp.person('43500000-0000-4000-8000-000000000004') is not null, 'suspended people are listed');
select ok(pg_temp.person('43500000-0000-4000-8000-00000000a001') is null
  and pg_temp.person('43500000-0000-4000-8000-00000000c001') is null
  and pg_temp.person(current_setting('f.agent')) is null, 'agents, apps and organizations are not people');
select ok(not exists (select 1 from (select (p.v->>'signed_up_at')::timestamptz as at,
    lag((p.v->>'signed_up_at')::timestamptz) over (order by p.i) as prev
  from people_report, jsonb_array_elements(r->'people') with ordinality p(v, i)) x where x.at > x.prev),
  'newest sign-up first');
select is((select (r->'totals'->>'people')::int from people_report),
  (select count(*)::int from atum.principals where kind = 'human'), 'totals: people');
select is((select (r->'totals'->>'signups_30d')::int from people_report),
  (select count(*)::int from atum.principals where kind = 'human' and created_at >= now() - interval '30 days'),
  'totals: rolling 30-day sign-ups leave out the 40-day-old account');
select ok((select (r->'totals'->>'active_7d')::int >= 2 and (r->'totals'->>'active_today')::int >= 1
  and (r->'totals'->>'signups_today')::int >= 1 from people_report), 'totals: activity and today counts');
select is((select r->>'time_zone' from people_report), 'Asia/Ho_Chi_Minh', 'today is the owner''s day');
select is((select r->>'truncated' from people_report), 'false', 'not truncated under the cap');
select is(jsonb_array_length(atum.admin_report_people(1)->'people'), 1, 'the limit applies');
select is(atum.admin_report_people(1)->>'truncated', 'true', 'a capped list says it is truncated');
select is(jsonb_array_length(atum.admin_report_people(0)->'people'), 1, 'the limit clamps to at least one');

-- Linh: every column the console renders.
select is(pg_temp.person(current_setting('f.owner'))->>'handle', 'linh', 'handle from the assigned alias');
select is(pg_temp.person(current_setting('f.owner'))->>'display_name', 'Linh Trần', 'display name');
select is(pg_temp.person(current_setting('f.owner'))->>'mas_user', '01JDRVCMPNXQ7R8S9T0V2W3X4Y', 'MAS subject for the email join');
select is(pg_temp.person(current_setting('f.owner'))->>'matrix_user', '@user-0a1b:authority.test', 'Matrix user');
select is(pg_temp.person(current_setting('f.owner'))->>'google_email', 'linh.google@example.test', 'pinned Google email');
select is(pg_temp.person(current_setting('f.owner'))->'assistants'->>'active', '1', 'assistant count');
select is(pg_temp.person(current_setting('f.owner'))->'assistants'->'list'->0->>'name', (select display_name from atum.assistants where principal = current_setting('f.agent')::uuid), 'assistant names follow the canonical row');
select is(pg_temp.person(current_setting('f.owner'))->'cloud'->>'state', 'trial_expired', 'cloud: historical expired trial');
select is(pg_temp.person(current_setting('f.owner'))->'cloud'->>'agents', '1', 'cloud: enrolled assistants');
select is(pg_temp.person(current_setting('f.owner'))->'protons'->>'available', ledger._balances(current_setting('f.owner')::uuid)->>'available', 'Proton balance follows the actual wallet');
select is(pg_temp.person(current_setting('f.owner'))->>'turns_7d', '4', 'turns in 7 days include the meeting follow-up');
select is(pg_temp.person(current_setting('f.owner'))->>'messages_7d', '3', 'messages in 7 days leave out meeting follow-ups');
select is(pg_temp.person(current_setting('f.owner'))->'companies'->>'count', '1', 'Team Spaces joined');
select is(pg_temp.person(current_setting('f.owner'))->'companies'->'list'->0->>'name', 'Hoa Sen Studio', 'Team Space names');
select ok((pg_temp.person(current_setting('f.owner'))->>'last_active_at')::timestamptz >= now() - interval '1 minute',
  'last active is the newest turn');

-- The other billing states mirror atum.cloud_entitlement.
select is(pg_temp.person('43500000-0000-4000-8000-000000000002')->'cloud'->>'state', 'paid', 'paid access is paid');
select is(pg_temp.person('43500000-0000-4000-8000-000000000002')->'cloud'->>'reason', 'paid_access', 'paid reason');
select is(pg_temp.person('43500000-0000-4000-8000-000000000002')->>'turns_7d', '0', 'idle person has no turns');
select ok(pg_temp.person('43500000-0000-4000-8000-000000000002')->>'last_active_at' is null, 'never active');
select is(pg_temp.person('43500000-0000-4000-8000-000000000003')->'cloud'->>'state', 'trial_expired', 'expired trial');
select is(pg_temp.person('43500000-0000-4000-8000-000000000003')->>'messages_7d', '1', 'a Mac turn counts as a message');
select is(pg_temp.person('43500000-0000-4000-8000-000000000003')->'assistants'->'list'->0->>'name', 'Mây', 'Chi''s assistant');
select is(pg_temp.person('43500000-0000-4000-8000-000000000004')->'cloud'->>'reason', 'no_offer', 'no offer at all');
select is(pg_temp.person('43500000-0000-4000-8000-000000000004')->>'state', 'suspended', 'principal state is shown');

-- Detail: null for anything that is not a person.
select ok(atum.admin_user_detail(gen_random_uuid()) is null, 'unknown id: null');
select ok(atum.admin_user_detail(current_setting('f.agent')::uuid) is null, 'an agent is not a person');
select ok(atum.admin_user_detail('43500000-0000-4000-8000-00000000a001') is null, 'an app is not a person');
select ok(atum.admin_user_detail(null) is null, 'null id: null');

create temporary table linh as select atum.admin_user_detail(current_setting('f.owner')::uuid, 100) d;
create temporary table linh_events as select e from linh, jsonb_array_elements(d->'events') e;
select is((select d->'profile' from linh), pg_temp.person(current_setting('f.owner')), 'profile is the directory row');
select ok((select d ?& array['profile','assistants','companies','devices','days','events','next','generated_at'] from linh),
  'detail sections present');
select is((select jsonb_array_length(d->'days') from linh), 30, 'thirty owner-local days');
select is((select sum((x->>'turns')::int)::int from linh, jsonb_array_elements(d->'days') x), 4, 'daily turns add up');
select is((select sum((x->>'messages')::int)::int from linh, jsonb_array_elements(d->'days') x), 3, 'daily messages add up');
select ok((select bool_and(e ? 'kind' and e ? 'at' and e ? 'key' and e ? 'summary') from linh_events), 'every event has kind, time, key, summary');
select ok((select array_agg(distinct e->>'kind') from linh_events) @> array['signup','handle','assistant','turn','cloud',
  'trial','money','team_space','device','google'], 'timeline covers each recorded activity');
select is((select e->>'duration_seconds' from linh_events where e->>'key' = 'turn:43500000-0000-4000-8000-0000000f0001'),
  '42.0', 'turn duration from settle time');
select is((select e->>'outcome' from linh_events where e->>'key' = 'turn:43500000-0000-4000-8000-0000000f0002'),
  'failed', 'turn outcome');
select is((select e->>'assistant' from linh_events where e->>'key' = 'turn:43500000-0000-4000-8000-0000000f0001'),
  (select display_name from atum.assistants where principal = current_setting('f.agent')::uuid), 'turn assistant follows the canonical row');
select is((select e->>'place' from linh_events where e->>'key' = 'turn:43500000-0000-4000-8000-0000000f0001'),
  'cloud', 'cloud turn place');
select is((select e->>'summary' from linh_events where e->>'key' = 'turn:43500000-0000-4000-8000-0000000f0003'),
  'Meeting turn', 'meeting follow-ups are labelled');
select ok((select (e->>'charged_micro_protons')::bigint = 0 from linh_events
  where e->>'kind' = 'turn' and e ? 'charged_micro_protons' limit 1), 'a trial-funded turn charged nothing');
select is((select (e->>'amount_micro_protons')::bigint from linh_events where e->>'summary' = 'Proton top-up credited'),
  100000000000::bigint, 'top-up credit amount from the ledger');
select is((select (e->>'amount_vnd')::bigint from linh_events where e->>'summary' like 'Top-up order%'),
  95000::bigint, 'top-up order amount in VND');
select ok(exists (select 1 from linh_events where e->>'summary' = 'Created Team Space Hoa Sen Studio')
  and exists (select 1 from linh_events where e->>'summary' = 'Joined Team Space Hoa Sen Studio'), 'Team Space events');
select is((select jsonb_array_length(d->'devices') from linh), 1, 'connected Macs');
select is((select d->'assistants'->0->>'cloud' from linh), 'active', 'assistant cloud state');
select is((select (d->'assistants'->0->>'turns_30d')::int from linh), 4, 'assistant turns in 30 days');
select is((select d->'companies'->0->>'role' from linh), 'admin', 'Team Space role');
select ok(not exists (select 1 from (select (e.v->>'at')::timestamptz as at, e.v->>'key' as key,
    lag((e.v->>'at')::timestamptz) over (order by e.i) as prev_at, lag(e.v->>'key') over (order by e.i) as prev_key
  from linh, jsonb_array_elements(d->'events') with ordinality e(v, i)) x where (x.at, x.key) > (x.prev_at, x.prev_key)),
  'newest event first');

-- The window is thirty days: Bảo signed up 40 days ago.
select ok(not exists (select 1 from jsonb_array_elements(atum.admin_user_detail('43500000-0000-4000-8000-000000000002')->'events') e
  where e->>'kind' = 'signup'), 'events older than 30 days are left out');
select is((select e->>'outcome' from jsonb_array_elements(
  atum.admin_user_detail('43500000-0000-4000-8000-000000000003')->'events') e where e->>'kind' = 'turn'),
  'completed', 'a Mac turn without a cloud outcome shows its state');
select ok(exists (select 1 from jsonb_array_elements(
  atum.admin_user_detail('43500000-0000-4000-8000-000000000003')->'events') e where e->>'summary' = 'Cloud trial ended'),
  'an ended trial is on the timeline');

-- Pagination: pages of three walk the whole timeline without overlap.
create temporary table pages(n int, e jsonb);
do $$
declare v_next jsonb := null; v_page jsonb; v_n int := 0;
begin
  loop
    v_n := v_n + 1;
    v_page := atum.admin_user_detail(current_setting('f.owner')::uuid, 3,
      (v_next->>'before_at')::timestamptz, v_next->>'before_key');
    insert into pages select v_n, e from jsonb_array_elements(v_page->'events') e;
    v_next := v_page->'next';
    exit when v_next is null or jsonb_typeof(v_next) = 'null' or v_n > 20;
  end loop;
end $$;
select ok((select max(c) from (select n, count(*) c from pages group by n) x) = 3, 'a page holds at most the limit');
select is((select count(*) from pages), (select count(*) from linh_events), 'pages cover every event');
select is((select count(distinct e->>'key') from pages), (select count(*) from pages), 'no event repeats across pages');
select is(jsonb_array_length(atum.admin_user_detail(current_setting('f.owner')::uuid, 0)->'events'), 1, 'limit clamps to one');
select ok(jsonb_array_length(atum.admin_user_detail(current_setting('f.owner')::uuid, 1000)->'events') <= 100, 'limit clamps to 100');

-- Held 0190 is optional. Exercise its real table when installed, including scope,
-- window and amount projection; then hide it to prove the same function still works.
select to_regclass('atum_private.matrix_proton_topup_refunds') is not null as refunds_installed \gset
\if :refunds_installed
insert into atum_private.matrix_proton_topup_refunds
  (request_id, owner, category, actor, incoming_reference, amount_vnd, created_at)
values
  ('admin-people-refund', current_setting('f.owner')::uuid, 'uncredited', 'test', 'SECRETREFUND1', 95000, now()),
  ('admin-people-refund-other', current_setting('p.paid')::uuid, 'uncredited', 'test', 'SECRETREFUND2', 70000, now()),
  ('admin-people-refund-old', current_setting('f.owner')::uuid, 'uncredited', 'test', 'SECRETREFUND3', 50000, now() - interval '40 days');
select is((select count(*) from jsonb_array_elements(
  atum.admin_user_detail(current_setting('f.owner')::uuid, 100)->'events') e
  where e->>'key' like 'topup_refund:%'), 1::bigint, 'refunds are scoped to person and thirty days');
select ok((select e->>'summary' = 'Top-up refund (uncredited)' and e->>'outcome' = 'awaiting_transfer'
  and (e->>'amount_vnd')::bigint = 95000 and (e->>'amount_micro_protons')::bigint = 0
  from jsonb_array_elements(atum.admin_user_detail(current_setting('f.owner')::uuid, 100)->'events') e
  where e->>'key' like 'topup_refund:%'), 'installed refunds retain timeline fields and amounts');
select ok(atum.admin_user_detail(current_setting('f.owner')::uuid, 100)::text !~ 'SECRETREFUND',
  'refund bank references stay private');
alter table atum_private.matrix_proton_topup_refunds rename to admin_people_test_hidden_refunds;
\endif
select lives_ok($$select atum.admin_user_detail(current_setting('f.owner')::uuid, 100)$$,
  'detail works without held refund table');
select is((select count(*) from jsonb_array_elements(
  atum.admin_user_detail(current_setting('f.owner')::uuid, 100)->'events') e
  where e->>'key' like 'topup_refund:%'), 0::bigint, 'absent refund table contributes no events');
\if :refunds_installed
alter table atum_private.admin_people_test_hidden_refunds rename to matrix_proton_topup_refunds;
\endif

-- Never: payment details, checkout URLs, tokens, ciphertext or request hashes.
select ok((select r::text from people_report) !~ '(SECRET|pay\.example\.test|0001112223|970422|bbbbbbbbbbbbbbbb)'
  and (select d::text from linh) !~ '(SECRET|pay\.example\.test|0001112223|970422|bbbbbbbbbbbbbbbb|v1\.AAAA)',
  'no payment details, checkout URL, refresh token or request hash');
select ok((select d::text from linh) !~ 'linh\.google@example\.test' or
  (select count(*) from regexp_matches((select d::text from linh), 'linh\.google@example\.test', 'g')) = 1,
  'the pinned Google email appears once, in the profile');

select * from finish();
rollback;
