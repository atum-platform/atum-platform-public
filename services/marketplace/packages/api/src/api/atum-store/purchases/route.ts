import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import {
  principal,
  publicValue,
  purchaseIntent,
  sendError,
  service,
} from "../_shared";
export async function GET(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    res.json(publicValue(await service(req).purchases(owner.principal)));
  } catch (error) {
    sendError(res, error);
  }
}
export async function POST(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    const intent = purchaseIntent(req.body);
    const header = req.headers["idempotency-key"];
    if (header !== intent.idempotencyKey) throw new Error("invalid_request");
    res.json(publicValue(await service(req).purchase(owner, intent)));
  } catch (error: any) {
    if (error?.message === "invalid_request")
      return res.status(400).json({ message: "invalid_request" });
    sendError(res, error);
  }
}
