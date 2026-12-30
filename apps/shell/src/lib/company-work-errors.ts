import {
  COMPANY_WORK_REFUSAL_STATUS,
  CompanyWorkPersonalFloorRefusalResponseSchema,
  CompanyWorkPlatformErrorResponseSchema,
  type CompanyWorkRefusalCode,
} from "@atum/protocol";
import { NO_STORE_REFERRER_HEADERS } from "./http-guards.ts";

export const RESPONSE_HEADERS = NO_STORE_REFERRER_HEADERS;

export class CompanyWorkOperationError extends Error {
  readonly code: CompanyWorkRefusalCode;
  readonly status: number;
  readonly retryAfterSeconds: number | undefined;
  readonly minimumAcceptanceEpoch: number | undefined;

  constructor(
    code: CompanyWorkRefusalCode,
    options?: { retryAfterSeconds?: number | undefined; minimumAcceptanceEpoch?: number | undefined },
  ) {
    super(code);
    this.code = code;
    this.status = COMPANY_WORK_REFUSAL_STATUS[code];
    this.retryAfterSeconds = options?.retryAfterSeconds;
    this.minimumAcceptanceEpoch = options?.minimumAcceptanceEpoch;
  }
}

export function isCompanyWorkRefusalCode(code: unknown): code is CompanyWorkRefusalCode {
  return typeof code === "string" && Object.hasOwn(COMPANY_WORK_REFUSAL_STATUS, code);
}

export function companyWorkErrorResponse(
  code: CompanyWorkRefusalCode,
  options?: { retryAfterSeconds?: number | undefined; minimumAcceptanceEpoch?: number | undefined },
): Response {
  const status = COMPANY_WORK_REFUSAL_STATUS[code];
  const headers =
    options?.retryAfterSeconds === undefined
      ? RESPONSE_HEADERS
      : { ...RESPONSE_HEADERS, "Retry-After": String(options.retryAfterSeconds) };
  if (code === "fresh_acceptance_required") {
    const body = CompanyWorkPersonalFloorRefusalResponseSchema.parse({
      error: "fresh_acceptance_required",
      details: {
        reason: "fresh_acceptance_required",
        minimumAcceptanceEpoch: options?.minimumAcceptanceEpoch,
      },
    });
    return Response.json(body, { status, headers });
  }
  const body = CompanyWorkPlatformErrorResponseSchema.parse({ error: code });
  return Response.json(body, { status, headers });
}
