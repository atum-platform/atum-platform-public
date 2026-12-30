import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, publicValue, sendError, service } from "../../../_shared";
export async function POST(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    res.json(
      publicValue(await service(req).cancel(owner.principal, req.params.id)),
    );
  } catch (error) {
    sendError(res, error);
  }
}
