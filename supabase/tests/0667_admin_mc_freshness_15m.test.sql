begin isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions, pg_catalog;
select plan(24);

-- 1. Security attributes and least-privilege ACLs preserved.
select ok(
  (select prosecdef and array_to_string(proconfig, ',') = 'search_path=pg_catalog, pg_temp'
     from pg_proc where oid = 'atum.admin_mc_freshness()'::regprocedure),
  'admin_mc_freshness stays SECURITY DEFINER with pinned search_path'
);
select ok(
  (select prosecdef and array_to_string(proconfig, ',') = 'search_path=pg_catalog, pg_temp'
     from pg_proc where oid = 'atum.admin_mc_monitor_watermark(text)'::regprocedure),
  'admin_mc_monitor_watermark stays SECURITY DEFINER with pinned search_path'
);
select ok(
  has_function_privilege('service_role', 'atum.admin_mc_freshness()', 'execute')
  and not has_function_privilege('public', 'atum.admin_mc_freshness()', 'execute')
  and not has_function_privilege('anon', 'atum.admin_mc_freshness()', 'execute')
  and not has_function_privilege('authenticated', 'atum.admin_mc_freshness()', 'execute')
  and not has_function_privilege('ledger_monitor', 'atum.admin_mc_freshness()', 'execute')
  and not has_function_privilege('atum_admin_activity_collector', 'atum.admin_mc_freshness()', 'execute'),
  'admin_mc_freshness execute remains service_role-only'
);
select ok(
  has_function_privilege('ledger_monitor', 'atum.admin_mc_monitor_watermark(text)', 'execute')
  and has_schema_privilege('ledger_monitor', 'atum', 'usage')
  and not has_function_privilege('public', 'atum.admin_mc_monitor_watermark(text)', 'execute')
  and not has_function_privilege('anon', 'atum.admin_mc_monitor_watermark(text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.admin_mc_monitor_watermark(text)', 'execute')
  and not has_function_privilege('service_role', 'atum.admin_mc_monitor_watermark(text)', 'execute')
  and not has_function_privilege('atum_admin_activity_collector', 'atum.admin_mc_monitor_watermark(text)', 'execute'),
  'admin_mc_monitor_watermark execute remains ledger_monitor-only'
);
select ok(
  not has_table_privilege('ledger_monitor', 'atum_private.admin_mc_watermarks', 'select')
  and not has_table_privilege('ledger_monitor', 'atum_private.admin_mc_native_activity', 'select'),
  'ledger_monitor gets no direct table access on Mission Control private tables'
);

-- 2. Clean watermark state: unobserved Synapse reports unavailable and NULL watermark.
delete from atum_private.admin_mc_watermarks where source in ('synapse', 'watchdog', 'cloudflare', 'sentry');

select is(
  array[
    atum.admin_mc_freshness()#>>'{counts,status}',
    atum.admin_mc_freshness()#>>'{people,status}',
    atum.admin_mc_freshness()#>>'{activity,status}'
  ],
  array['unavailable', 'unavailable', 'unavailable'],
  'unobserved Synapse reports unavailable across counts, people, and activity'
);
select is(
  atum.admin_mc_monitor_watermark('synapse'),
  null::timestamptz,
  'unobserved Synapse watermark returns NULL'
);

-- 3. Synapse freshness threshold is now 15 minutes (4m and 14m50s stay fresh; 15m01s is stale).
insert into atum_private.admin_mc_watermarks(source, observed_at, through_at, since_at, stream_ordering)
values ('synapse', now() - interval '4 minutes', now() - interval '4 minutes', now() - interval '1 day', 100);

select is(
  array[
    atum.admin_mc_freshness()#>>'{counts,status}',
    atum.admin_mc_freshness()#>>'{people,status}',
    atum.admin_mc_freshness()#>>'{activity,status}'
  ],
  array['fresh', 'fresh', 'fresh'],
  '4-minute-old Synapse watermark stays fresh under the 5-minute cadence'
);

update atum_private.admin_mc_watermarks
   set observed_at = now() - interval '14 minutes 50 seconds',
       through_at = now() - interval '14 minutes 50 seconds'
 where source = 'synapse';

select is(
  array[
    atum.admin_mc_freshness()#>>'{counts,status}',
    atum.admin_mc_freshness()#>>'{people,status}',
    atum.admin_mc_freshness()#>>'{activity,status}'
  ],
  array['fresh', 'fresh', 'fresh'],
  '14m50s-old Synapse watermark stays fresh within the 15-minute threshold'
);

update atum_private.admin_mc_watermarks
   set observed_at = now() - interval '15 minutes 1 second',
       through_at = now() - interval '15 minutes 1 second'
 where source = 'synapse';

select is(
  array[
    atum.admin_mc_freshness()#>>'{counts,status}',
    atum.admin_mc_freshness()#>>'{people,status}',
    atum.admin_mc_freshness()#>>'{activity,status}'
  ],
  array['stale', 'stale', 'stale'],
  '15m01s-old Synapse watermark becomes stale across counts, people, and activity'
);

