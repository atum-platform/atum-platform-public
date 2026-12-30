import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, sendError, service } from "../_shared";

/** Internal service read only: identity/assistant come from the HMAC, never parameters. */
export async function GET(
  req: MedusaRequest,
  res: MedusaResponse<{ hasPaidContent: boolean } | { message: string }>,
) {
  try {
    const identity = principal(req);
    if (Object.keys(req.query ?? {}).length)
      return res.status(400).json({ message: "invalid_request" });
    res.json(await service(req).paidContent(identity));
  } catch (error) {
    sendError(res, error);
  }
}
