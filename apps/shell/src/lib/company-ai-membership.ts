// See company-ai-identity.ts: this must be the branch-local frozen build, not
// the older shared-deps package exposed to the rest of the Shell checkout.
import {
  CompanyAIChannelMembersSchema,
  CompanyAIMembershipPlanSchema,
  CompanyAIMembershipReconciledRequestSchema,
  CompanyAIMembershipReconciledResponseSchema,
  CompanyAIMembershipWorkPageSchema,
} from "@atum/protocol/company-ai";

import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIFailure,
  companyAIReply,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
const LEASE = /^[A-Za-z0-9_-]{32,512}$/u;
const CURSOR = /^[A-Za-z0-9_-]{1,512}$/u;

type ObjectValue = Record<string, unknown>;
const object = (value: unknown): value is ObjectValue =>
  value !== null && typeof value === "object" && !Array.isArray(value);

export interface CompanyAIMembershipControllerHandler {
  (request: Request, path: readonly string[]): Promise<Response>;
}

/** Service roster authority and observed reconciliation for the assigned room manager. */
export function companyAIMembershipController(rpc: CompanyAIRpc, enabled: () => boolean): CompanyAIMembershipControllerHandler {
  return async (request, path) => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      const { controller, digest } = companyAIControllerCredentials(request);
      if (["x-atum-company", "x-atum-owner", "x-atum-agent"].some(header => request.headers.has(header))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const url = new URL(request.url);
      if (request.method === "GET" && path.length === 1 && path[0] === "membership-work") {
        if ([...url.searchParams.keys()].some(key => key !== "cursor") || url.searchParams.getAll("cursor").length > 1) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const cursor = url.searchParams.get("cursor");
        if (cursor !== null && !CURSOR.test(cursor)) throw new CompanyAIHandlerError(400, "invalid");
        const result = CompanyAIMembershipWorkPageSchema.safeParse(await rpc("company_ai_membership_work", {
          p_controller: controller,
          p_credential_digest: digest,
          p_cursor: cursor,
        }));
        if (!result.success) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(result.data);
      }
      if (request.method === "GET" && path.length === 1
        && (path[0] === "channel-members" || path[0] === "membership-plan")) {
        if ([...url.searchParams.keys()].sort().join(",") !== "channelId,companyId"
          || url.searchParams.getAll("companyId").length !== 1
          || url.searchParams.getAll("channelId").length !== 1) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const companyId = url.searchParams.get("companyId")!;
        const channelId = url.searchParams.get("channelId")!;
        if (!UUID.test(companyId) || !UUID.test(channelId)) throw new CompanyAIHandlerError(400, "invalid");
        const scope = { p_controller: controller, p_credential_digest: digest,
          p_company: companyId, p_channel: channelId };
        let result;
        if (path[0] === "membership-plan") {
          const holder = request.headers.get("x-atum-room-manager-holder");
          const lease = request.headers.get("x-atum-room-manager-lease");
          const epoch = request.headers.get("x-atum-room-manager-epoch");
          if (!holder || !UUID.test(holder) || !lease || !LEASE.test(lease)
            || !epoch || !/^[1-9][0-9]*$/u.test(epoch) || !Number.isSafeInteger(Number(epoch))) {
            throw new CompanyAIHandlerError(403, "denied");
          }
          result = CompanyAIMembershipPlanSchema.safeParse(await rpc("company_ai_membership_plan", {
            ...scope, p_holder: holder, p_lease_token: lease, p_assignment_epoch: Number(epoch),
          }));
          if (result.success && result.data.managerAssignmentEpoch !== Number(epoch)) {
            throw new CompanyAIHandlerError(503, "unavailable");
          }
        } else {
          result = CompanyAIChannelMembersSchema.safeParse(await rpc("company_ai_channel_members", scope));
        }
        if (!result.success || result.data.companyId !== companyId || result.data.channelId !== channelId) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply(result.data);
      }
      if (request.method !== "POST" || path.length !== 1 || path[0] !== "membership" || url.search) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const input = CompanyAIMembershipReconciledRequestSchema.safeParse(await companyAIBody(request, 65_536));
      if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
      const raw = await rpc("company_ai_membership_reconciled", {
        p_controller: controller,
        p_credential_digest: digest,
        p_input: input.data,
      });
      if (object(raw) && Object.keys(raw).length === 1 && raw._error === "update_required") {
        throw new CompanyAIHandlerError(426, "update_required");
      }
      const result = CompanyAIMembershipReconciledResponseSchema.safeParse(raw);
      if (!result.success || result.data.companyId !== input.data.companyId
        || result.data.channelId !== input.data.channelId
        || result.data.combinedScopeDigest !== input.data.combinedScopeDigest) {
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      return companyAIReply(result.data);
    } catch (error) {
      return companyAIFailure(error);
    }
  };
}
