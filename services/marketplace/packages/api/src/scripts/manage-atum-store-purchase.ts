import type { ExecArgs } from "@medusajs/framework/types";
import {
  ATUM_STORE_MODULE,
  AtumStoreService,
} from "../modules/atum-store/service";
export default async function manage({ container }: ExecArgs) {
  const key = process.env.ATUM_STORE_OPERATOR_KEY,
    id = process.env.ATUM_STORE_PURCHASE_ID,
    action = process.env.ATUM_STORE_PURCHASE_ACTION;
  if (
    !key ||
    Buffer.byteLength(key) < 32 ||
    !id ||
    !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(id) ||
    !["trace", "reverse"].includes(action ?? "")
  )
    throw new Error(
      "operator capability, purchase UUID, and trace/reverse action required",
    );
  const service = (
    container.resolve(ATUM_STORE_MODULE) as AtumStoreService
  ).forRequest(container);
  const result =
    action === "reverse"
      ? await service.reversePurchase(
          id,
          process.env.ATUM_STORE_REVERSAL_REASON ?? "",
          process.env.ATUM_STORE_OPERATOR_ACTOR ?? "",
        )
      : await service.tracePurchase(id);
  if (!result) throw new Error("purchase not found");
  console.log(
    JSON.stringify(
      {
        id: result.id,
        principal: result.principal,
        itemId: result.item_id,
        offerId: result.offer_id,
        offerVersion: result.offer_version,
        idempotencyKey: result.idempotency_key,
        state: result.state,
        amountMicroProtons: result.amount_micro_protons,
        customerId: result.medusa_customer_id,
        orderId: result.medusa_order_id,
        holdId: result.ledger_hold_id,
        settlementId: result.ledger_settlement_id,
        reversalReason: result.reversal_reason,
        reversalActor: result.reversal_actor,
        entitlements: result.entitlements,
        renewals: result.renewals,
      },
      null,
      2,
    ),
  );
}
