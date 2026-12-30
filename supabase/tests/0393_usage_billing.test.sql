begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
-- Local days are Vietnam days; every projected time must still be UTC.
set local timezone='Asia/Ho_Chi_Minh';
select * from no_plan();

-- 0393 (COST-PT P1): at-cost usage rates, append-only usage lines and the direct
-- usage charge, with seeded personal and company payers.

-- ── Surface and privileges ────────────────────────────────────────────────────
select has_table('ledger','usage_rates','the rate table exists');
select has_table('ledger','usage_lines','the usage-line table exists');
select has_function('ledger','charge_usage',
  array['uuid','text','text','text','bigint','timestamp with time zone','timestamp with time zone','text','text'],
  'the usage charge exists');
select ok((select bool_and(relrowsecurity) from pg_class where oid in ('ledger.usage_rates'::regclass,'ledger.usage_lines'::regclass)),
  'both tables have row level security');
select ok(has_table_privilege('service_role','ledger.usage_lines','SELECT')
  and has_table_privilege('service_role','ledger.usage_rates','SELECT')
  and not has_table_privilege('service_role','ledger.usage_lines','INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role','ledger.usage_rates','INSERT,UPDATE,DELETE,TRUNCATE'),
  'the platform may read usage but writes only through the ledger');
select ok(not has_table_privilege('authenticated','ledger.usage_lines','SELECT')
  and not has_table_privilege('anon','ledger.usage_lines','SELECT')
  and not has_table_privilege('authenticated','ledger.usage_rates','SELECT'),
  'no client role can read usage lines or rates');
select ok(has_function_privilege('service_role',
    'ledger.charge_usage(uuid,text,text,text,bigint,timestamptz,timestamptz,text,text)','EXECUTE')
  and not has_function_privilege('public','ledger.charge_usage(uuid,text,text,text,bigint,timestamptz,timestamptz,text,text)','EXECUTE')
  and not has_function_privilege('authenticated','ledger.charge_usage(uuid,text,text,text,bigint,timestamptz,timestamptz,text,text)','EXECUTE')
  and not has_function_privilege('anon','ledger.charge_usage(uuid,text,text,text,bigint,timestamptz,timestamptz,text,text)','EXECUTE'),
  'only the platform may record a usage charge');
select ok(has_function_privilege('service_role','ledger.charge(uuid,bigint,text,text,text)','EXECUTE')
  and not has_function_privilege('public','ledger.charge(uuid,bigint,text,text,text)','EXECUTE')
  and not has_function_privilege('authenticated','ledger.charge(uuid,bigint,text,text,text)','EXECUTE'),
  'ledger.charge keeps its platform-only grant');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where (n.nspname,p.proname) in (('ledger','_usage_rate_at'),('ledger','_usage_price'),('ledger','_usage_time'),
    ('ledger','_usage_line_json'),('ledger','_usage_accounts'),('atum_private','usage_rate_guard'),
    ('atum_private','usage_line_guard'))
    and (has_function_privilege('service_role',p.oid,'EXECUTE') or has_function_privilege('public',p.oid,'EXECUTE'))),
  0::bigint, 'no API role may call the usage helpers directly');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where (n.nspname,p.proname) in (('ledger','charge_usage'),('ledger','charge'),('ledger','_usage_rate_at'),
    ('ledger','_usage_price'),('ledger','_usage_time'),('ledger','_usage_line_json'),('ledger','_usage_accounts'),
    ('atum_private','usage_rate_guard'),('atum_private','usage_line_guard'))
  and not exists (select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=%pg_temp')), 0::bigint,
  'every function 0393 creates or replaces searches pg_temp last');

-- ── Kinds: two added, none lost ───────────────────────────────────────────────
select ok((select bool_and(position(quote_literal(k)||'::text' in pg_get_constraintdef(c.oid))>0)
  from pg_constraint c, unnest(array['topup','grant_promo','hold','settle_usage','settle_purchase','release','reverse',
    'cloud_trial_grant','cloud_admission_settle','agent_hire','agent_hire_renewal','usage_storage','usage_email']) k
  where c.conname='operations_kind_check' and c.conrelid='ledger.operations'::regclass),
  'the ledger accepts the two usage kinds and keeps every earlier kind');
