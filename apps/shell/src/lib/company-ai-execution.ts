import { companyAgentNativeController } from "./company-agent-native.ts";
import {
  CompanyAIAgentRequestSchema,
  CompanyAIAgentResponseSchema,
  CompanyAIIntakeRequestSchema,
  CompanyAIIntakeResponseSchema,
  CompanyAIInvocationRequestSchema,
  CompanyAIInvocationResponseSchema,
  CompanyAITaskStopRequestSchema,
  CompanyAITaskStopResponseSchema,
  CompanyAIVerifiedEventSchema,
} from "@atum/protocol/company-ai";
import {
  CompanyFundingCheckRequestV2Schema,
  CompanyFundingCheckResponseV2Schema,
  CompanyFundingErrorSchema,
  CompanyFundingReservationV2Schema,
  CompanyFundingReserveRequestV2Schema,
  CompanyFundingSettleRequestV2Schema,
  CompanyFundingSettlementV2Schema,
} from "@atum/protocol/company-funding";
import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIReply,
  type CompanyAIDomainIdentity,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
type ObjectValue = Record<string, unknown>;
const object = (value: unknown): value is ObjectValue =>
  value !== null && typeof value === "object" && !Array.isArray(value);

type ExecutionCode =
  | "invalid"
  | "denied"
  | "not_found"
  | "conflict"
  | "unavailable"
  | "budget_exhausted"
  | "ai_disabled"
  | "source_stale"
  | "stopped";

const statusFor = (code: ExecutionCode): number => ({
  invalid: 400,
  denied: 403,
  not_found: 404,
  conflict: 409,
  unavailable: 503,
  budget_exhausted: 402,
  ai_disabled: 403,
  source_stale: 409,
  stopped: 409,
})[code];

function errorCode(value: unknown): ExecutionCode | null {
  if (!object(value)) return null;
  const candidate = typeof value._error === "string"
    ? value._error
    : object(value.error) && typeof value.error.code === "string"
      ? value.error.code
      : null;
  return candidate !== null && [
    "invalid", "denied", "not_found", "conflict", "unavailable",
    "budget_exhausted", "ai_disabled", "source_stale", "stopped",
  ].includes(candidate) ? candidate as ExecutionCode : null;
}

export function companyAIExecutionFailure(error: unknown, schemaVersion = 1): Response {
  if (error instanceof CompanyAIHandlerError) {
    return companyAIReply({ schemaVersion, error: { code: error.code } }, error.status);
  }
  const code = errorCode(error) ?? "unavailable";
  return companyAIReply({ schemaVersion, error: { code } }, statusFor(code));
}

export interface CompanyAIVerifiedEventReader {
  readCompanyAIEvent(input: Readonly<{
    executorId: string;
    roomId: string;
    eventId: string;
    controller: string;
    credentialDigest: string;
    mode?: "mention" | "proactive";
  }>): Promise<unknown>;
}

export interface CompanyAIExecutionControllerHandler {
  (request: Request, path: readonly string[]): Promise<Response>;
}

/**
 * Intake and canonical agent/invocation operations. The adapter re-fetches the
 * Matrix event; verified facts are never accepted from the request body.
 */
