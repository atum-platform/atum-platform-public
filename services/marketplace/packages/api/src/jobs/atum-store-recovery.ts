import type { MedusaContainer } from "@medusajs/framework/types";
import {
  ATUM_STORE_MODULE,
  AtumStoreService,
} from "../modules/atum-store/service";
export default async function recover(container: MedusaContainer) {
  const service = (
    container.resolve(ATUM_STORE_MODULE) as AtumStoreService
  ).forRequest(container);
  await service.recoverOutstanding();
  await service.processDueRenewals();
  await service.syncCompanyHires();
}
export const config = { name: "atum-store-recovery", schedule: "*/5 * * * *" };