select is((select definition from atum_private.usage_billing_predecessors
  where object_name='ledger.operations.operations_kind_check') is not null, true,
  'the predecessor kind constraint is kept for the exact rollback');

-- ── Seeded at-cost rates ──────────────────────────────────────────────────────
select is((select count(*) from ledger.usage_rates where category in
  ('agent_home_storage','drive_storage','invite_email')),3::bigint,
  '0393 seeds exactly its storage and email rates; later slices publish their own categories');
select ok((select bool_and(markup_bps=10000) from ledger.usage_rates), 'every usage rate is at cost (10,000 bps)');
select ok((select bool_and(r.usd_vnd_rate=s.usd_vnd_rate) from ledger.usage_rates r
  cross join atum_private.proton_commercial_settings s where s.singleton),
  'every seeded rate uses the live commercial USD/VND rate');
select is((select count(*)::text from ledger.usage_rates where category='cloud_compute')||'/'||
  (select count(*)::text from ledger.usage_rates where category in ('embeddings','cloud_computer')),'1/0',
  'P3 publishes one cloud-compute rate without publishing embeddings or cloud-computer');
select throws_ok($$insert into ledger.usage_rates(revision,category,unit,supplier_micro_usd,per_units,usd_vnd_rate,markup_bps,effective_from,basis)
  values('drive_storage@20991231.9','drive_storage','byte_hour',1,1,27000,15000,'2099-12-31T00:00:00Z','marked up')$$,
  '23514', null, 'a marked-up usage rate is refused');
select throws_ok($$insert into ledger.usage_rates(revision,category,unit,supplier_micro_usd,per_units,usd_vnd_rate,markup_bps,effective_from,basis)
  values('cloud_computer@20991231.1','cloud_computer','byte_hour',1,1,27000,10000,'2099-12-31T00:00:00Z','reserved')$$,
  '23514', null, 'cloud_computer stays reserved: no unit, no revision');

-- Price = 0109 proton_charge for the same micro-USD, in micro-Protons, rounded down.
select is(ledger._usage_price(1073741824::bigint*24, r), 156230136::bigint,
  'one GiB of Drive for a day costs 156,230,136 micro-Protons (156 P)')
  from ledger.usage_rates r where revision='drive_storage@20261102.1';
select is(ledger._usage_price(1073741824::bigint*24, r), 22191780::bigint,
  'one GiB of agent home for a day costs 22,191,780 micro-Protons (22 P)')
  from ledger.usage_rates r where revision='agent_home_storage@20261102.1';
select is(ledger._usage_price(1, r), 2700000::bigint, 'one invite email costs 2.7 Protons')
  from ledger.usage_rates r where revision='invite_email@20261102.1';
select ok((select bool_and(ledger._usage_price(q, r)
    = floor(atum_private.proton_charge(r.supplier_micro_usd, r.usd_vnd_rate, r.markup_bps) * 1000000 * q / r.per_units))
  from ledger.usage_rates r, unnest(array[1,7,24,1000003,536870912::bigint*24,1099511627776::bigint*24*31]) q
  where r.unit='byte_hour'),
  'the storage price is exactly proton_charge per unit, rounded down, from one byte-hour to a terabyte-month');
select ok((select bool_and(ledger._usage_price(q, r)
    = floor(atum_private.proton_charge(r.supplier_micro_usd, r.usd_vnd_rate, r.markup_bps) * 1000000 * q / r.per_units))
  from ledger.usage_rates r, unnest(array[1,2,3,1000,1000000]) q where r.unit='message'),
  'the email price is exactly proton_charge per message');
select throws_ok($$select ledger._usage_price(9007199254740991, r) from ledger.usage_rates r
  where revision='invite_email@20261102.1'$$,'P0001','usage_amount_out_of_range',
  'a price beyond a safe integer is refused, never wrapped');

-- ── Seeded payers ─────────────────────────────────────────────────────────────
insert into atum.principals(id,kind) values
  ('39300000-0000-4000-8000-000000000001','human'),   -- funded person: promo + paid
  ('39300000-0000-4000-8000-000000000002','human'),   -- short person: 5 P paid
  ('39300000-0000-4000-8000-000000000003','human'),   -- never funded: no ledger accounts
  ('39300000-0000-4000-8000-000000000004','human'),   -- company owner and member
  ('39300000-0000-4000-8000-000000000005','organization'),
  ('39300000-0000-4000-8000-000000000006','organization'), -- an organization without a workspace
  ('39300000-0000-4000-8000-000000000007','human');   -- hire-path check
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
  values('39300000-0000-4000-8000-000000000005','https://usage-0393.invalid','Usage 0393',
    '39300000-0000-4000-8000-000000000004','39300000-0000-4000-8000-000000000004');
