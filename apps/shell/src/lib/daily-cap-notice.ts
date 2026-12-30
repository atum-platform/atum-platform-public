import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const PROFILE = "atum.daily-cap-notice/1";
const NOTICE_KEY = /^daily-cap-notice:[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}:[0-9]{4}-[0-9]{2}-[0-9]{2}:eighty_percent$/i;
const EVENT = /^\$[!-~]+$/;
const DAY = /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/;

export type MatrixDailyCapNoticeResource = { kind: "agent"; id: string; action: "daily-cap-notice" };

export type MatrixDailyCapNoticeInput =
  | { profile: typeof PROFILE; operation: "claim"; claimToken: string }
  | { profile: typeof PROFILE; operation: "published"; claimToken: string; noticeKey: string; publishedEvent: string };

export type MatrixDailyCapNoticeResult =
  | { profile: typeof PROFILE; state: "none" }
  | { profile: typeof PROFILE; state: "held" }
  | { profile: typeof PROFILE; state: "claim"; noticeKey: string; kind: "eighty_percent"; day: string }
  | { profile: typeof PROFILE; state: "published" };

function exact(value: Record<string, unknown>, keys: readonly string[]): boolean {
  const actual = Object.keys(value);
  return actual.length === keys.length && actual.every(key => keys.includes(key));
}

/** The claim/published body, exactly. The controller form adds its own executor id. */
export function dailyCapNoticeInput(value: unknown, executor: boolean): MatrixDailyCapNoticeInput {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new CloudAuthorityError(400, "invalid");
  const input = value as Record<string, unknown>;
  const required = ["operation", "profile", "claimToken", ...(executor ? ["executorId"] : [])];
  if (typeof input.claimToken !== "string" || !UUID.test(input.claimToken) || input.profile !== PROFILE) {
    throw new CloudAuthorityError(400, "invalid");
  }
  if (executor && (typeof input.executorId !== "string" || !UUID.test(input.executorId))) {
    throw new CloudAuthorityError(400, "invalid");
  }
  if (input.operation === "claim") {
    if (!exact(input, required)) throw new CloudAuthorityError(400, "invalid");
    return input as MatrixDailyCapNoticeInput;
  }
  if (input.operation === "published") {
    if (!exact(input, [...required, "noticeKey", "publishedEvent"])
      || typeof input.noticeKey !== "string" || input.noticeKey.length > 200 || !NOTICE_KEY.test(input.noticeKey)
      || typeof input.publishedEvent !== "string" || input.publishedEvent.length > 1024 || !EVENT.test(input.publishedEvent)) {
      throw new CloudAuthorityError(400, "invalid");
    }
    return input as MatrixDailyCapNoticeInput;
  }
  throw new CloudAuthorityError(400, "invalid");
}

/** The platform's closed answer. It carries no cap, spend, used or remaining figure. */
export function dailyCapNoticeResult(value: unknown): MatrixDailyCapNoticeResult {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new CloudAuthorityError(503, "unavailable");
  const result = value as Record<string, unknown>;
  if (result.profile !== PROFILE) throw new CloudAuthorityError(503, "unavailable");
  if (result.state === "none" || result.state === "held" || result.state === "published") {
    if (!exact(result, ["profile", "state"])) throw new CloudAuthorityError(503, "unavailable");
    return result as MatrixDailyCapNoticeResult;
  }
  if (result.state === "claim") {
    if (!exact(result, ["profile", "state", "noticeKey", "kind", "day"])
      || result.kind !== "eighty_percent"
      || typeof result.noticeKey !== "string" || result.noticeKey.length > 200 || !NOTICE_KEY.test(result.noticeKey)
      || typeof result.day !== "string" || !DAY.test(result.day)) {
      throw new CloudAuthorityError(503, "unavailable");
    }
    return result as MatrixDailyCapNoticeResult;
  }
  throw new CloudAuthorityError(503, "unavailable");
}

/**
 * `POST /api/matrix/v1/agents/{agentPrincipal}/daily-cap-notice` — the MAS owner route a Mac uses.
 * The owner is the bearer's Matrix principal; the path names one of that owner's own agents and the
 * SQL checks it. The response is the platform's claim only: no numbers.
 */
export function matrixDailyCapNotice(
  rpc: Rpc,
  configuration: { open(owner: DomainIdentity): boolean },
) {
  return async (
    owner: DomainIdentity,
    request: Request,
    agentPrincipal: string,
  ): Promise<Response> => {
    try {
      if (!configuration.open(owner)) throw new CloudAuthorityError(503, "unavailable");
      if (request.method !== "POST" || new URL(request.url).search || !UUID.test(agentPrincipal)) {
        throw new CloudAuthorityError(400, "invalid");
      }
      const input = dailyCapNoticeInput(await cloudBody(request, 4096), false);
      const result = await rpc("matrix_model_daily_notice", {
        p_owner: owner.principal,
        p_agent: agentPrincipal.toLowerCase(),
        p_input: input,
      });
      return cloudReply(dailyCapNoticeResult(result));
    } catch (error) {
      return cloudFailure(error);
    }
  };
}
