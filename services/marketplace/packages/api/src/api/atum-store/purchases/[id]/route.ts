import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, publicValue, sendError, service } from "../../_shared";
export async function GET(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    const found = await service(req).findPurchase(
      owner.principal,
      req.params.id,
    );
    if (!found) return res.status(404).json({ message: "not_found" });
    res.json(publicValue(found));
  } catch (error) {
    sendError(res, error);
  }
}