select ledger.grant_promo('39300000-0000-4000-8000-000000000001',10000000,'usage-0393-promo','u393-promo-1');
select ledger.topup('39300000-0000-4000-8000-000000000001',100000000,'usage-0393-paid-1','u393-paid-1');
select ledger.topup('39300000-0000-4000-8000-000000000002',5000000,'usage-0393-paid-2','u393-paid-2');
select ledger.topup('39300000-0000-4000-8000-000000000004',100000000,'usage-0393-paid-4','u393-paid-4');
select atum.company_funding_credit('39300000-0000-4000-8000-000000000005',50000000,'usage-0393-company-paid',
  '39300000-0000-4000-8000-0000000000c1');
select atum_private.company_funding_grant_promo('39300000-0000-4000-8000-000000000005',20000000,
  'usage-0393-company-promo','u393-company-promo');

create function pg_temp.usage(p_payer uuid,p_kind text,p_category text,p_unit text,p_quantity bigint,p_day date,
  p_source text,p_key text) returns jsonb language sql as $$
  select ledger.charge_usage(p_payer,p_kind,p_category,p_unit,p_quantity,p_day::timestamptz,
    (p_day+1)::timestamptz,p_source,p_key)
$$;
create function pg_temp.available(p uuid) returns bigint language sql as $$
  select (ledger._balances(p)->>'available')::bigint
$$;

-- ── Personal, promo first ─────────────────────────────────────────────────────
create temporary table home_day on commit drop as select pg_temp.usage('39300000-0000-4000-8000-000000000001',
  'personal','agent_home_storage','byte_hour',1073741824::bigint*24,'2026-11-02',
  'agent_home:39300000-0000-4000-8000-0000000000a1','usage:agent_home_storage:p1:2026-11-02') r;
select is((select r->>'state' from home_day),'recorded','a personal storage day is recorded');
select is((select r->'line'->>'state' from home_day),'charged','a funded payer is charged in full');
select is((select (r->'line'->>'costMicroProtons')::bigint from home_day),22191780::bigint,'the line costs the at-cost price');
select is((select r->'line'->'split' from home_day),
  '{"promo":10000000,"earned":0,"paid":12191780}'::jsonb,'promo is spent first, then paid');
select is((select r->'line'->>'rateRevision' from home_day),'agent_home_storage@20261102.1','the line names its rate revision');
select is((select kind from ledger.operations where id=(select (r->'line'->>'operation')::uuid from home_day)),
  'usage_storage','the debit is a usage_storage ledger operation');
select is((select reference from ledger.operations where id=(select (r->'line'->>'operation')::uuid from home_day)),
  'usage-line:'||(select r->'line'->>'lineId' from home_day),'the operation references its usage line');
select is(ledger._balances('39300000-0000-4000-8000-000000000001')->>'promo','0','the promo bucket is used up');
select is(pg_temp.available('39300000-0000-4000-8000-000000000001'),110000000-22191780::bigint,
  'exactly the line cost left the wallet');
select is((select (r->'line'->>'usageStart') from home_day),'2026-11-01T17:00:00.000000Z',
  'times are projected in UTC');

-- ── Idempotent replay ─────────────────────────────────────────────────────────
select is(pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','agent_home_storage','byte_hour',
  1073741824::bigint*24,'2026-11-02','agent_home:39300000-0000-4000-8000-0000000000a1',
  'usage:agent_home_storage:p1:2026-11-02'),(select r from home_day),'the same record replays the same line');
select is((select count(*) from ledger.operations where principal='39300000-0000-4000-8000-000000000001'
  and kind='usage_storage'),1::bigint,'a replay charges once');