export function companyAIExecutionController(
  rpc: CompanyAIRpc,
  events: CompanyAIVerifiedEventReader,
  enabled: () => boolean,
): CompanyAIExecutionControllerHandler {
  return async (request, path) => {
    try {
      if (!enabled()) throw { _error: "unavailable" };
      const { controller, digest } = companyAIControllerCredentials(request);
      if (request.method !== "POST" || new URL(request.url).search
        || ["x-atum-company", "x-atum-owner", "x-atum-agent", "x-atum-room"]
          .some(header => request.headers.has(header))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      if (path.length === 3 && path[0] === "executors" && ["native", "home", "recovery", "presentation-cleanup"].includes(path[2] ?? "")) {
        return companyAgentNativeController(rpc, enabled)(request, path);
      }
      if (path.length === 1 && path[0] === "intake") {
        const input = CompanyAIIntakeRequestSchema.safeParse(await companyAIBody(request));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        const verified = CompanyAIVerifiedEventSchema.safeParse(
          await events.readCompanyAIEvent({
            executorId: input.data.executorId,
            roomId: input.data.roomId,
            eventId: input.data.eventId,
            controller,
            credentialDigest: digest,
          }),
        );
        if (!verified.success
          || verified.data.roomId !== input.data.roomId
          || verified.data.eventId !== input.data.eventId) {
          console.warn(JSON.stringify({ event: "company_ai_intake_refused", stage: "verified_schema",
            issues: verified.success ? ["room_or_event_mismatch"]
              : verified.error.issues.slice(0, 5).map(issue => `${issue.path.join(".")}:${issue.code}`) }));
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        const raw = await rpc("company_ai_intake", {
          p_controller: controller,
          p_credential_digest: digest,
          p_input: input.data,
          p_verified_event: verified.data,
        });
        const code = errorCode(raw);
        if (code) {
          console.warn(JSON.stringify({ event: "company_ai_intake_refused", stage: "intake_rpc", reason: code }));
          throw { _error: code };
        }
        const result = CompanyAIIntakeResponseSchema.safeParse(raw);
        if (!result.success) {
          console.warn(JSON.stringify({ event: "company_ai_intake_refused", stage: "intake_response",
            issues: result.error.issues.slice(0, 5).map(issue => `${issue.path.join(".")}:${issue.code}`) }));
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply(result.data);
      }
      if (path.length !== 2 || !UUID.test(path[0] ?? "")
        || !["agent", "invocations"].includes(path[1] ?? "")) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const executorId = path[0]!;
      if (path[1] === "agent") {
        const input = CompanyAIAgentRequestSchema.safeParse(await companyAIBody(request, 16_790_000));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        const raw = await rpc("company_ai_agent", {
          p_controller: controller,
          p_credential_digest: digest,
          p_executor: executorId,
          p_input: input.data,
        });
        const code = errorCode(raw);
        if (code) throw { _error: code };
        const result = CompanyAIAgentResponseSchema.safeParse(raw);
        if (!result.success) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(result.data);
      }
      const input = CompanyAIInvocationRequestSchema.safeParse(await companyAIBody(request));
      if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
      const raw = await rpc("company_ai_invocation", {
        p_controller: controller,
        p_credential_digest: digest,
        p_executor: executorId,
        p_input: input.data,
      });
      const code = errorCode(raw);
      if (code) throw { _error: code };
      const result = CompanyAIInvocationResponseSchema.safeParse(raw);
      if (!result.success) throw new CompanyAIHandlerError(503, "unavailable");
      return companyAIReply(result.data);
    } catch (error) {
      if (path.length === 1 && path[0] === "intake" && !(error instanceof CompanyAIHandlerError)) {
        console.warn(JSON.stringify({ event: "company_ai_intake_refused", stage: "handler",
          reason: errorCode(error) ?? (error instanceof Error ? error.name : typeof error) }));
      }
      return companyAIExecutionFailure(error);
    }
  };
}

export interface CompanyAIStopNativeHandler {
  (actor: CompanyAIDomainIdentity, request: Request, companyId: string, taskId: string): Promise<Response>;
}

/** Native Stop boundary; actor and company come from MAS/path authority. */
export function companyAIStopNative(
  rpc: CompanyAIRpc,
  enabled: () => boolean,
): CompanyAIStopNativeHandler {
  return async (actor, request, companyId, taskId) => {
    try {
      if (!enabled()) throw { _error: "unavailable" };
      if (request.method !== "POST" || new URL(request.url).search
        || !UUID.test(companyId) || !UUID.test(taskId)) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const input = CompanyAITaskStopRequestSchema.safeParse(await companyAIBody(request));
      if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
      const raw = await rpc("company_ai_stop", {
        p_actor: actor.principal,
        p_company: companyId,
        p_task: taskId,
        p_input: input.data,
      });
      const code = errorCode(raw);
      if (code) throw { _error: code };
      const result = CompanyAITaskStopResponseSchema.safeParse(raw);
      if (!result.success || result.data.taskId !== taskId) {
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      return companyAIReply(result.data);
    } catch (error) {
      return companyAIExecutionFailure(error);
    }
  };
}

export interface CompanyAIFundingExecutionControllerHandler {
  (request: Request, path: readonly string[]): Promise<Response>;
}

/** Company-channel reserve/check/settle; payer and scope are SQL-derived. */
export function companyAIFundingExecutionController(
  rpc: CompanyAIRpc,
  enabled: () => boolean,
): CompanyAIFundingExecutionControllerHandler {
  return async (request, path) => {
    try {
      if (!enabled()) throw { _error: "unavailable" };
      const { controller, digest } = companyAIControllerCredentials(request);
      if (request.method !== "POST" || new URL(request.url).search
        || path.length !== 2 || path[0] !== "funding"
        || !["reserve", "check", "settle"].includes(path[1] ?? "")
        || ["x-atum-company", "x-atum-owner", "x-atum-payer", "x-atum-requester"]
          .some(header => request.headers.has(header))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      let raw: unknown;
      if (path[1] === "reserve") {
        const input = CompanyFundingReserveRequestV2Schema.safeParse(await companyAIBody(request));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_funding_reserve_v2", {
          p_controller: controller, p_credential_digest: digest,
          p_task: input.data.taskId,
          p_model_ceiling: input.data.modelCeilingMicroProtons,
          p_compute_seconds: input.data.computeSeconds,
        });
        const code = errorCode(raw);
        if (code) throw { _error: code };
        const result = CompanyFundingReservationV2Schema.safeParse(raw);
        if (!result.success || result.data.scopeKind !== "company_channel"
          || result.data.taskId !== input.data.taskId
          || result.data.modelCeilingMicroProtons !== input.data.modelCeilingMicroProtons
          || result.data.computeSeconds !== input.data.computeSeconds) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply(result.data);
      }
      if (path[1] === "check") {
        const input = CompanyFundingCheckRequestV2Schema.safeParse(await companyAIBody(request));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_funding_check_v2", { p_reservation: input.data.reservationId,
          p_controller: controller, p_credential_digest: digest });
        const parsed = CompanyFundingCheckResponseV2Schema.safeParse(raw);
        if (!parsed.success) throw new CompanyAIHandlerError(503, "unavailable");
        const fundingError = CompanyFundingErrorSchema.safeParse(parsed.data);
        if (fundingError.success) throw { _error: fundingError.data.error.code };
        return companyAIReply(parsed.data);
      }
      const input = CompanyFundingSettleRequestV2Schema.safeParse(await companyAIBody(request));
      if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
      raw = await rpc("company_funding_settle_v2", {
        p_controller: controller, p_credential_digest: digest,
        p_reservation: input.data.reservationId,
        p_receipts: input.data.receipts,
        p_compute_seconds: input.data.computeSeconds,
        p_key: input.data.idempotencyKey,
      });
      const code = errorCode(raw);
      if (code) throw { _error: code };
      const result = CompanyFundingSettlementV2Schema.safeParse(raw);
      if (!result.success || result.data.reservationId !== input.data.reservationId) {
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      return companyAIReply(result.data);
    } catch (error) {
      return companyAIExecutionFailure(error, 2);
    }
  };
}
