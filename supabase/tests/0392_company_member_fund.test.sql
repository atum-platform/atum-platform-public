begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- ── Privileges ───────────────────────────────────────────────────────────────
select ok(
  has_function_privilege('service_role','atum.company_wallet_fund_from_member(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.company_wallet_fund_from_member(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.company_wallet_fund_from_member(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('ledger_service','atum.company_wallet_fund_from_member(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role',
    'atum_private.company_member_transfer_projection(ledger.company_member_transfers)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)','EXECUTE'),
  'the transfer is service-role only; wallet history keeps its grants');
select ok(not has_table_privilege('service_role','ledger.company_member_transfers','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.company_member_fund_predecessors','SELECT,INSERT,UPDATE,DELETE'),
  'receipts and predecessors are reachable only through functions');
select ok(pg_get_constraintdef((select oid from pg_constraint where conname='operations_kind_check'
  and conrelid='ledger.operations'::regclass)) like '%''company_member_transfer''::text%'
  and pg_get_constraintdef((select oid from pg_constraint where conname='operations_kind_check'
  and conrelid='ledger.operations'::regclass)) like '%''agent_hire_renewal''::text%',
  'the ledger accepts the new kind and keeps every earlier one');

-- ── Seed ─────────────────────────────────────────────────────────────────────
select set_config('g392.iss','https://member-fund.test/'||gen_random_uuid(),true);
create temp table g392_people(name text primary key, id uuid) on commit drop;
insert into g392_people select n,(atum.matrix_resolve_principal(current_setting('g392.iss'),'g392-'||n)->>'principal')::uuid
  from unnest(array['owner','admin','member','outsider','solo','retiree','poor']) n;
create function pg_temp.p(text) returns uuid language sql as $$ select id from g392_people where name=$1 $$;
create function pg_temp.mp(bigint) returns bigint language sql as $$ select $1*1000000 $$;
create function pg_temp.fund(text,uuid,uuid,bigint) returns jsonb language sql as $$
  select atum.company_wallet_fund_from_member(pg_temp.p($1),$2,
    jsonb_build_object('schemaVersion',2,'requestId',$3,'protons',$4)) $$;
create function pg_temp.bal(uuid) returns jsonb language sql as $$ select ledger._balances($1) $$;
create function pg_temp.co(uuid) returns jsonb language sql as $$ select atum_private.company_wallet_balances_v2($1) $$;

select set_config('g392.co',atum.company_workspace_command_v11(pg_temp.p('owner'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Member Fund Co'))#>>'{company,id}',true);
insert into atum_private.company_memberships(company,member,role,state,invited_by) values
  (current_setting('g392.co')::uuid,pg_temp.p('admin'),'admin','active',pg_temp.p('owner')),
  (current_setting('g392.co')::uuid,pg_temp.p('member'),'member','active',pg_temp.p('owner'));
select set_config('g392.solo_co',atum.company_workspace_command_v11(pg_temp.p('solo'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Solo Co'))#>>'{company,id}',true);
select set_config('g392.retired_co',atum.company_workspace_command_v11(pg_temp.p('retiree'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Retired Co'))#>>'{company,id}',true);
select atum.company_member_revoke('leave',pg_temp.p('retiree'),current_setting('g392.retired_co')::uuid,
  pg_temp.p('retiree'),gen_random_uuid(),'{}'::jsonb);
select ok((select retired_at is not null from atum_private.company_workspaces
  where principal=current_setting('g392.retired_co')::uuid),'seed: the empty sole-member company retires on leave');
select set_config('g392.poor_co',atum.company_workspace_command_v11(pg_temp.p('poor'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Poor Co'))#>>'{company,id}',true);

-- Owner: promo 30, paid 50, earned 7. Admin: paid 20. Member: paid 100. Retiree: paid 10. Solo: promo 5, paid 5.
select ledger.topup(pg_temp.p('owner'),pg_temp.mp(50),'g392-owner-paid','g392-owner-paid');
select ledger.grant_promo(pg_temp.p('owner'),pg_temp.mp(30),'g392 seed','g392-owner-promo');
do $$ declare a ledger.principal_accounts:=ledger._accounts(pg_temp.p('owner')); begin
  perform ledger._move(gen_random_uuid(),'settle_purchase','g392-earned',
    array[ledger._tr(ledger._system('topup'),a.earned,7000000)]);
end $$;
select ledger.topup(pg_temp.p('admin'),pg_temp.mp(20),'g392-admin-paid','g392-admin-paid');
select ledger.topup(pg_temp.p('member'),pg_temp.mp(100),'g392-member-paid','g392-member-paid');
select ledger.topup(pg_temp.p('retiree'),pg_temp.mp(10),'g392-retiree-paid','g392-retiree-paid');
select ledger.topup(pg_temp.p('solo'),pg_temp.mp(5),'g392-solo-paid','g392-solo-paid');
select ledger.grant_promo(pg_temp.p('solo'),pg_temp.mp(5),'g392 seed','g392-solo-promo');
select is(pg_temp.bal(pg_temp.p('owner')),jsonb_build_object('paid',pg_temp.mp(50),'earned',pg_temp.mp(7),
  'promo',pg_temp.mp(30),'held',0,'available',pg_temp.mp(87)),'seed: the owner holds promo, paid and earned');

-- ── Shape refusals (matrix_invalid) ─────────────────────────────────────────
select throws_ok(format('select atum.company_wallet_fund_from_member(%L,%L,%L)',pg_temp.p('owner'),
  current_setting('g392.co'),v),'P0001','matrix_invalid','shape refused: '||v)
from unnest(array[
  '{"schemaVersion":2,"requestId":"39200000-0000-4000-8000-000000000001","protons":0}',
  '{"schemaVersion":2,"requestId":"39200000-0000-4000-8000-000000000001","protons":1000001}',
  '{"schemaVersion":2,"requestId":"39200000-0000-4000-8000-000000000001","protons":1.5}',
  '{"schemaVersion":2,"requestId":"39200000-0000-4000-8000-000000000001","protons":"5"}',
  '{"schemaVersion":2,"requestId":"39200000-0000-4000-8000-000000000001","protons":-5}',
  '{"schemaVersion":1,"requestId":"39200000-0000-4000-8000-000000000001","protons":5}',
  '{"schemaVersion":2,"requestId":"39200000-0000-4000-8000-00000000000Z","protons":5}',
  '{"schemaVersion":2,"protons":5}',
  '{"schemaVersion":2,"requestId":"39200000-0000-4000-8000-000000000001","protons":5,"from":"paid"}',
  '[]']) v;

-- ── Authority refusals come before any balance read ────────────────────────
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),5)','member',current_setting('g392.co')),
  'P0001','matrix_denied','an ordinary member is refused, though they hold enough Protons');
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),5)','outsider',current_setting('g392.co')),
  'P0001','matrix_denied','an outsider is refused');
select ok(not exists(select 1 from ledger.principal_accounts where principal=pg_temp.p('outsider')),
  'a refused outsider gets no ledger accounts (authority before any money access)');
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),5)','owner',gen_random_uuid()),
  'P0001','matrix_denied','an unknown company is refused');
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),5)','retiree',current_setting('g392.retired_co')),
  'P0001','matrix_denied','a retired company is refused, even for its former owner');
select throws_ok(format('select atum.company_wallet_fund_from_member(%L,%L,%L)',current_setting('g392.co'),
  current_setting('g392.co'),jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'protons',1)),
  'P0001','matrix_denied','a company cannot fund itself (actor must be a human member)');
