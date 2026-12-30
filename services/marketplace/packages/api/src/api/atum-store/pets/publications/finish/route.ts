import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, publicValue, sendError, service } from "../../../_shared";
import { StoreHttpError } from "../../../../../modules/atum-store/service";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

export async function POST(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    const value = req.body as Record<string, unknown>;
    if (
      !value || typeof value !== "object" || Array.isArray(value) ||
      Object.keys(value).length !== 1 || !UUID.test(String(value.requestId))
    ) throw new StoreHttpError(400, "invalid_request");
    res.json(publicValue(await service(req).finishPetPublication(owner.principal, String(value.requestId))));
  } catch (error) {
    sendError(res, error);
  }
}
