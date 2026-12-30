import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, publicValue, sendError, service } from "../_shared";
export async function GET(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    res.json(publicValue(await service(req).entitlements(owner.principal)));
  } catch (error) {
    sendError(res, error);
  }
}