select is(pg_temp.available('39300000-0000-4000-8000-000000000001'),110000000-22191780::bigint,'a replay moves nothing');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','agent_home_storage','byte_hour',
  1073741824::bigint*48,'2026-11-02','agent_home:39300000-0000-4000-8000-0000000000a1',
  'usage:agent_home_storage:p1:2026-11-02')$$,'P0001','ledger_idempotency_conflict',
  'the same key with a changed quantity is refused');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000004','personal','agent_home_storage','byte_hour',
  1073741824::bigint*24,'2026-11-02','agent_home:39300000-0000-4000-8000-0000000000a1',
  'usage:agent_home_storage:p1:2026-11-02')$$,'P0001','ledger_idempotency_conflict',
  'the same key naming another payer is refused');

-- ── Short balance: charge what is there, never overdraw ───────────────────────
create temporary table short_day on commit drop as select pg_temp.usage('39300000-0000-4000-8000-000000000002',
  'personal','drive_storage','byte_hour',1073741824::bigint*24,'2026-11-02','drive:personal',
  'usage:drive_storage:p2:2026-11-02') r;
select is((select r->'line'->>'state' from short_day),'partial','a short payer gets a partial line');
select is((select (r->'line'->>'chargedMicroProtons')::bigint from short_day),5000000::bigint,'only the available 5 P is charged');
select is((select (r->'line'->>'shortfallMicroProtons')::bigint from short_day),156230136-5000000::bigint,
  'the rest is a shortfall Atum absorbs');
select is(pg_temp.available('39300000-0000-4000-8000-000000000002'),0::bigint,'the wallet reaches zero, not below');
select is((select count(*) from ledger.usage_lines where payer='39300000-0000-4000-8000-000000000002'
  and shortfall_micro_protons>0),1::bigint,'the shortfall is the P6 suspension seam');
create temporary table empty_day on commit drop as select pg_temp.usage('39300000-0000-4000-8000-000000000002',
  'personal','drive_storage','byte_hour',1073741824::bigint*24,'2026-11-03','drive:personal',
  'usage:drive_storage:p2:2026-11-03') r;
select is((select r->'line'->>'state' from empty_day),'unfunded','an empty wallet gets an unfunded line');
select is((select r->'line'->'operation' from empty_day),'null'::jsonb,'an unfunded line moves no ledger operation');
select throws_ok($$select ledger.charge('39300000-0000-4000-8000-000000000002',1,'usage_storage','direct','u393-direct-short')$$,
  'P0001','ledger_insufficient_protons','a direct usage debit above the balance is refused, not overdrawn');

create temporary table never_day on commit drop as select pg_temp.usage('39300000-0000-4000-8000-000000000003',
  'personal','agent_home_storage','byte_hour',1073741824::bigint,'2026-11-02',
  'agent_home:39300000-0000-4000-8000-0000000000a3','usage:agent_home_storage:p3:2026-11-02') r;
select is((select r->'line'->>'state' from never_day),'unfunded','a payer without a wallet is unfunded');
select is((select count(*) from ledger.principal_accounts where principal='39300000-0000-4000-8000-000000000003'),
  0::bigint,'a usage line never creates ledger accounts');

-- ── Nothing due ───────────────────────────────────────────────────────────────
select is(pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','drive_storage','byte_hour',0,
  '2026-11-02','drive:personal','usage:drive_storage:p1:zero'),
  '{"v":1,"state":"nothing_due","line":null}'::jsonb,'a zero day is nothing due');
select is(pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','drive_storage','byte_hour',1,
  '2026-11-02','drive:personal','usage:drive_storage:p1:tiny'),
  '{"v":1,"state":"nothing_due","line":null}'::jsonb,'usage under one micro-Proton is nothing due');
select is((select count(*) from ledger.usage_lines where idempotency_key like 'usage:drive_storage:p1:%'),0::bigint,
  'nothing due writes no line');
select is((select count(*) from ledger.operations where idempotency_key like 'usage:usage:drive_storage:p1:%'),0::bigint,
  'nothing due writes no ledger operation');

-- ── Company payer: the company wallet, never a member's ───────────────────────
create temporary table invites on commit drop as select pg_temp.usage('39300000-0000-4000-8000-000000000005',
  'company','invite_email','message',3,'2026-11-02','company_invite:2026-11-02',
  'usage:invite_email:c5:2026-11-02') r;
select is((select r->'line'->>'state' from invites),'charged','company invite email is charged to the company');
select is((select r->'line'->'split' from invites),'{"promo":8100000,"earned":0,"paid":0}'::jsonb,
  'three invites are 8.1 P, from the company promo first');
