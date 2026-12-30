-- Revert the capability while retaining existing channel visibility and request history.
begin;
set local lock_timeout='10s';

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

drop trigger company_conversation_check_new_size on atum_private.company_conversation_participants;
drop function atum_private.company_conversation_check_new_size();
drop function atum.company_channel_command_v14(uuid,uuid,uuid,jsonb);
alter function atum.company_channel_command_v14_pre_0577(uuid,uuid,uuid,jsonb)
  rename to company_channel_command_v14;
grant execute on function atum.company_channel_command_v14(uuid,uuid,uuid,jsonb) to service_role;
drop function atum.company_channel_set_visibility(uuid,uuid,uuid,jsonb);

-- Keep immutable historical attachment references readable if a channel was converted.
commit;
