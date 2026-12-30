import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import {
  ATUM_STORE_MODULE,
  AtumStoreService,
  StoreHttpError,
} from "../../modules/atum-store/service";
import { verifyStoreAssertion } from "../../modules/atum-store/service-assertion";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const key = () => process.env.ATUM_STORE_SERVICE_KEY ?? "";
export const rawBody = (req: MedusaRequest) => {
  const raw = (req as any).rawBody;
  if (raw === undefined) {
    if (req.method === "GET") return "";
    throw new StoreHttpError(401, "store_service_denied");
  }
  return Buffer.isBuffer(raw) ? raw.toString("utf8") : String(raw);
};
export function principal(req: MedusaRequest) {
  if (req.headers.authorization || req.headers.cookie || req.headers.origin)
    throw new StoreHttpError(401, "store_service_denied");
  const token = req.headers["x-atum-store-assertion"];
  if (typeof token !== "string")
    throw new StoreHttpError(401, "store_service_denied");
  try {
    return verifyStoreAssertion(
      token,
      { method: req.method, path: req.path, body: rawBody(req) },
      key(),
    );
  } catch {
    throw new StoreHttpError(401, "store_service_denied");
  }
}
export const service = (req: MedusaRequest) =>
  (req.scope.resolve(ATUM_STORE_MODULE) as AtumStoreService).forRequest(
    req.scope,
  );
const number = (value: bigint) => {
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < 0)
    throw new Error("atum_store_public_number_overflow");
  return parsed;
};
export function publicValue(value: any): any {
  if (typeof value === "bigint") return number(value);
  if (Array.isArray(value)) return value.map(publicValue);
  if (value && typeof value === "object")
    return Object.fromEntries(
      Object.entries(value).map(([k, v]) => [k, publicValue(v)]),
    );
  return value;
}
export function sendError<T>(
  res: MedusaResponse<T | { message: string }>,
  error: unknown,
) {
  if (error instanceof StoreHttpError)
    return res.status(error.status).json({ message: error.code });
  return res.status(503).json({ message: "temporarily_unavailable" });
}
export function purchaseIntent(body: unknown) {
  const value = body as Record<string, unknown>;
  if (
    !value ||
    typeof value !== "object" ||
    Array.isArray(value) ||
    Object.keys(value).some(
      (k) =>
        ![
          "offerId",
          "offerVersion",
          "assistantId",
          "idempotencyKey",
          "consentRenewal",
        ].includes(k),
    ) ||
    (value.consentRenewal !== undefined && value.consentRenewal !== true) ||
    !UUID.test(String(value.offerId)) ||
    !UUID.test(String(value.idempotencyKey)) ||
    !Number.isSafeInteger(value.offerVersion) ||
    Number(value.offerVersion) < 1 ||
    (value.assistantId !== undefined && !UUID.test(String(value.assistantId)))
  )
    throw new StoreHttpError(400, "invalid_request");
  return {
    offerId: String(value.offerId),
    offerVersion: Number(value.offerVersion),
    idempotencyKey: String(value.idempotencyKey),
    ...(value.assistantId ? { assistantId: String(value.assistantId) } : {}),
    ...(value.consentRenewal === true ? { consentRenewal: true as const } : {}),
  };
}
