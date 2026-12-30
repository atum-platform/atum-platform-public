-- Company AI Release B: company Proton wallet and owner-funded top-up.
--
-- Amendment A1 keeps 0322 financial but wallet-only. It extends the existing
-- Proton ledger, Matrix PayOS order authority and operator refund path. Company
-- AI execution, reservations, admission and settlement belong to 0323.
--
-- 0190 is production-held, so this file must not require its objects. The
-- refund table is read only through a guarded dynamic statement: when 0190 is
-- absent (production today) there are no refunds and no marker; when 0190 is
-- applied later the same reads see its rows. 0322 creates no refund object, so
-- a later 0190 is never refused by an invented partial table. A later UNMODIFIED
-- 0190 still regresses two things and must be repaired first or remain held:
-- its operations_kind_check drops 0314's agent_hire/agent_hire_renewal kinds,
-- and its matrix_proton_topup_record_payment replaces the company-aware body
-- below with the personal-only one. The runbook keeps 0190 held.
begin;
set local lock_timeout = '10s';

do $preflight$
begin
  if exists (
      select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='matrix_proton_topup_orders'
        and column_name='payee_kind'
    )
    or to_regprocedure('atum.company_wallet_v2(uuid,uuid)') is not null
    or to_regprocedure('atum.company_proton_topup_create(uuid,uuid,jsonb,text)') is not null then
    raise exception '0322 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum_private.company_role_v13(uuid,uuid)') is null
    or to_regprocedure('atum.company_funding_credit(uuid,bigint,text,uuid)') is null
    or to_regprocedure('atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)') is null
    or to_regclass('atum_private.matrix_proton_topup_packs') is null
    or to_regclass('atum_private.matrix_proton_topup_orders') is null then
    raise exception '0322 refused: apply company, Proton checkout and payment authorities first';
  end if;
end $preflight$;

-- Existing rows are personal. The trigger supplies the same immutable values
-- for future personal inserts, while company inserts must name the organization
-- payee and the human owner who initiated the purchase separately.
alter table atum_private.matrix_proton_topup_orders
  add column payee_kind text not null default 'human'
    check(payee_kind in ('human','company')),
  add column payee_principal uuid references atum.principals(id),
  add column purchased_by uuid references atum.principals(id);
update atum_private.matrix_proton_topup_orders
set payee_principal=owner,purchased_by=owner;
alter table atum_private.matrix_proton_topup_orders
  alter column payee_principal set not null,
  alter column purchased_by set not null,
  add constraint matrix_proton_topup_payee_shape check(
    owner=payee_principal
    and (payee_kind='company' or purchased_by=payee_principal)
  );

create function atum_private.matrix_proton_topup_payee_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_payee_kind text;v_purchaser_kind text;
begin
  if tg_op='INSERT' and new.payee_kind='human' then
    new.payee_principal:=coalesce(new.payee_principal,new.owner);
    new.purchased_by:=coalesce(new.purchased_by,new.owner);
  end if;
  if tg_op='UPDATE' and (new.payee_kind,new.payee_principal,new.purchased_by,new.owner)
      is distinct from (old.payee_kind,old.payee_principal,old.purchased_by,old.owner) then
    raise exception 'matrix_topup_payee_immutable' using errcode='P0001';
  end if;
  select kind into v_payee_kind from atum.principals where id=new.payee_principal;
  select kind into v_purchaser_kind from atum.principals where id=new.purchased_by;
  if new.owner<>new.payee_principal or v_purchaser_kind<>'human'
    or (new.payee_kind='human' and (v_payee_kind<>'human' or new.purchased_by<>new.payee_principal))
    or (new.payee_kind='company' and v_payee_kind<>'organization') then
    raise exception 'matrix_topup_payee_invalid' using errcode='P0001';
  end if;
  return new;
end $$;
create trigger matrix_proton_topup_payee_guard
before insert or update on atum_private.matrix_proton_topup_orders
for each row execute function atum_private.matrix_proton_topup_payee_guard();
create index matrix_proton_topup_company_history
  on atum_private.matrix_proton_topup_orders(payee_principal,created_at desc)
  where payee_kind='company';

-- Payment reconciliation remains valid after owner transfer, workspace
-- retirement or company suspension. This helper is credit-only: holds still use
-- company_ledger_accounts and therefore retain the active-company gate.
create function atum_private.company_ledger_accounts_for_credit(p_company uuid)
returns ledger.principal_accounts
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals p
  join atum_private.company_workspaces c on c.principal=p.id
  where p.id=p_company and p.kind='organization' for share of p;
  if not found then raise exception 'matrix_denied';end if;
  return ledger._create_accounts(p_company);