-- 4. Non-Synapse thresholds (watchdog 10m, cloudflare 3h) and labels stay unchanged.
insert into atum_private.admin_mc_watermarks(source, observed_at, through_at, since_at)
values
  ('watchdog', now() - interval '9 minutes', now() - interval '9 minutes', now() - interval '1 day'),
  ('cloudflare', now() - interval '2 hours 50 minutes', now() - interval '2 hours 50 minutes', now() - interval '7 days'),
  ('sentry', now() - interval '20 minutes', now() - interval '20 minutes', now() - interval '7 days');

select is(atum.admin_mc_freshness()#>>'{incidents,status}', 'fresh', 'watchdog stays fresh at 9 minutes');
select is(atum.admin_mc_freshness()#>>'{releases,status}', 'fresh', 'cloudflare stays fresh at 2h50m');

update atum_private.admin_mc_watermarks
   set observed_at = now() - interval '10 minutes 1 second',
       through_at = now() - interval '10 minutes 1 second'
 where source = 'watchdog';
update atum_private.admin_mc_watermarks
   set observed_at = now() - interval '3 hours 1 minute',
       through_at = now() - interval '3 hours 1 minute'
 where source = 'cloudflare';

select is(atum.admin_mc_freshness()#>>'{incidents,status}', 'stale', 'watchdog becomes stale past 10 minutes');
select is(atum.admin_mc_freshness()#>>'{releases,status}', 'stale', 'cloudflare becomes stale past 3 hours');

select is(
  array[
    atum.admin_mc_freshness()#>>'{counts,source}',
    atum.admin_mc_freshness()#>>'{people,source}',
    atum.admin_mc_freshness()#>>'{activity,source}',
    atum.admin_mc_freshness()#>>'{incidents,source}',
    atum.admin_mc_freshness()#>>'{releases,source}'
  ],
  array[
    'Synapse, Atum receipts, people and wallet ledger',
    'Synapse, Atum receipts, people and wallet ledger',
    'Synapse and Atum activity receipts',
    'Atum watchdog',
    'Cloudflare edge request analytics'
  ],
  'all five freshness source labels remain unchanged'
);

-- 5. Watermark allow-list exposes cloudflare, sentry, and synapse only; rejects other sources.
select is(
  atum.admin_mc_monitor_watermark('synapse'),
  (select through_at from atum_private.admin_mc_watermarks where source = 'synapse'),
  'monitor watermark exposes synapse through_at'
);
select is(
  atum.admin_mc_monitor_watermark('cloudflare'),
  (select through_at from atum_private.admin_mc_watermarks where source = 'cloudflare'),
  'monitor watermark still exposes cloudflare through_at'
);
select is(
  atum.admin_mc_monitor_watermark('sentry'),
  (select through_at from atum_private.admin_mc_watermarks where source = 'sentry'),
  'monitor watermark still exposes sentry through_at'
);
select is(atum.admin_mc_monitor_watermark('watchdog'), null::timestamptz, 'monitor watermark refuses watchdog');
select is(atum.admin_mc_monitor_watermark('other'), null::timestamptz, 'monitor watermark refuses unknown source');
select is(atum.admin_mc_monitor_watermark(null), null::timestamptz, 'monitor watermark returns NULL on NULL input');

-- 6. Real role invocation as ledger_monitor: RPC works, direct private table read is denied.
-- Supabase CI's non-superuser postgres may lack SET on ledger_monitor (see 0666).
-- Check SET separately so a denied switch cannot satisfy either 42501 assertion.
-- The schema, function and table privilege assertions above always run.
select pg_has_role(session_user, 'ledger_monitor', 'SET') as can_set_monitor \gset
\if :can_set_monitor
select set_config(
  'test.expected_synapse_wm',
  (select through_at::text from atum_private.admin_mc_watermarks where source = 'synapse'),
  true
);

set local role ledger_monitor;
select atum.admin_mc_monitor_watermark('synapse') as ledger_monitor_wm \gset
reset role;

select is(
  :'ledger_monitor_wm'::timestamptz,
  current_setting('test.expected_synapse_wm')::timestamptz,
  'ledger_monitor reads synapse watermark through SECURITY DEFINER RPC'
);
select throws_ok(
  $$set local role ledger_monitor; select through_at from atum_private.admin_mc_watermarks where source = 'synapse'$$,
  '42501',
  null,
  'ledger_monitor cannot read atum_private.admin_mc_watermarks directly'
);
select throws_ok(
  $$set local role ledger_monitor; select atum.admin_mc_freshness()$$,
  '42501',
  null,
  'ledger_monitor cannot execute service_role-only admin_mc_freshness()'
);
\else
select skip('session cannot SET ROLE ledger_monitor', 3);
\endif

select * from finish();
rollback;
