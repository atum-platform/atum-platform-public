-- Rolls 0152 back to 0129's purchase function. The refusals 0152 recorded are removed
-- first: 0129's function would answer a replay of such a key with the recorded refusal as
-- if it were a purchase outcome. After this, a refused key is re-executed on replay again,
-- which is exactly the re-review's R5, so prefer forward-fixing. Nothing here moves money:
-- a recorded refusal never wrote a purchase, debit or entitlement.
begin;
lock table atum_private.catalog_purchase_requests in share row exclusive mode;
delete from atum_private.catalog_purchase_requests where result ->> 'outcome' = 'refused';
-- 0129's body, verbatim.
create or replace function atum.desktop_purchase_catalog_item(
  target_user_id uuid, target_offer_id uuid, target_offer_version integer,
  target_idempotency_key uuid, target_assistant_id uuid default null
) returns jsonb language plpgsql security definer set search_path='' as $$
declare prior atum_private.catalog_purchase_requests%rowtype; result jsonb; current_purchase jsonb;
 current_entitlement atum_private.catalog_entitlements%rowtype;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then
    raise exception 'denied' using errcode='42501';
  end if;
  if target_offer_id is null or target_offer_version is null or target_offer_version < 1
    or target_idempotency_key is null then raise exception 'invalid_request' using errcode='22023'; end if;
  perform atum_private.ensure_proton_wallet(target_user_id);
  insert into atum_private.proton_wallets(user_id) values(target_user_id) on conflict do nothing;
  perform 1 from atum_private.proton_wallets where user_id=target_user_id for update;
  select * into prior from atum_private.catalog_purchase_requests
    where user_id=target_user_id and idempotency_key=target_idempotency_key;
  if found then
    if prior.offer_id <> target_offer_id or prior.offer_version <> target_offer_version
      or prior.assistant_id is distinct from target_assistant_id then
      raise exception 'idempotency_conflict' using errcode='22023';
    end if;
    if prior.result->'purchase'->>'id' is not null then
      current_purchase := atum.desktop_catalog_purchase(target_user_id,(prior.result->'purchase'->>'id')::uuid);
      return prior.result || current_purchase || jsonb_build_object('outcome',
        case when current_purchase->'purchase'->>'status'='refunded' then 'refunded' else 'completed' end);
    end if;
    if prior.result->>'outcome'='already_owned' then
      select * into current_entitlement from atum_private.catalog_entitlements
        where user_id=target_user_id and assistant_id is not distinct from target_assistant_id
          and kind=prior.result->'entitlement'->>'kind' and item_id=prior.result->'entitlement'->>'id';
      return prior.result || jsonb_build_object('entitlement',
        case when current_entitlement.entitlement_id is null then null
          else atum_private.catalog_entitlement_projection(current_entitlement) end);
    end if;
    return prior.result;
  end if;
  result := atum_private.purchase_catalog_for_agent(target_user_id,target_offer_id,
    target_offer_version,target_idempotency_key,target_assistant_id);
  insert into atum_private.catalog_purchase_requests(user_id,idempotency_key,offer_id,offer_version,assistant_id,result)
    values(target_user_id,target_idempotency_key,target_offer_id,target_offer_version,target_assistant_id,result);
  return result;
end;
$$;
revoke all on function atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid) from public,anon,authenticated;
grant execute on function atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid) to service_role;
commit;