end $$;

create or replace function atum.company_funding_credit(
  p_company uuid,p_amount bigint,p_reference text,p_request uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb;
begin
  if p_request is null then raise exception 'matrix_invalid';end if;
  if p_amount is null or p_amount<=0 or p_reference is null or length(p_reference) not between 1 and 200
    then perform ledger._fail('ledger_invalid_argument');end if;
  v_result:=ledger._replay('topup','company-credit:'||p_request::text,
    ledger._fingerprint(jsonb_build_array('topup',p_company,p_amount,p_reference)));
  if v_result is not null then return v_result;end if;
  return ledger._topup(p_company,p_amount,p_reference,'company-credit:'||p_request::text,
    atum_private.company_ledger_accounts_for_credit(p_company));
end $$;

-- The existing public ledger.grant_promo remains human-only. Company pack
-- bonuses use the same ledger accounts and operation kind through this private,
-- trusted helper; callers never supply a promotional amount over a native route.
create function atum_private.company_funding_grant_promo(
  p_company uuid,p_amount bigint,p_reason text,p_key text
) returns jsonb
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare
  fp text:=ledger._fingerprint(jsonb_build_array('grant_promo',p_company,p_amount,p_reason));
  op uuid:=gen_random_uuid();a ledger.principal_accounts;r jsonb;
begin
  if p_amount is null or p_amount<=0 or p_reason is null or length(p_reason) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r:=ledger._replay('grant_promo',p_key,fp);
  if r is not null then return r;end if;
  a:=atum_private.company_ledger_accounts_for_credit(p_company);
  perform ledger._lock(array[ledger._system('promo'),a.promo]);
  perform ledger._move(op,'grant_promo',p_reason,
    array[ledger._tr(ledger._system('promo'),a.promo,p_amount)]);
  r:=jsonb_build_object('operation',op,'kind','grant_promo','principal',p_company,
    'amount',p_amount,'reason',p_reason,'balances',ledger._balances(p_company));
  return ledger._record(op,'grant_promo',p_key,fp,p_company,p_reason,r);
end $$;

-- 0190's late-payment rule is preserved. A confirmed company payment credits
-- paid and promo buckets atomically in this transaction; exact replay returns
-- before either helper, and the globally unique payment reference prevents the
-- same bank payment from crediting a personal and company payee.
create or replace function atum.matrix_proton_topup_record_payment(
  p_order_code bigint,p_provider_id text,p_amount_vnd bigint,p_status text,p_checkout_url text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_order atum_private.matrix_proton_topup_orders;
  v_marker jsonb:='{}'::jsonb;
  v_refunded boolean:=false;
begin
  if p_provider_id is null or p_provider_id !~ '^[A-Za-z0-9_-]{1,128}$'
    or p_status not in ('pending','paid','cancelled','expired')
    or (p_checkout_url is not null and p_checkout_url<>'https://pay.payos.vn/web/'||p_provider_id) then
    raise exception 'matrix_payment_mismatch';
  end if;
  select * into v_order from atum_private.matrix_proton_topup_orders
    where order_code=p_order_code for update;
  if not found then raise exception 'matrix_not_found';end if;
  if p_amount_vnd is null or v_order.amount_vnd<>p_amount_vnd
    or (v_order.provider_id is not null and v_order.provider_id<>p_provider_id) then
    raise exception 'matrix_payment_mismatch';
  end if;
  -- 0190 is production-held: the refund table may not exist at all. Resolve it
  -- dynamically so this body is identical in both histories.
  if to_regclass('atum_private.matrix_proton_topup_refunds') is not null then
    execute 'select exists(select 1 from atum_private.matrix_proton_topup_refunds r
        where r.order_id=$1 and r.category=$2 and r.order_status<>$3)'
      into v_refunded using v_order.id,'uncredited','paid';
    if v_refunded then v_marker:=jsonb_build_object('refunded',true);end if;
  end if;
  if v_order.status='paid' then
    return atum_private.matrix_proton_topup_order_json(v_order)||v_marker;
  end if;
  if p_status='paid' then
    if v_marker='{}'::jsonb then
      if v_order.payee_kind='company' then
        perform atum.company_funding_credit(v_order.payee_principal,v_order.paid_micro_protons,
          'matrix-payos:'||v_order.order_code::text,v_order.id);
        if v_order.bonus_micro_protons>0 then
          perform atum_private.company_funding_grant_promo(v_order.payee_principal,
            v_order.bonus_micro_protons,'matrix-payos:'||v_order.order_code::text,
            'matrix-payos:promo:'||v_order.id::text);
        end if;
      else
        perform ledger.topup(v_order.owner,v_order.paid_micro_protons,
          'matrix-payos:'||v_order.order_code::text,'matrix-payos:paid:'||v_order.id::text);
        perform ledger.grant_promo(v_order.owner,v_order.bonus_micro_protons,
          'matrix-payos:'||v_order.order_code::text,'matrix-payos:promo:'||v_order.id::text);
      end if;
    end if;
  elsif v_order.status in ('cancelled','expired') then
    return atum_private.matrix_proton_topup_order_json(v_order)||v_marker;
  end if;
  update atum_private.matrix_proton_topup_orders
  set status=p_status,provider_id=p_provider_id,
    checkout_url=coalesce(p_checkout_url,checkout_url),
    paid_at=case when p_status='paid' then clock_timestamp() else null end
  where id=v_order.id returning * into v_order;
  return atum_private.matrix_proton_topup_order_json(v_order)||v_marker;
end $$;

create function atum_private.company_wallet_balances_v2(p_company uuid) returns jsonb
language sql stable set search_path=pg_catalog,pg_temp as $$
  with a as(select * from ledger.principal_accounts where principal=p_company),b as(
    select
      coalesce((select balance from ledger.pgledger_accounts where id=a.paid),0)::bigint as paid_available,
      coalesce((select balance from ledger.pgledger_accounts where id=a.earned),0)::bigint as earned_available,
      coalesce((select balance from ledger.pgledger_accounts where id=a.promo),0)::bigint as promo_available,
      coalesce((select balance from ledger.pgledger_accounts where id=a.held_paid),0)::bigint as paid_held,
      coalesce((select balance from ledger.pgledger_accounts where id=a.held_earned),0)::bigint as earned_held,
      coalesce((select balance from ledger.pgledger_accounts where id=a.held_promo),0)::bigint as promo_held
    from a)
  select coalesce((select jsonb_build_object(
    'paid',paid_available+paid_held,'earned',earned_available+earned_held,
    'promo',promo_available+promo_held,'held',paid_held+earned_held+promo_held,
    'available',paid_available+earned_available+promo_available) from b),
    jsonb_build_object('paid',0,'earned',0,'promo',0,'held',0,'available',0))
$$;

-- 0321 is intentionally an independent lane. Before it is installed, the
-- existing explicit funding policy is respected and an untouched company is
-- default-on. Once 0321 exists, dynamic lookup reads its single Company AI
-- switch without creating a schema dependency in 0322.
create function atum_private.company_ai_enabled_for_wallet(p_company uuid) returns boolean
language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare v_enabled boolean;
begin
  if to_regclass('atum_private.company_ai_agents') is not null then
    execute 'select enabled from atum_private.company_ai_agents where company=$1'
      into v_enabled using p_company;
  end if;
  if v_enabled is null then
    select enabled into v_enabled from atum_private.company_funding_policy where company=p_company;
  end if;
  return coalesce(v_enabled,true);
end $$;

create function atum_private.company_proton_topup_order_v2(
  v atum_private.matrix_proton_topup_orders
) returns jsonb
language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare projected jsonb:=atum_private.matrix_proton_topup_order_json(v);v_state text;
begin
  if v.payee_kind<>'company' then raise exception 'matrix_denied';end if;
  v_state:=projected->>'status';
  return jsonb_strip_nulls(jsonb_build_object(
    'schemaVersion',2,'companyId',v.payee_principal,'orderId',v.id,'packId',v.pack_id,
    'protons',(v.paid_micro_protons+v.bonus_micro_protons)/1000000,
    'state',v_state,'credited',coalesce((projected->>'credited')::boolean,v_state='paid'),
    'checkoutUrl',case when v_state='pending' and v.checkout_url~
      '^https://pay[.]payos[.]vn/web/[A-Za-z0-9_-]{1,128}$' then v.checkout_url end));
end $$;

create function atum_private.company_proton_topup_adapter_order(
  v atum_private.matrix_proton_topup_orders
) returns jsonb
language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare v_refunded boolean:=false;
begin
  -- A SQL body cannot reference a table that may not exist (0190 is held), so
  -- the refund projection is resolved dynamically; absence means no refunds.
  if to_regclass('atum_private.matrix_proton_topup_refunds') is not null then
    execute 'select exists(select 1 from atum_private.matrix_proton_topup_refunds r
        where r.order_id=$1 and (r.category<>$2 or r.order_status<>$3))'
      into v_refunded using v.id,'uncredited','paid';
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'orderId',v.id,'orderCode',v.order_code,'amountVnd',v.amount_vnd,
    'state',v.status,
    'lifecycleState',case when v_refunded then 'refunded'
      when v.status in ('cancelled','expired') then 'failed'
      when v.status='paid' then 'paid'
      else 'pending' end,
    'checkoutOrigin',v.checkout_origin,
    'creationExpiresAt',v.creation_expires_at,'providerId',v.provider_id,
    'checkoutUrl',v.checkout_url));
