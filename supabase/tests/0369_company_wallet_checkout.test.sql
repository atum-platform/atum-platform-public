-- 0369: service-role/PostgREST company wallet reads and company PayOS order lifecycle.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql;return 'no error';
exception when others then return sqlstate||'/'||sqlerrm;end $$;

select set_config('c369.owner',atum.matrix_resolve_principal('https://company-wallet-0369.test/','owner')->>'principal',true);
select set_config('c369.admin',atum.matrix_resolve_principal('https://company-wallet-0369.test/','admin')->>'principal',true);
select set_config('c369.member',atum.matrix_resolve_principal('https://company-wallet-0369.test/','member')->>'principal',true);
select set_config('c369.company',atum.company_workspace_command(current_setting('c369.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Company wallet 0369'))#>>'{company,id}',true);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at)
values
  (current_setting('c369.company')::uuid,current_setting('c369.admin')::uuid,'admin','active',current_setting('c369.owner')::uuid,clock_timestamp()),
  (current_setting('c369.company')::uuid,current_setting('c369.member')::uuid,'member','active',current_setting('c369.owner')::uuid,clock_timestamp());
update ledger.settings set checkout_open=true where singleton;

select ok((select count(*)=4 and bool_and(provolatile='v') from pg_proc where oid=any(array[
    'atum.company_wallet_v2(uuid,uuid)'::regprocedure,
    'atum.company_proton_topup_catalog(uuid,uuid)'::regprocedure,
    'atum.company_proton_topup_owner_authorize(uuid,uuid)'::regprocedure,
    'atum.company_proton_topup_order(uuid,uuid,uuid)'::regprocedure
  ])),'PostgREST classifies every membership-locking company funding RPC as read-write');
select ok((select bool_and(prosecdef and proconfig=array['search_path=pg_catalog, pg_temp'])
    from pg_proc where oid=any(array[
      'atum.company_wallet_v2(uuid,uuid)'::regprocedure,
      'atum.company_proton_topup_catalog(uuid,uuid)'::regprocedure,
      'atum.company_proton_topup_owner_authorize(uuid,uuid)'::regprocedure,
      'atum.company_proton_topup_create(uuid,uuid,jsonb,text)'::regprocedure,
      'atum.company_proton_topup_order(uuid,uuid,uuid)'::regprocedure
    ])),'the successor preserves security-definer and pinned search paths');
select ok((select position('for share' in lower(prosrc))>0 from pg_proc
    where oid='atum_private.company_actor(uuid)'::regprocedure),
  'the repair preserves the membership lock instead of weakening authority');

-- This is the API call shape used by matrix-domain-server.ts: service_role,
-- public atum RPCs, named actor/company arguments. The VOLATILE assertion above
-- is the metadata PostgREST uses to choose a read-write transaction.
set local role service_role;
select atum.company_wallet_v2(current_setting('c369.owner')::uuid,current_setting('c369.company')::uuid) owner_wallet \gset
select atum.company_wallet_v2(current_setting('c369.admin')::uuid,current_setting('c369.company')::uuid) admin_wallet \gset
select atum.company_proton_topup_catalog(current_setting('c369.owner')::uuid,current_setting('c369.company')::uuid) owner_packs \gset
select atum.company_proton_topup_catalog(current_setting('c369.admin')::uuid,current_setting('c369.company')::uuid) admin_packs \gset
select pg_temp.err(format('select atum.company_wallet_v2(%L,%L)',current_setting('c369.member'),current_setting('c369.company'))) member_wallet \gset
select pg_temp.err(format('select atum.company_proton_topup_catalog(%L,%L)',current_setting('c369.member'),current_setting('c369.company'))) member_packs \gset
reset role;

select is(:'owner_wallet'::jsonb->>'canTopUp','true','an owner can buy company Proton packs through the API read');
select is(:'admin_wallet'::jsonb->>'canTopUp','false','administrative wallet read does not confer checkout authority');
select is(jsonb_array_length(:'owner_packs'::jsonb->'packs'),2,'the owner receives the existing two-pack catalog');
select is(:'admin_packs'::jsonb,:'owner_packs'::jsonb,'the administrator receives the same server-priced VND catalog');
select is(:'member_wallet'::text,'P0001/matrix_denied','an ordinary member cannot read company money');
select is(:'member_packs'::text,'P0001/matrix_denied','an ordinary member cannot read company packs');

select set_config('c369.request1',gen_random_uuid()::text,true);
set local role service_role;
select pg_temp.err(format('select atum.company_proton_topup_owner_authorize(%L,%L)',current_setting('c369.admin'),current_setting('c369.company'))) admin_denied \gset
select atum.company_proton_topup_create(current_setting('c369.owner')::uuid,current_setting('c369.company')::uuid,
  jsonb_build_object('schemaVersion',2,'requestId',current_setting('c369.request1')::uuid,'packId','protons-100k'),
  'https://checkout.atum.test') owner_created \gset
select pg_temp.err(format($q$select atum.company_proton_topup_create(%L,%L,%L::jsonb,%L)$q$,
  current_setting('c369.member'),current_setting('c369.company'),
  jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'packId','protons-100k')::text,
  'https://checkout.atum.test')) member_create \gset
