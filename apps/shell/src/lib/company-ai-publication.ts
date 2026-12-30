import {
  CompanyAIPublishCheckRequestSchema,
  CompanyAIPublishCheckResponseSchema,
} from "@atum/protocol/company-ai";
import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIReply,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";
import { companyAIExecutionFailure } from "./company-ai-execution.ts";

export interface CompanyAIPublicationControllerHandler {
  (request: Request, path: readonly string[]): Promise<Response>;
}

/**
 * Final relay gate. The body cannot nominate a room; SQL returns the one exact
 * current destination or a body-free terminal no-retry verdict.
 */
export function companyAIPublicationController(
  rpc: CompanyAIRpc,
  enabled: () => boolean,
): CompanyAIPublicationControllerHandler {
  return async (request, path) => {
    try {
      if (!enabled()) throw { _error: "unavailable" };
      const { controller, digest } = companyAIControllerCredentials(request);
      if (request.method !== "POST" || new URL(request.url).search
        || path.length !== 1 || path[0] !== "publish-check"
        || ["x-atum-company", "x-atum-channel", "x-atum-room", "x-atum-thread"]
          .some(header => request.headers.has(header))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const input = CompanyAIPublishCheckRequestSchema.safeParse(await companyAIBody(request));
      if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
      const raw = await rpc("company_ai_publish_check", {
        p_controller: controller, p_credential_digest: digest,
        p_task: input.data.taskId,
        p_outbox: input.data.outboxId,
        p_scope_digest: input.data.scopeDigest,
        p_correction_revision: input.data.correctionRevision,
      });
      const result = CompanyAIPublishCheckResponseSchema.safeParse(raw);
      if (!result.success || result.data.taskId !== input.data.taskId
        || result.data.outboxId !== input.data.outboxId) {
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      return companyAIReply(result.data);
    } catch (error) {
      return companyAIExecutionFailure(error);
    }
  };
}