select is((select kind from ledger.operations where id=(select (r->'line'->>'operation')::uuid from invites)),
  'usage_email','invite email is a usage_email operation');
select is((select principal from ledger.operations where id=(select (r->'line'->>'operation')::uuid from invites)),
  '39300000-0000-4000-8000-000000000005'::uuid,'the operation belongs to the company');
create temporary table company_drive on commit drop as select pg_temp.usage('39300000-0000-4000-8000-000000000005',
  'company','drive_storage','byte_hour',1073741824::bigint*24,'2026-11-02','drive:company',
  'usage:drive_storage:c5:2026-11-02') r;
select is((select r->'line'->>'state' from company_drive),'partial','a short company gets a partial line');
select is((select (r->'line'->>'chargedMicroProtons')::bigint from company_drive),70000000-8100000::bigint,
  'the company pays only what its wallet holds');
select is(pg_temp.available('39300000-0000-4000-8000-000000000005'),0::bigint,'the company wallet reaches zero');
select is(pg_temp.available('39300000-0000-4000-8000-000000000004'),100000000::bigint,
  'the member''s personal wallet is never touched by company usage');
select is((select count(*) from ledger.operations where principal='39300000-0000-4000-8000-000000000004'
  and kind in ('usage_storage','usage_email')),0::bigint,'no usage operation lands on the member');

-- ── Payer authority ───────────────────────────────────────────────────────────
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000004','company','drive_storage','byte_hour',
  1073741824::bigint*24,'2026-11-02','drive:company','usage:drive_storage:mismatch-1')$$,'P0001','usage_payer_mismatch',
  'company usage cannot name a person as payer');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000005','personal','drive_storage','byte_hour',
  1073741824::bigint*24,'2026-11-02','drive:personal','usage:drive_storage:mismatch-2')$$,'P0001','usage_payer_mismatch',
  'personal usage cannot name a company as payer');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000006','company','drive_storage','byte_hour',
  1073741824::bigint*24,'2026-11-02','drive:company','usage:drive_storage:mismatch-3')$$,'P0001','usage_payer_mismatch',
  'an organization without a company workspace is not a payer');
select throws_ok($$select ledger.charge('39300000-0000-4000-8000-000000000005',1,'agent_hire','hire-company','u393-hire-company')$$,
  'P0001','ledger_unknown_principal','a company cannot be charged a hire fee (0314 path unchanged)');
select throws_ok($$select ledger.charge('39300000-0000-4000-8000-000000000006',1,'usage_storage','org','u393-org')$$,
  'P0001','ledger_unknown_principal','a usage debit needs a person or a company workspace');
select throws_ok($$select ledger.charge('39300000-0000-4000-8000-000000000001',1,'settle_usage','x','u393-kind')$$,
  'P0001','ledger_invalid_argument','ledger.charge still refuses every other kind');
select ledger.topup('39300000-0000-4000-8000-000000000007',1000000,'usage-0393-paid-7','u393-paid-7');
select is((ledger.charge('39300000-0000-4000-8000-000000000007',1000000,'agent_hire','hire-person','u393-hire-person')
  ->'breakdown'),'{"promo":0,"earned":0,"paid":1000000}'::jsonb,'a person''s hire debit is unchanged (0314 path)');
select throws_ok($$select ledger.charge('39300000-0000-4000-8000-000000000007',1,'agent_hire_renewal','hire-person-2','u393-hire-person-2')$$,
  'P0001','ledger_insufficient_protons','a hire renewal still refuses a short person');

-- ── Category and unit authority ───────────────────────────────────────────────
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','cloud_compute','slot_second',
  46,'2026-11-02','cloud_turn:x','usage:cloud_compute:x')$$,'P0001','ledger_invalid_argument',
  'compute is not a direct charge (P3 settles it with the turn)');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','embeddings','token',
  1000,'2026-11-02','brain:x','usage:embeddings:x')$$,'P0001','ledger_invalid_argument',
  'embeddings stay on the 0262 meter');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','cloud_computer','byte_hour',
  1000,'2026-11-02','computer:x','usage:cloud_computer:x')$$,'P0001','ledger_invalid_argument',
  'cloud_computer is reserved');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','drive_storage','message',
  1000,'2026-11-02','drive:personal','usage:drive_storage:unit')$$,'P0001','ledger_invalid_argument',
  'a unit other than the rate''s is refused');
