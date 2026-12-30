import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, publicValue, sendError, service } from "../../../_shared";
export async function GET(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    if (!/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(req.params.key))
      return res.status(400).json({ message: "invalid_request" });
    res.json(publicValue(await service(req).purchaseByKey(owner.principal, req.params.key)));
  } catch (error) { sendError(res, error); }
}
