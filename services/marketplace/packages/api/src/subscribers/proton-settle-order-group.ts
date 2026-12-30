import type { SubscriberArgs, SubscriberConfig } from "@medusajs/framework"
import { ContainerRegistrationKeys } from "@medusajs/framework/utils"
import { LedgerError, protonLedger } from "../modules/proton-payment/ledger"
import { MEDUSA_CHECKOUT_CLOSED } from "../modules/proton-payment/service"

export const PROTON_PROVIDER_ID = "pp_proton_proton"

/**
 * Medusa's own cart checkout is closed to Protons (MEDUSA_CHECKOUT_CLOSED): the
 * provider refuses to start or authorize a payment, so no new order group can carry
 * a Proton hold. This subscriber never settles. If an order group still arrives with
 * a Proton hold taken before the closure, it releases that hold, so the buyer is
 * never charged for an order the Atum Store did not create and cannot deliver, and
 * logs it for an operator. Atum Store purchases settle in AtumStoreService, keyed
 * `store:<purchase>:settle`, and never pass through here.
 */
export default async function protonSettleOrderGroup({ event: { data }, container }: SubscriberArgs<{ id: string }>) {
  const query = container.resolve(ContainerRegistrationKeys.QUERY)
  const logger = container.resolve(ContainerRegistrationKeys.LOGGER)
  const { data: groups } = await query.graph({
    entity: "order_group",
    fields: [
      "id", "cart.payment_collection.payments.id", "cart.payment_collection.payments.provider_id",
      "cart.payment_collection.payments.data",
    ],
    filters: { id: data.id },
  })
  const group: any = groups[0]
  const payments = (group?.cart?.payment_collection?.payments ?? []).filter((p: any) => p.provider_id === PROTON_PROVIDER_ID)
  for (const payment of payments) {
    const hold = payment.data?.hold
    if (!hold) continue
    try {
      await protonLedger().release(String(hold), `${payment.data.hold_key}:release`)
    } catch (error) {
      const code = error instanceof LedgerError ? error.code : String(error)
      if (code !== "ledger_hold_not_open") {
        logger.error(`proton: ${MEDUSA_CHECKOUT_CLOSED}: order group ${group.id} hold ${hold} not released: ${code}; needs an operator`)
        continue
      }
    }
    logger.error(`proton: ${MEDUSA_CHECKOUT_CLOSED}: order group ${group.id} carried Proton hold ${hold}; released, needs an operator`)
  }
}

export const config: SubscriberConfig = { event: "order_group.created" }