select throws_ok($$select ledger.charge_usage('39300000-0000-4000-8000-000000000001','personal','drive_storage','byte_hour',
  1,'2026-11-02','2026-11-02','drive:personal','usage:drive_storage:window')$$,'P0001','ledger_invalid_argument',
  'an empty usage window is refused');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','drive_storage','byte_hour',
  1073741824::bigint*24,'2026-10-30','drive:personal','usage:drive_storage:before-rate')$$,'P0001','usage_rate_missing',
  'usage before the first rate revision has no price');

-- ── Rate revision by effective time; rates only change forward ───────────────
insert into ledger.usage_rates(revision,category,unit,supplier_micro_usd,per_units,usd_vnd_rate,markup_bps,effective_from,basis)
  values('invite_email@20990101.1','invite_email','message',200,1,27000,10000,'2099-01-01T00:00:00Z','test: doubled');
select is(pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','invite_email','message',1,'2098-12-31',
  'company_invite:old','usage:invite_email:old')->'line'->>'rateRevision','invite_email@20261102.1',
  'usage before a new revision keeps the old rate');
select is((pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','invite_email','message',1,'2099-01-02',
  'company_invite:new','usage:invite_email:new')->'line'->>'costMicroProtons')::bigint,5400000::bigint,
  'usage after the new revision takes effect is priced by it');
select throws_ok($$insert into ledger.usage_rates(revision,category,unit,supplier_micro_usd,per_units,usd_vnd_rate,markup_bps,effective_from,basis)
  values('invite_email@20200101.1','invite_email','message',1,1,27000,10000,'2020-01-01T00:00:00Z','retroactive')$$,
  'P0001','usage_rate_not_forward','a retroactive rate is refused');
select throws_ok($$update ledger.usage_rates set supplier_micro_usd=1 where revision='drive_storage@20261102.1'$$,
  'P0001','usage_rate_immutable','a published rate cannot be edited');
select throws_ok($$delete from ledger.usage_rates where revision='invite_email@20990101.1'$$,
  'P0001','usage_rate_immutable','a published rate cannot be removed');
select throws_ok($$insert into ledger.usage_rates(revision,category,unit,supplier_micro_usd,per_units,usd_vnd_rate,markup_bps,effective_from,basis)
  values('invite_email@20990101.2','invite_email','message',300,1,27000,10000,'2099-01-01T12:00:00Z','would reprice')$$,
  'P0001','usage_rate_would_reprice','a revision that would re-price usage already recorded after its start is refused');
select throws_ok($$insert into ledger.usage_rates(revision,category,unit,supplier_micro_usd,per_units,usd_vnd_rate,markup_bps,effective_from,basis)
  values('drive_storage@20261102.7','drive_storage','byte_hour',1,1,27000,10000,clock_timestamp(),'now')$$,
  'P0001','usage_rate_not_forward','a revision effective at its own publication instant is refused');

-- ── Safe-integer bounds ───────────────────────────────────────────────────────
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','drive_storage','byte_hour',
  9007199254740992,'2026-11-02','drive:personal','usage:drive_storage:huge')$$,'P0001','ledger_invalid_argument',
  'a quantity beyond 2^53 - 1 is refused before anything moves');
select throws_ok($$select pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','invite_email','message',
  9007199254740991,'2026-11-02','company_invite:huge','usage:invite_email:huge')$$,'P0001','usage_amount_out_of_range',
  'a safe quantity whose price exceeds 2^53 - 1 is refused');
select throws_ok($$insert into ledger.usage_lines(idempotency_key,fingerprint,payer,payer_kind,category,unit,quantity,
    usage_start,usage_end,source_reference,rate_revision,funding,cost_micro_protons,charged_micro_protons,
    covered_micro_protons,shortfall_micro_protons,promo_micro_protons,earned_micro_protons,paid_micro_protons)
  select 'usage:direct:huge','x','39300000-0000-4000-8000-000000000003','personal','drive_storage','byte_hour',
    9007199254740992,'2026-11-02T00:00:00Z','2026-11-03T00:00:00Z','drive:personal','drive_storage@20261102.1','wallet',
    ledger._usage_price(9007199254740992,r),0,0,ledger._usage_price(9007199254740992,r),0,0,0
  from ledger.usage_rates r where revision='drive_storage@20261102.1'$$,'23514',null,
  'a stored line cannot carry a quantity beyond 2^53 - 1');
