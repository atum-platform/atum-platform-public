-- 0369: restore company wallet reads through PostgREST and open the existing
-- PayOS-backed company order authority to company owners and administrators.
--
-- PostgREST classifies STABLE RPCs as read-only, but company_role_v13() reaches
-- company_actor(), whose SELECT FOR SHARE is an intentional identity fence.
-- Mark every public company-funding RPC on that locking read path VOLATILE.
-- Reuse 0322's company-payee order/ledger model; no new money table or credit
-- path is introduced.
begin;
set local lock_timeout='10s';

do $guard$
declare v record;v_oid regprocedure;v_volatility "char";v_body_md5 text;
begin
  for v in select * from (values
    ('atum.company_wallet_v2(uuid,uuid)','s','4ac3cb7e8ef68d47892440d871258046'),
    ('atum.company_proton_topup_catalog(uuid,uuid)','s','382340c8a51580e3f8082bd5d7d89a1d'),
    ('atum.company_proton_topup_owner_authorize(uuid,uuid)','s','c3411f260b4abb3249f6b05110db7b01'),
    ('atum.company_proton_topup_create(uuid,uuid,jsonb,text)','v','1a98a29ccd80a912c85c08a32752568a'),
    ('atum.company_proton_topup_order(uuid,uuid,uuid)','s','9b498186ebd4c1f884caabaf6ac4bcd9')
  ) expected(signature,volatility,body_md5) loop
    v_oid:=to_regprocedure(v.signature);
    if v_oid is null then raise exception '0369 refused: predecessor % is absent',v.signature;end if;
    select p.provolatile,md5(p.prosrc) into v_volatility,v_body_md5 from pg_proc p where p.oid=v_oid;
    if v_volatility<>v.volatility::"char" or v_body_md5 is distinct from v.body_md5 then
      raise exception '0369 refused: predecessor % changed',v.signature;
    end if;
  end loop;
end
$guard$;

create or replace function atum.company_wallet_v2(p_actor uuid,p_company uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_checkout boolean;v_revision bigint;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;
  select coalesce(checkout_open,false) into v_checkout from ledger.settings where singleton;
  select revision into v_revision from atum_private.company_funding_policy where company=p_company;
  return jsonb_build_object('schemaVersion',2,'companyId',p_company,'unit','micro_proton',
    'balances',atum_private.company_wallet_balances_v2(p_company),
    'checkoutOpen',coalesce(v_checkout,false),'canTopUp',v_role in ('owner','admin') and coalesce(v_checkout,false),
    'aiEnabled',atum_private.company_ai_enabled_for_wallet(p_company),
    'policyRevision',coalesce(v_revision,1));
end $$;
alter function atum.company_proton_topup_catalog(uuid,uuid) volatile;

-- Keep the historical RPC name for wire compatibility. Its successor role is
-- owner-or-admin authority, matching wallet/catalog administration.
create or replace function atum.company_proton_topup_owner_authorize(p_actor uuid,p_company uuid) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin') then
    raise exception 'matrix_denied';
  end if;
  return true;
end $$;

create or replace function atum.company_proton_topup_create(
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
  if atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin') then raise exception 'matrix_denied';end if;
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

create or replace function atum.company_proton_topup_order(p_actor uuid,p_company uuid,p_order uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;
begin
  if p_order is null then raise exception 'matrix_invalid';end if;
  if atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin') then raise exception 'matrix_denied';end if;
  select * into v_order from atum_private.matrix_proton_topup_orders
    where id=p_order and payee_kind='company' and payee_principal=p_company;
  if not found then raise exception 'matrix_not_found';end if;
  return atum_private.company_proton_topup_envelope(v_order);
end $$;

do $post_guard$
declare v record;v_oid regprocedure;v_volatility "char";v_body_md5 text;
begin
  for v in select * from (values
    ('atum.company_wallet_v2(uuid,uuid)','v','276f9cec3586b3ec37ac7960a0b1fdcf'),
    ('atum.company_proton_topup_catalog(uuid,uuid)','v','382340c8a51580e3f8082bd5d7d89a1d'),
    ('atum.company_proton_topup_owner_authorize(uuid,uuid)','v','d3bddae4ebf8405d5cfa3452b82330ce'),
    ('atum.company_proton_topup_create(uuid,uuid,jsonb,text)','v','e4f7cdb6b8813ae09d0c7a3c7a0e7091'),
    ('atum.company_proton_topup_order(uuid,uuid,uuid)','v','2da8157b53a5585e91d467d35e1db9c9')
  ) expected(signature,volatility,body_md5) loop
    v_oid:=to_regprocedure(v.signature);
    select p.provolatile,md5(p.prosrc) into v_volatility,v_body_md5 from pg_proc p where p.oid=v_oid;
    if v_volatility<>v.volatility::"char" or v_body_md5 is distinct from v.body_md5 then
      raise exception '0369 apply refused: % was not changed exactly',v.signature;
    end if;
  end loop;
end
$post_guard$;

commit;
