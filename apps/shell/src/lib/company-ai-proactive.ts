import {
  CompanyAIProactiveClaimResponseSchema,
  CompanyAIProactiveRequestSchema,
  CompanyAIProactiveSettleResponseSchema,
  CompanyAIProactiveVerifiedEventSchema,
} from "@atum/protocol/company-ai";
import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIReply,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";
import {
  companyAIExecutionFailure,
  type CompanyAIVerifiedEventReader,
} from "./company-ai-execution.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;

export interface CompanyAIProactiveControllerHandler {
  (request: Request, path: readonly string[]): Promise<Response>;
}

/**
 * First proactive Company AI mode. Claim returns one server-authorized channel
 * and fixed read bounds; settle either advances its watermark or queues one
 * unmentioned, authoritatively re-fetched event through the existing Company
 * AI run/funding/publication path.
 */
export function companyAIProactiveController(
  rpc: CompanyAIRpc,
  events: CompanyAIVerifiedEventReader,
  enabled: () => boolean,
): CompanyAIProactiveControllerHandler {
  return async (request, path) => {
    try {
      if (!enabled()) throw { _error: "unavailable" };
      const { controller, digest } = companyAIControllerCredentials(request);
      if (request.method !== "POST" || new URL(request.url).search || path.length !== 2
        || !UUID.test(path[0] ?? "") || path[1] !== "proactive"
        || ["x-atum-company", "x-atum-channel", "x-atum-room", "x-atum-event"]
          .some(header => request.headers.has(header))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const input = CompanyAIProactiveRequestSchema.safeParse(await companyAIBody(request));
      if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
      let verified: unknown = null;
      if (input.data.operation === "settle" && input.data.disposition === "offer") {
        verified = CompanyAIProactiveVerifiedEventSchema.parse(await events.readCompanyAIEvent({
          executorId: path[0]!, roomId: input.data.roomId, eventId: input.data.offer!.eventId,
          controller, credentialDigest: digest, mode: "proactive",
        }));
      }
      const raw = await rpc("company_ai_proactive", {
        p_controller: controller,
        p_credential_digest: digest,
        p_executor: path[0]!,
        p_input: input.data,
        p_verified_event: verified,
      });
      const parsed = input.data.operation === "claim"
        ? CompanyAIProactiveClaimResponseSchema.safeParse(raw)
        : CompanyAIProactiveSettleResponseSchema.safeParse(raw);
      if (!parsed.success) throw new CompanyAIHandlerError(503, "unavailable");
      return companyAIReply(parsed.data);
    } catch (error) {
      return companyAIExecutionFailure(error);
    }
  };
}