select is((select count(*) from ledger.usage_lines where idempotency_key like '%huge%'),0::bigint,'no oversized line exists');

-- ── Reversal of a usage charge ────────────────────────────────────────────────
select ok(has_function_privilege('service_role','ledger.reverse(uuid,text,text,text)','EXECUTE')
  and not has_function_privilege('public','ledger.reverse(uuid,text,text,text)','EXECUTE')
  and not has_function_privilege('authenticated','ledger.reverse(uuid,text,text,text)','EXECUTE')
  and not has_function_privilege('service_role','ledger._reverse_pre_0393(uuid,text,text,text)','EXECUTE')
  and not has_function_privilege('public','ledger._reverse_pre_0393(uuid,text,text,text)','EXECUTE'),
  'only the platform may reverse; the kept predecessor has no direct caller');
select ok(md5((select prosrc from pg_proc where oid='ledger._reverse_pre_0393(uuid,text,text,text)'::regprocedure))
  in ('a34c167615984faaf0768e349c8d2e4e','d3f2c57fee64eaa681d875a71f4ed249'),
  'the predecessor reversal is kept byte for byte');
create temporary table before_reverse on commit drop as
  select ledger._balances('39300000-0000-4000-8000-000000000001') b;
create temporary table home_reversal on commit drop as select ledger.reverse(
  (select (r->'line'->>'operation')::uuid from home_day),'mistaken storage day','test:0393','u393-reverse-home') r;
select is((select r->>'reversed_kind' from home_reversal),'usage_storage','a usage storage charge can be reversed');
select is((select (r->>'amount')::bigint from home_reversal),22191780::bigint,'the whole charge is returned');
select is((ledger._balances('39300000-0000-4000-8000-000000000001')->>'promo')::bigint,
  (select (b->>'promo')::bigint from before_reverse)+10000000,'promo gets back exactly its share');
select is((ledger._balances('39300000-0000-4000-8000-000000000001')->>'paid')::bigint,
  (select (b->>'paid')::bigint from before_reverse)+12191780,'paid gets back exactly its share');
select is((ledger._balances('39300000-0000-4000-8000-000000000001')->>'earned')::bigint,
  (select (b->>'earned')::bigint from before_reverse),'earned is untouched');
select is(ledger.reverse((select (r->'line'->>'operation')::uuid from home_day),'mistaken storage day','test:0393',
  'u393-reverse-home'),(select r from home_reversal),'the same reversal replays without moving money');
select throws_ok($$select ledger.reverse((select (r->'line'->>'operation')::uuid from home_day),'again','test:0393',
  'u393-reverse-home-2')$$,'P0001','ledger_not_reversible','a second reversal of one charge is refused');
select is((ledger._balances('39300000-0000-4000-8000-000000000001')->>'available')::bigint,
  (select (b->>'available')::bigint from before_reverse)+22191780,'the refund is paid once');
select is(pg_temp.usage('39300000-0000-4000-8000-000000000001','personal','agent_home_storage','byte_hour',
  1073741824::bigint*24,'2026-11-02','agent_home:39300000-0000-4000-8000-0000000000a1',
  'usage:agent_home_storage:p1:2026-11-02')->'line'->>'reversal',(select r->>'operation' from home_reversal),
  'the usage line names its reversal');
select is((select count(*) from ledger.usage_lines where idempotency_key='usage:agent_home_storage:p1:2026-11-02'
  and charged_micro_protons=22191780),1::bigint,'the reversed line itself is unchanged');
select is((select r->'line'->'reversal' from short_day),'null'::jsonb,'an unreversed line names no reversal');
select is((ledger.reverse((select (r->'line'->>'operation')::uuid from invites),'invite refund','test:0393',
  'u393-reverse-invites')->>'amount')::bigint,8100000::bigint,'a company usage email charge is reversed to the company');
select is((ledger._balances('39300000-0000-4000-8000-000000000005')->>'promo')::bigint,8100000::bigint,
  'the company promo gets its share back');
select is(pg_temp.available('39300000-0000-4000-8000-000000000004'),100000000::bigint,
  'a company reversal never credits a member');