reset role;

select is(:'admin_denied'::text,'P0001/matrix_denied','checkout preflight rejects a non-owner administrator');
select is(:'owner_created'::jsonb#>>'{order,companyId}',current_setting('c369.company'),'the company is the order payee');
select is((select purchased_by::text from atum_private.matrix_proton_topup_orders
    where id=(:'owner_created'::jsonb#>>'{order,orderId}')::uuid),current_setting('c369.owner'),
  'the initiating billing owner remains immutable purchase attribution');
select is(:'member_create'::text,'P0001/matrix_denied','an ordinary member cannot create a company order');

select set_config('c369.order1',:'owner_created'::jsonb#>>'{order,orderId}',true);
select set_config('c369.code1',:'owner_created'::jsonb#>>'{adapter,orderCode}',true);
set local role service_role;
select atum.company_proton_topup_order(current_setting('c369.owner')::uuid,current_setting('c369.company')::uuid,
  current_setting('c369.order1')::uuid) owner_order \gset
select pg_temp.err(format('select atum.company_proton_topup_order(%L,%L,%L)',current_setting('c369.admin'),
  current_setting('c369.company'),current_setting('c369.order1'))) admin_order \gset
select pg_temp.err(format('select atum.company_proton_topup_order(%L,%L,%L)',current_setting('c369.member'),
  current_setting('c369.company'),current_setting('c369.order1'))) member_order \gset
select atum.company_proton_topup_claim_creation(current_setting('c369.order1')::uuid) claimed \gset
select atum.company_proton_topup_record_payment(current_setting('c369.code1')::bigint,'company_pay_369',95000,
  'paid','https://pay.payos.vn/web/company_pay_369') paid_once \gset
select atum.company_proton_topup_record_payment(current_setting('c369.code1')::bigint,'company_pay_369',95000,
  'paid','https://pay.payos.vn/web/company_pay_369') paid_replay \gset
reset role;

select is(:'owner_order'::jsonb#>>'{order,orderId}',current_setting('c369.order1'),'the owner can poll their company order');
select is(:'admin_order'::text,'P0001/matrix_denied','an administrator cannot open the billing checkout order');
select is(:'member_order'::text,'P0001/matrix_denied','an ordinary member cannot poll company orders');
select is(:'claimed'::jsonb->>'claimed','true','the provider receives the existing once-only creation claim');
select is(:'paid_once'::jsonb,:'paid_replay'::jsonb,'duplicate PayOS/webhook reconciliation returns the same credited order');
select is((select count(*) from ledger.operations where principal=current_setting('c369.company')::uuid
  and kind='topup' and reference='matrix-payos:'||current_setting('c369.code1')),1::bigint,
  'duplicate reconciliation creates exactly one company paid credit');
select is((select count(*) from ledger.operations where principal=current_setting('c369.company')::uuid
  and kind='grant_promo' and reference='matrix-payos:'||current_setting('c369.code1')),1::bigint,
  'duplicate reconciliation creates exactly one company promo credit');

-- Failed/expired provider states are terminal without any Proton credit.
select set_config('c369.request2',gen_random_uuid()::text,true);
set local role service_role;
select atum.company_proton_topup_create(current_setting('c369.owner')::uuid,current_setting('c369.company')::uuid,
  jsonb_build_object('schemaVersion',2,'requestId',current_setting('c369.request2')::uuid,'packId','protons-100k'),
  'https://checkout.atum.test') expired_created \gset
select atum.company_proton_topup_claim_creation((:'expired_created'::jsonb#>>'{order,orderId}')::uuid);
select atum.company_proton_topup_record_payment((:'expired_created'::jsonb#>>'{adapter,orderCode}')::bigint,
  'company_expired_369',95000,'expired','https://pay.payos.vn/web/company_expired_369') expired_order \gset
reset role;
select is(:'expired_order'::jsonb#>>'{adapter,lifecycleState}','failed','an expired payment is a failed company order');
select is((select count(*) from ledger.operations where principal=current_setting('c369.company')::uuid
  and reference='matrix-payos:'||(:'expired_created'::jsonb#>>'{adapter,orderCode}')),0::bigint,
  'an expired payment credits no company Proton bucket');

select ok((select bool_and(ok) from ledger.check_invariants() where check_name<>'holds_resolved_within_1h'),
  'company checkout and replay preserve ledger invariants');

select * from finish();
rollback;