end $$;

create function atum_private.company_proton_topup_envelope(
  v atum_private.matrix_proton_topup_orders
) returns jsonb
language sql stable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('order',atum_private.company_proton_topup_order_v2(v),
    'adapter',atum_private.company_proton_topup_adapter_order(v))
$$;

create function atum.company_wallet_v2(p_actor uuid,p_company uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_checkout boolean;v_revision bigint;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;
  select coalesce(checkout_open,false) into v_checkout from ledger.settings where singleton;
  select revision into v_revision from atum_private.company_funding_policy where company=p_company;
  return jsonb_build_object('schemaVersion',2,'companyId',p_company,'unit','micro_proton',
    'balances',atum_private.company_wallet_balances_v2(p_company),
    'checkoutOpen',coalesce(v_checkout,false),'canTopUp',v_role='owner' and coalesce(v_checkout,false),
    'aiEnabled',atum_private.company_ai_enabled_for_wallet(p_company),
    'policyRevision',coalesce(v_revision,1));
end $$;

create function atum.company_proton_topup_catalog(p_actor uuid,p_company uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;
  return jsonb_build_object('schemaVersion',2,'companyId',p_company,
    'packs',coalesce((select jsonb_agg(jsonb_build_object(
      'schemaVersion',2,'packId',p.id,
      'protons',(p.paid_micro_protons+p.bonus_micro_protons)/1000000,
      'paidMicroProtons',p.paid_micro_protons,'promoMicroProtons',p.bonus_micro_protons,
      'totalMicroProtons',p.paid_micro_protons+p.bonus_micro_protons,'amountVnd',p.amount_vnd)
      order by p.amount_vnd) from atum_private.matrix_proton_topup_packs p where p.active),'[]'::jsonb));
end $$;

-- The Shell checks this before provider readiness so an admin/member cannot
-- turn a missing checkout adapter into an authority oracle. Order creation and
-- reads repeat the same owner check in their effect-owning functions.
create function atum.company_proton_topup_owner_authorize(p_actor uuid,p_company uuid) returns boolean
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.company_role_v13(p_actor,p_company)<>'owner' then
    raise exception 'matrix_denied';
  end if;
  return true;
end $$;

create function atum.company_proton_topup_create(
  p_actor uuid,p_company uuid,p_input jsonb,p_checkout_origin text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid;v_pack atum_private.matrix_proton_topup_packs;v_order atum_private.matrix_proton_topup_orders;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or p_input->>'schemaVersion'<>'2'
    or coalesce(p_input->>'requestId','')!~'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    or coalesce(p_input->>'packId','')!~'^[a-z0-9][a-z0-9-]{0,63}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('schemaVersion','requestId','packId'))
    or p_checkout_origin is null or p_checkout_origin!~'^https://[A-Za-z0-9.-]+(:[0-9]+)?$' then
    raise exception 'matrix_invalid';
  end if;
  if atum_private.company_role_v13(p_actor,p_company)<>'owner' then raise exception 'matrix_denied';end if;
  if not coalesce((select checkout_open from ledger.settings where singleton),false) then
    raise exception 'matrix_checkout_unavailable';
  end if;
  v_request:=(p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('matrix-proton-topup:'||p_company::text,161));
  select * into v_order from atum_private.matrix_proton_topup_orders
    where owner=p_company and idempotency_key=v_request;
  if found then
    if v_order.payee_kind<>'company' or v_order.pack_id<>p_input->>'packId' then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_proton_topup_envelope(v_order);
  end if;
  select * into v_pack from atum_private.matrix_proton_topup_packs
    where id=p_input->>'packId' and active;
  if not found then raise exception 'matrix_invalid';end if;
  if exists(select 1 from atum_private.matrix_proton_topup_orders
      where owner=p_company and status in ('creating','pending')) then
    raise exception 'matrix_order_pending';
  end if;
  insert into atum_private.matrix_proton_topup_orders
    (owner,payee_kind,payee_principal,purchased_by,idempotency_key,pack_id,amount_vnd,
     paid_micro_protons,bonus_micro_protons,checkout_origin)
  values(p_company,'company',p_company,p_actor,v_request,v_pack.id,v_pack.amount_vnd,
    v_pack.paid_micro_protons,v_pack.bonus_micro_protons,p_checkout_origin)
  returning * into v_order;
  return atum_private.company_proton_topup_envelope(v_order);
end $$;

create function atum.company_proton_topup_order(p_actor uuid,p_company uuid,p_order uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
begin
  if p_order is null then raise exception 'matrix_invalid';end if;
  if atum_private.company_role_v13(p_actor,p_company)<>'owner' then raise exception 'matrix_denied';end if;
  select * into v_order from atum_private.matrix_proton_topup_orders
    where id=p_order and payee_kind='company' and payee_principal=p_company;
  if not found then raise exception 'matrix_not_found';end if;
  return atum_private.company_proton_topup_envelope(v_order);
end $$;

create function atum.company_proton_topup_for_provider(p_order_code bigint) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_proton_topup_envelope(o)
  from atum_private.matrix_proton_topup_orders o
  where o.order_code=p_order_code and o.payee_kind='company'
$$;

create function atum.company_proton_topup_claim_creation(p_order uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;v_claim jsonb;
begin
  select * into v_order from atum_private.matrix_proton_topup_orders
    where id=p_order and payee_kind='company';
  if not found then raise exception 'matrix_not_found';end if;
  v_claim:=atum.matrix_proton_topup_claim_creation(p_order);
  select * into v_order from atum_private.matrix_proton_topup_orders where id=p_order;
  return jsonb_build_object('claimed',(v_claim->>'claimed')::boolean,
    'order',atum_private.company_proton_topup_order_v2(v_order),
    'adapter',atum_private.company_proton_topup_adapter_order(v_order));
end $$;

create function atum.company_proton_topup_record_creation_rejection(p_order uuid,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
begin
  perform 1 from atum_private.matrix_proton_topup_orders where id=p_order and payee_kind='company';
  if not found then raise exception 'matrix_not_found';end if;
  perform atum.matrix_proton_topup_record_creation_rejection(p_order,p_reason);
  select * into v_order from atum_private.matrix_proton_topup_orders where id=p_order;
  return atum_private.company_proton_topup_envelope(v_order);
end $$;

create function atum.company_proton_topup_record_payment_details(
  p_order uuid,p_order_code bigint,p_amount_vnd bigint,p_qr_code text,p_bank_bin text,
  p_account_number text,p_account_name text,p_description text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
begin
  perform 1 from atum_private.matrix_proton_topup_orders where id=p_order and payee_kind='company';
  if not found then raise exception 'matrix_not_found';end if;
  perform atum.matrix_proton_topup_record_payment_details(p_order,p_order_code,p_amount_vnd,
    p_qr_code,p_bank_bin,p_account_number,p_account_name,p_description);
  select * into v_order from atum_private.matrix_proton_topup_orders where id=p_order;
  return atum_private.company_proton_topup_envelope(v_order);
end $$;

create function atum.company_proton_topup_record_payment(
  p_order_code bigint,p_provider_id text,p_amount_vnd bigint,p_status text,p_checkout_url text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
begin
  perform 1 from atum_private.matrix_proton_topup_orders
    where order_code=p_order_code and payee_kind='company';
  if not found then raise exception 'matrix_not_found';end if;
  perform atum.matrix_proton_topup_record_payment(p_order_code,p_provider_id,p_amount_vnd,p_status,p_checkout_url);
  select * into v_order from atum_private.matrix_proton_topup_orders where order_code=p_order_code;
  return atum_private.company_proton_topup_envelope(v_order);
end $$;

revoke all on function
  atum_private.matrix_proton_topup_payee_guard(),
  atum_private.company_ledger_accounts_for_credit(uuid),
  atum_private.company_funding_grant_promo(uuid,bigint,text,text),
  atum_private.company_wallet_balances_v2(uuid),
  atum_private.company_ai_enabled_for_wallet(uuid),
  atum_private.company_proton_topup_order_v2(atum_private.matrix_proton_topup_orders),
  atum_private.company_proton_topup_adapter_order(atum_private.matrix_proton_topup_orders),
  atum_private.company_proton_topup_envelope(atum_private.matrix_proton_topup_orders)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- 0190 is production-held: ledger_operator exists only where 0190 applied, so
-- revoking from it must not make this file require the held migration.
do $$
begin
  if exists (select 1 from pg_roles where rolname='ledger_operator') then
    execute format('revoke all on function
      atum_private.matrix_proton_topup_payee_guard(),
      atum_private.company_ledger_accounts_for_credit(uuid),
      atum_private.company_funding_grant_promo(uuid,bigint,text,text),
      atum_private.company_wallet_balances_v2(uuid),
      atum_private.company_ai_enabled_for_wallet(uuid),
      atum_private.company_proton_topup_order_v2(atum_private.matrix_proton_topup_orders),
      atum_private.company_proton_topup_adapter_order(atum_private.matrix_proton_topup_orders),
      atum_private.company_proton_topup_envelope(atum_private.matrix_proton_topup_orders)
      from %I','ledger_operator');
  end if;
end $$;

revoke all on function
  atum.company_wallet_v2(uuid,uuid),
  atum.company_proton_topup_catalog(uuid,uuid),
  atum.company_proton_topup_owner_authorize(uuid,uuid),
  atum.company_proton_topup_create(uuid,uuid,jsonb,text),
  atum.company_proton_topup_order(uuid,uuid,uuid),
  atum.company_proton_topup_for_provider(bigint),
  atum.company_proton_topup_claim_creation(uuid),
  atum.company_proton_topup_record_creation_rejection(uuid,text),
  atum.company_proton_topup_record_payment_details(uuid,bigint,bigint,text,text,text,text,text),
  atum.company_proton_topup_record_payment(bigint,text,bigint,text,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
do $$
begin
  if exists (select 1 from pg_roles where rolname='ledger_operator') then
    execute format('revoke all on function
      atum.company_wallet_v2(uuid,uuid),
      atum.company_proton_topup_catalog(uuid,uuid),
      atum.company_proton_topup_owner_authorize(uuid,uuid),
      atum.company_proton_topup_create(uuid,uuid,jsonb,text),
      atum.company_proton_topup_order(uuid,uuid,uuid),
      atum.company_proton_topup_for_provider(bigint),
      atum.company_proton_topup_claim_creation(uuid),
      atum.company_proton_topup_record_creation_rejection(uuid,text),
      atum.company_proton_topup_record_payment_details(uuid,bigint,bigint,text,text,text,text,text),
      atum.company_proton_topup_record_payment(bigint,text,bigint,text,text)
      from %I','ledger_operator');
  end if;
end $$;
grant execute on function
  atum.company_wallet_v2(uuid,uuid),
  atum.company_proton_topup_catalog(uuid,uuid),
  atum.company_proton_topup_owner_authorize(uuid,uuid),
  atum.company_proton_topup_create(uuid,uuid,jsonb,text),
  atum.company_proton_topup_order(uuid,uuid,uuid),
  atum.company_proton_topup_for_provider(bigint),
  atum.company_proton_topup_claim_creation(uuid),
  atum.company_proton_topup_record_creation_rejection(uuid,text),
  atum.company_proton_topup_record_payment_details(uuid,bigint,bigint,text,text,text,text,text),
  atum.company_proton_topup_record_payment(bigint,text,bigint,text,text)
  to service_role;

-- Replaced functions retain their established grants; state them explicitly so
-- rollback/reapply cannot broaden either financial entry point.
revoke all on function atum.company_funding_credit(uuid,bigint,text,uuid),
  atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
do $$
begin
  if exists (select 1 from pg_roles where rolname='ledger_operator') then
    execute format('revoke all on function
      atum.company_funding_credit(uuid,bigint,text,uuid),
      atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)
      from %I','ledger_operator');
  end if;
end $$;
grant execute on function atum.company_funding_credit(uuid,bigint,text,uuid),
  atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text) to service_role;

commit;