select ledger.topup('39300000-0000-4000-8000-000000000003',1000000,'usage-0393-paid-3','u393-paid-3');
select is((ledger.reverse((select id from ledger.operations where kind='topup' and reference='usage-0393-paid-3'),
  'refund','test:0393','u393-reverse-topup')->>'reversed_kind'),'topup','every other kind still reverses through the predecessor');
select throws_ok($$select ledger.reverse((select id from ledger.operations where kind='agent_hire'
    and principal='39300000-0000-4000-8000-000000000007'),'x','test:0393','u393-reverse-hire')$$,
  'P0001','ledger_not_reversible','a kind the predecessor refuses (a hire debit) is still refused');

-- ── Lines are append-only and checked on every insert ─────────────────────────
select throws_ok($$update ledger.usage_lines set charged_micro_protons=0$$,'P0001','usage_line_immutable',
  'a usage line cannot be edited');
select throws_ok($$delete from ledger.usage_lines$$,'P0001','usage_line_immutable','a usage line cannot be deleted');
select throws_ok($$truncate ledger.usage_lines$$,'P0001','usage_line_immutable','usage lines cannot be truncated');
select throws_ok($$insert into ledger.usage_lines(idempotency_key,fingerprint,payer,payer_kind,category,unit,quantity,
    usage_start,usage_end,source_reference,rate_revision,funding,cost_micro_protons,charged_micro_protons,
    covered_micro_protons,shortfall_micro_protons,promo_micro_protons,earned_micro_protons,paid_micro_protons)
  values('usage:direct:underpriced','x','39300000-0000-4000-8000-000000000003','personal','drive_storage','byte_hour',
    25769803776,'2026-11-02T00:00:00Z','2026-11-03T00:00:00Z','drive:personal','drive_storage@20261102.1','wallet',
    1,0,0,1,0,0,0)$$,'P0001','usage_rate_mismatch','a line priced other than its rate is refused');
select throws_ok($$insert into ledger.usage_lines(idempotency_key,fingerprint,payer,payer_kind,category,unit,quantity,
    usage_start,usage_end,source_reference,rate_revision,funding,cost_micro_protons,charged_micro_protons,
    covered_micro_protons,shortfall_micro_protons,promo_micro_protons,earned_micro_protons,paid_micro_protons)
  values('usage:direct:company-person','x','39300000-0000-4000-8000-000000000004','company','drive_storage','byte_hour',
    25769803776,'2026-11-02T00:00:00Z','2026-11-03T00:00:00Z','drive:company','drive_storage@20261102.1','wallet',
    156230136,0,0,156230136,0,0,0)$$,'P0001','usage_payer_mismatch','a direct writer cannot bill a person for company usage');
select throws_ok($$insert into ledger.usage_lines(idempotency_key,fingerprint,payer,payer_kind,category,unit,quantity,
    usage_start,usage_end,source_reference,rate_revision,funding,cost_micro_protons,charged_micro_protons,
    covered_micro_protons,shortfall_micro_protons,promo_micro_protons,earned_micro_protons,paid_micro_protons)
  values('usage:direct:split','x','39300000-0000-4000-8000-000000000003','personal','drive_storage','byte_hour',
    25769803776,'2026-11-02T00:00:00Z','2026-11-03T00:00:00Z','drive:personal','drive_storage@20261102.1','wallet',
    156230136,1,0,156230135,0,0,0)$$,'23514',null,'a charge without a ledger operation or split is refused');

-- ── Ledger stays whole ────────────────────────────────────────────────────────
select ok((select bool_and(ok) from ledger.check_invariants() where check_name<>'holds_resolved_within_1h'),
  'the Proton ledger stays balanced with no negative balance');
select is((select count(*) from ledger.usage_lines l join ledger.operations o on o.id=l.operation
  where (o.result->>'amount')::bigint<>l.charged_micro_protons or o.principal<>l.payer),0::bigint,
  'every charged line equals its ledger operation''s amount and payer');
select is((select count(*) from ledger.usage_lines l join ledger.operations o on o.id=l.operation
  where (o.result->'breakdown') <> jsonb_build_object('promo',l.promo_micro_protons,'earned',l.earned_micro_protons,
    'paid',l.paid_micro_protons)),0::bigint,'every line''s split is the ledger''s own breakdown');

select * from finish();
rollback;
