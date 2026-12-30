-- The old store's findings as regression tests (public launch G2-17·CM, stream CM).
--
-- R5 of the 2026-09-12 re-review (atum-app atum-main docs/reviews/2026-09-12-atum-store-
-- rereview.md): a paid purchase refused while spending was off stayed on the desktop as
-- an "uncertain" attempt, and its "Check purchase" replayed the same key once spending
-- was on, turning a status check into a real charge. The desktop now drops the attempt,
-- but the platform still charged such a replay: a refusal raised before any write rolled
-- its own record back, so the key meant nothing the second time
-- (supabase/tests/0152_store_findings_regressions.test.sql fails that way without this migration).
--
-- The fix: the refusals whose cause can change without the buyer asking again (the
-- spending switch, the balance, the listing, and the target agent's eligibility) are
-- recorded against the purchase intent like every other outcome, and a replay of that key
-- answers the same refusal. Buying after that is a new confirmation with a new key.
-- Refusals that depend only on the request (invalid_request, idempotency_conflict, and
-- 0130's one-time checkout of a hired agent, which raises feature_unavailable with SQLSTATE
-- 22023, a property of the offer) still raise as before, and so does the caller's own
-- eligibility, checked before the wallet lock.
--
-- Changes: replaces atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid)
-- (0129), with one exception block around its existing call to
-- atum_private.purchase_catalog_for_agent. The recorded answer is
-- {"outcome":"refused","reason":<code>}; the route (store-handlers.ts) turns it back into
-- the same error the first request got, so the HTTP contract is unchanged. Deploy that
-- route before applying this migration: the older route would pass the record on as a 200
-- the installed desktop does not know. Hiring
-- (atum.desktop_hire_agent) keeps its resumable intent on purpose: the desktop resumes
-- a consented hire with the same key after the person fixes the refusal (see the map,
-- docs/reviews/2026-09-29-cm-g2-17-store-findings-map.md). No table, ledger or
-- composition change.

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
    -- offer_changed, and since 0152 a recorded refusal: the first answer, again.
    return prior.result;
  end if;
  begin
    result := atum_private.purchase_catalog_for_agent(target_user_id,target_offer_id,
      target_offer_version,target_idempotency_key,target_assistant_id);
  exception when others then
    -- Only refusals made before any write whose cause can change in the buyer's favour
    -- while the key is still held: the spending switch (55000, 0121; not 0130's 22023
    -- one-time checkout of an agent, which is the offer's own), the balance, the listing,
    -- and the target agent (denied: missing, foreign, or not yet registered). Everything
    -- else keeps raising and rolls the request back.
    if not ((sqlstate = '55000' and sqlerrm = 'feature_unavailable')
        or (sqlstate = '22023' and sqlerrm in ('insufficient_protons','offer_unavailable'))
        or (sqlstate = '42501' and sqlerrm = 'denied')) then
      raise;
    end if;
    result := jsonb_build_object('outcome','refused','reason',sqlerrm);
  end;
  insert into atum_private.catalog_purchase_requests(user_id,idempotency_key,offer_id,offer_version,assistant_id,result)
    values(target_user_id,target_idempotency_key,target_offer_id,target_offer_version,target_assistant_id,result);
  return result;
end;
$$;
-- create or replace keeps 0129's grants (service_role only); restated for the record.
revoke all on function atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid) from public,anon,authenticated;
grant execute on function atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid) to service_role;
