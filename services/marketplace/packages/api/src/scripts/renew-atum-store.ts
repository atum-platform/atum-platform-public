import type { ExecArgs } from "@medusajs/framework/types";
import {
  ATUM_STORE_MODULE,
  AtumStoreService,
} from "../modules/atum-store/service";

/** Run by the Marketplace scheduler once per hour; receipts make retries harmless. */
export default async function renewAtumStore({ container }: ExecArgs) {
  await (container.resolve(ATUM_STORE_MODULE) as AtumStoreService)
    .forRequest(container)
    .processDueRenewals();
}