select is(pg_temp.bal(pg_temp.p('member'))->>'available',pg_temp.mp(100)::text,'the refused member''s wallet is untouched');
select is(pg_temp.bal(pg_temp.p('retiree'))->>'available',pg_temp.mp(10)::text,'the refused retiree''s wallet is untouched');

-- ── Owner: promo first, then paid; earned never moves ──────────────────────
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),81)','owner',current_setting('g392.co')),
  'P0001','ledger_insufficient_protons','earned Protons are not transferable: promo 30 + paid 50 cannot cover 81');
select set_config('g392.r1',gen_random_uuid()::text,true);
select set_config('g392.owner_id',pg_temp.p('owner')::text,true);
set local role service_role;
select set_config('g392.t1',atum.company_wallet_fund_from_member(current_setting('g392.owner_id')::uuid,
  current_setting('g392.co')::uuid,jsonb_build_object('schemaVersion',2,'requestId',current_setting('g392.r1'),
  'protons',40))::text,true);
reset role;
select is(current_setting('g392.t1')::jsonb-'wallet',jsonb_build_object('schemaVersion',2,
  'companyId',current_setting('g392.co'),'requestId',current_setting('g392.r1'),'protons',40,
  'amountMicroProtons',pg_temp.mp(40),'fromPromoMicroProtons',pg_temp.mp(30),'fromPaidMicroProtons',pg_temp.mp(10)),
  'the owner''s 40 come from promo 30 first, then paid 10 (called as service_role)');
select is(current_setting('g392.t1')::jsonb#>'{wallet,balances}',jsonb_build_object('paid',pg_temp.mp(10),
  'earned',0,'promo',pg_temp.mp(30),'held',0,'available',pg_temp.mp(40)),
  'the answer carries the company wallet: each bucket received what left the same bucket');
