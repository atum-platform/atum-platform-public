import { defineMiddlewares } from "@medusajs/framework/http";
import type { MedusaNextFunction, MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { MEDUSA_CHECKOUT_CLOSED } from "../modules/proton-payment/service";
import { PROTON_PROVIDER_ID } from "../subscribers/proton-settle-order-group";

/**
 * Medusa's own cart checkout cannot spend Protons (MEDUSA_CHECKOUT_CLOSED): Atum Store
 * purchases go through /atum-store/purchases, which checks delivery and grants the
 * entitlement. The provider refuses too; this answers the HTTP caller plainly before
 * any customer lookup.
 */
export function refuseMedusaProtonCheckout(req: MedusaRequest, res: MedusaResponse, next: MedusaNextFunction) {
  const body = (req.body ?? {}) as Record<string, any>;
  if (body.provider_id === PROTON_PROVIDER_ID) return res.status(403).json({ message: MEDUSA_CHECKOUT_CLOSED });
  next();
}

/**
 * Only server-side code links a customer to an Atum principal. Medusa 2.22.7's store
 * customer routes accept arbitrary metadata (StoreCreateCustomer, StoreUpdateCustomer),
 * so without this a customer could point their record at someone else's Protons.
 */
export function refuseClientAtumMetadata(req: MedusaRequest, res: MedusaResponse, next: MedusaNextFunction) {
  const metadata = ((req.body ?? {}) as Record<string, any>).metadata;
  if (metadata && typeof metadata === "object" && Object.keys(metadata).some((key) => key.toLowerCase().startsWith("atum_"))) {
    return res.status(400).json({ message: "atum_reserved_metadata" });
  }
  next();
}

export default defineMiddlewares({
  routes: [
    // HMAC assertions bind the original bytes, never a JSON reserialization.
    {
      matcher: "/atum-store/*",
      bodyParser: { preserveRawBody: true, sizeLimit: "32kb" },
    },
    { matcher: "/store/customers", method: "POST", middlewares: [refuseClientAtumMetadata] },
    { matcher: "/store/customers/me", method: "POST", middlewares: [refuseClientAtumMetadata] },
    {
      matcher: "/store/payment-collections/:id/payment-sessions",
      method: "POST",
      middlewares: [refuseMedusaProtonCheckout],
    },
  ],
});
