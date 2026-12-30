import {
  CompanyAIChannelRosterSchema,
  CompanyAIChannelRosterV2Schema,
  CompanyAIContextRequestSchema,
  CompanyAIContextResponseSchema,
} from "@atum/protocol/company-ai";
import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIReply,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";
import { companyAIExecutionFailure } from "./company-ai-execution.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;

export interface CompanyAIContextControllerHandler {
  (request: Request, path: readonly string[]): Promise<Response>;
}

/**
 * Scoped evidence fetch. SQL re-derives requester, channel, source, assignment
 * and lease authority before selecting a single excerpt.
 */
export function companyAIContextController(
  rpc: CompanyAIRpc,
  enabled: () => boolean,
  rosterV2Enabled: () => boolean = () => false,
): CompanyAIContextControllerHandler {
  return async (request, path) => {
    try {
      if (!enabled()) throw { _error: "unavailable" };
      const { controller, digest } = companyAIControllerCredentials(request);
      if (request.method !== "POST" || new URL(request.url).search
        || path.length !== 2 || !UUID.test(path[0] ?? "")
        || !["context", "channel-roster", "channel-roster-v2"].includes(path[1] ?? "")
        || ["x-atum-company", "x-atum-channel", "x-atum-room", "x-atum-source"]
          .some(header => request.headers.has(header))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const input = CompanyAIContextRequestSchema.safeParse(await companyAIBody(request));
      if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
      const target = path[1]!;
      if (target === "channel-roster-v2") {
        if (!rosterV2Enabled()) {
          // Authenticate the controller/executor/lease/task via SQL before revealing
          // feature-flag absence, so invalid or revoked credentials always fail closed (403/409).
          const authCheck = await rpc("company_ai_context", {
            p_controller: controller,
            p_credential_digest: digest,
            p_executor: path[0]!,
            p_input: input.data,
          });
          if (authCheck && typeof authCheck === "object" && "_error" in authCheck) {
            throw authCheck;
          }
          return companyAIReply({ error: "roster_v2_absent" }, 404);
        }
        const raw = await rpc("company_ai_channel_roster_v2", {
          p_controller: controller,
          p_credential_digest: digest,
          p_executor: path[0]!,
          p_input: input.data,
        });
        const result = CompanyAIChannelRosterV2Schema.safeParse(raw);
        if (!result.success) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(result.data);
      }
      const roster = target === "channel-roster";
      const raw = await rpc(roster ? "company_ai_channel_roster_v1" : "company_ai_context", {
        p_controller: controller,
        p_credential_digest: digest,
        p_executor: path[0]!,
        p_input: input.data,
      });
      if (roster) {
        const result = CompanyAIChannelRosterSchema.safeParse(raw);
        if (!result.success) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(result.data);
      }
      const result = CompanyAIContextResponseSchema.safeParse(raw);
      if (!result.success) throw new CompanyAIHandlerError(503, "unavailable");
      if (result.data.evidence.some(item => item.citation.channelId !== result.data.scope.channelId)) {
        throw new CompanyAIHandlerError(403, "denied");
      }
      return companyAIReply(result.data);
    } catch (error) {
      if (
        !(error instanceof CompanyAIHandlerError)
        && error !== null
        && typeof error === "object"
        && !("_error" in error)
        && typeof (error as { status?: unknown }).status === "number"
      ) {
        const status = (error as { status: number }).status;
        if (status === 400) return companyAIExecutionFailure(new CompanyAIHandlerError(400, "invalid"));
        if (status === 401 || status === 403) return companyAIExecutionFailure(new CompanyAIHandlerError(403, "denied"));
        if (status === 404) return companyAIExecutionFailure(new CompanyAIHandlerError(404, "not_found"));
        if (status === 409) return companyAIExecutionFailure(new CompanyAIHandlerError(409, "conflict"));
      }
      return companyAIExecutionFailure(error);
    }
  };
}