select is((current_setting('g392.t1')::jsonb#>>'{wallet,schemaVersion}')::int,2,'the wallet is the company-funding/2 projection');
select is(pg_temp.bal(pg_temp.p('owner')),jsonb_build_object('paid',pg_temp.mp(40),'earned',pg_temp.mp(7),
  'promo',0,'held',0,'available',pg_temp.mp(47)),'the owner lost exactly 40: promo emptied, paid 50 to 40, earned untouched');
select is((select row(actor,role,company,amount,from_promo,from_paid)::text from ledger.company_member_transfers
  where request=current_setting('g392.r1')::uuid),
  row(pg_temp.p('owner'),'owner',current_setting('g392.co')::uuid,pg_temp.mp(40),pg_temp.mp(30),pg_temp.mp(10))::text,
  'the receipt records actor, role, company, amount and the split');
select is((select count(*) from ledger.operations o join ledger.company_member_transfers t on t.operation=o.id
  where t.request=current_setting('g392.r1')::uuid and o.kind='company_member_transfer'
    and o.principal=pg_temp.p('owner') and o.reference=current_setting('g392.co')),1::bigint,
  'one ledger operation of kind company_member_transfer, recorded on the actor, referencing the company');
select is((select count(*) from ledger.pgledger_transfers tr join ledger.company_member_transfers t
  on tr.metadata->>'operation'=t.operation::text where t.request=current_setting('g392.r1')::uuid),2::bigint,
  'exactly two ledger transfers: promo to promo and paid to paid');

-- ── Replay and conflicts ────────────────────────────────────────────────────
select is(pg_temp.fund('owner',current_setting('g392.co')::uuid,current_setting('g392.r1')::uuid,40)-'wallet',
  current_setting('g392.t1')::jsonb-'wallet','an exact repeat returns the recorded transfer');
select is(pg_temp.bal(pg_temp.p('owner'))->>'available',pg_temp.mp(47)::text,'and moves nothing again');
select is((select count(*) from ledger.operations where kind='company_member_transfer'),1::bigint,
  'still one transfer operation after the replay');
select throws_ok(format('select pg_temp.fund(%L,%L,%L,41)','owner',current_setting('g392.co'),current_setting('g392.r1')),
  'PT409','matrix_request_conflict','the same request with another amount conflicts');
select throws_ok(format('select pg_temp.fund(%L,%L,%L,40)','admin',current_setting('g392.co'),current_setting('g392.r1')),
  'PT409','matrix_request_conflict','another admin reusing the request conflicts');
select throws_ok(format('select pg_temp.fund(%L,%L,%L,40)','solo',current_setting('g392.solo_co'),current_setting('g392.r1')),
  'PT409','matrix_request_conflict','the same request for another company conflicts');
select throws_ok(format('select pg_temp.fund(%L,%L,%L,40)','member',current_setting('g392.co'),current_setting('g392.r1')),
  'P0001','matrix_denied','a member replaying someone else''s request is refused on authority first');

-- ── Admin: paid only ───────────────────────────────────────────────────────
select set_config('g392.r2',gen_random_uuid()::text,true);
select set_config('g392.t2',pg_temp.fund('admin',current_setting('g392.co')::uuid,current_setting('g392.r2')::uuid,20)::text,true);
select is((current_setting('g392.t2')::jsonb->>'fromPromoMicroProtons')::bigint||'/'||
  (current_setting('g392.t2')::jsonb->>'fromPaidMicroProtons')::bigint,'0/'||pg_temp.mp(20),
  'an admin with paid Protons only funds from paid');
select is((select role from ledger.company_member_transfers where request=current_setting('g392.r2')::uuid),'admin',
  'the receipt names the admin role');
select is(pg_temp.co(current_setting('g392.co')::uuid),jsonb_build_object('paid',pg_temp.mp(30),'earned',0,
  'promo',pg_temp.mp(30),'held',0,'available',pg_temp.mp(60)),'the company now holds both members'' Protons');
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),1)','admin',current_setting('g392.co')),
  'P0001','ledger_insufficient_protons','an admin with nothing left is refused');
select is((select count(*) from ledger.company_member_transfers where actor=pg_temp.p('admin')),1::bigint,
  'a refused transfer leaves no receipt');

-- ── Holds are not transferable ─────────────────────────────────────────────
-- Owner now: promo 0, earned 7, paid 40. A 10-Proton usage hold takes earned 7 then paid 3.
select ledger.hold(pg_temp.p('owner'),pg_temp.mp(10),'usage','g392-owner-hold');
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),38)','owner',current_setting('g392.co')),
  'P0001','ledger_insufficient_protons','held Protons are not available to transfer (paid 37 left)');
select is(pg_temp.fund('owner',current_setting('g392.co')::uuid,gen_random_uuid(),37)->>'fromPaidMicroProtons',
  pg_temp.mp(37)::text,'exactly the available paid balance moves');
