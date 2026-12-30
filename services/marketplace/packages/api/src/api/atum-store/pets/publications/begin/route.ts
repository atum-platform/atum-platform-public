import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, publicValue, sendError, service } from "../../../_shared";
import { StoreHttpError } from "../../../../../modules/atum-store/service";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const SHA256 = /^[a-f0-9]{64}$/;

function input(body: unknown) {
  const value = body as Record<string, unknown>;
  if (
    !value || typeof value !== "object" || Array.isArray(value) ||
    Object.keys(value).some((key) => !["requestId", "creditEntitlementId", "sha256", "displayName", "description"].includes(key)) ||
    !UUID.test(String(value.requestId)) || !UUID.test(String(value.creditEntitlementId)) ||
    !SHA256.test(String(value.sha256)) ||
    typeof value.displayName !== "string" || !value.displayName.trim() || value.displayName.length > 100 || Buffer.byteLength(value.displayName) > 400 ||
    /[\u0000-\u001f]/u.test(value.displayName) || Buffer.from(value.displayName).toString("utf8") !== value.displayName ||
    typeof value.description !== "string" || value.description.length > 2000 || Buffer.byteLength(value.description) > 8000 || value.description.includes("\0") ||
    Buffer.from(value.description).toString("utf8") !== value.description
  ) throw new StoreHttpError(400, "invalid_request");
  return {
    requestId: String(value.requestId),
    creditEntitlementId: String(value.creditEntitlementId),
    sha256: String(value.sha256),
    displayName: value.displayName,
    description: value.description,
  };
}

export async function POST(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    res.json(publicValue(await service(req).beginPetPublication(owner.principal, input(req.body))));
  } catch (error) {
    sendError(res, error);
  }
}