select is(pg_temp.bal(pg_temp.p('owner')),jsonb_build_object('paid',0,'earned',0,'promo',0,
  'held',pg_temp.mp(10),'available',0),'the owner''s open hold is untouched');

-- ── Demotion and suspension ────────────────────────────────────────────────
update atum_private.company_memberships set role='member'
  where company=current_setting('g392.co')::uuid and member=pg_temp.p('admin');
select ledger.topup(pg_temp.p('admin'),pg_temp.mp(5),'g392-admin-paid-2','g392-admin-paid-2');
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),1)','admin',current_setting('g392.co')),
  'P0001','matrix_denied','a demoted admin is refused');
select ledger.topup(pg_temp.p('poor'),pg_temp.mp(3),'g392-poor-paid','g392-poor-paid');
update atum.principals set state='suspended' where id=current_setting('g392.poor_co')::uuid;
select throws_ok(format('select pg_temp.fund(%L,%L,gen_random_uuid(),1)','poor',current_setting('g392.poor_co')),
  'P0001','matrix_denied','a suspended company is refused');
update atum.principals set state='active' where id=current_setting('g392.poor_co')::uuid;

-- An owner who never had ledger accounts is refused without creating any.
select set_config('g392.never',(atum.matrix_resolve_principal(current_setting('g392.iss'),'g392-never')->>'principal'),true);
select set_config('g392.never_co',atum.company_workspace_command_v11(current_setting('g392.never')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Never Co'))#>>'{company,id}',true);
select throws_ok(format('select atum.company_wallet_fund_from_member(%L,%L,%L)',current_setting('g392.never'),
  current_setting('g392.never_co'),jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'protons',1)),
  'P0001','ledger_insufficient_protons','an owner with no wallet is refused');
select ok(not exists(select 1 from ledger.principal_accounts where principal=current_setting('g392.never')::uuid),
  'and gets no ledger accounts');

-- ── The 0390 boundary: a funded sole-member company cannot be left ─────────
select is(pg_temp.fund('solo',current_setting('g392.solo_co')::uuid,gen_random_uuid(),7)->>'fromPromoMicroProtons',
  pg_temp.mp(5)::text,'the solo owner funds 7: promo 5 then paid 2');
select throws_ok(format('select atum.company_member_revoke(%L,%L,%L,%L,%L,%L)','leave',pg_temp.p('solo'),
  current_setting('g392.solo_co'),pg_temp.p('solo'),gen_random_uuid(),'{}'),'PT409','company_wallet_not_empty',
  'the last member cannot leave (and retire) a company their transfer funded');

-- ── Personal history ───────────────────────────────────────────────────────
select is((select jsonb_agg(e->'amount' order by (e->>'amount')::bigint) from jsonb_array_elements(
    atum.matrix_wallet_history(pg_temp.p('owner'),50,null,null)) e where e->>'kind'='company_transfer'),
  jsonb_build_array(-pg_temp.mp(40),-pg_temp.mp(37)),'the owner''s history lists both transfers as negative company_transfer lines');
select ok((select bool_and(e->>'reference'=current_setting('g392.co') and e->>'status'='completed')
  from jsonb_array_elements(atum.matrix_wallet_history(pg_temp.p('owner'),50,null,null)) e
  where e->>'kind'='company_transfer'),'each names the company it funded');
select is((select count(*) from jsonb_array_elements(atum.matrix_wallet_history(pg_temp.p('owner'),50,null,null)) e
  where e->>'kind'='reversal'),0::bigint,'no transfer is mislabelled as a reversal');

-- ── Conservation ───────────────────────────────────────────────────────────
select is((select sum(amount) from ledger.company_member_transfers where company=current_setting('g392.co')::uuid),
  (pg_temp.co(current_setting('g392.co')::uuid)->>'available')::numeric,
  'the company holds exactly what its members transferred');
select is((select sum(from_promo)||'/'||sum(from_paid) from ledger.company_member_transfers
  where company=current_setting('g392.co')::uuid),
  (pg_temp.co(current_setting('g392.co')::uuid)->>'promo')||'/'||(pg_temp.co(current_setting('g392.co')::uuid)->>'paid'),
  'and per bucket');
select ok((select bool_and(ok) from ledger.check_invariants() where check_name<>'holds_resolved_within_1h'),
  'ledger invariants hold');
select ok(not exists(select 1 from ledger.operations where kind='company_member_transfer'
  and id not in (select operation from ledger.company_member_transfers)),'every transfer operation has its receipt');
select throws_ok(format('select ledger.reverse(%L,%L,%L,%L)',(select operation from ledger.company_member_transfers
  where request=current_setting('g392.r1')::uuid),'undo','op:test','g392-reverse'),'P0001','ledger_not_reversible',
  'a transfer is final: the generic reversal refuses it');

select * from finish();
rollback;
