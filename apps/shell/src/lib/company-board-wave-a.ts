import { z } from "zod";
import { fleetFailure } from "./company-bot-fleet";
import {
  REFUSED_BOUNDARY_HEADERS,
  UUID_LOWER_RE,
  bearerToken,
  findForbiddenHeader,
  isMissingAdmittedRpcError,
} from "./http-guards";
import {
  boundedJson, introspectedRequestIdentity, MatrixAuthorityError, nativeDomainAdmission,
  type MasAuthority, type Rpc,
} from "./matrix-authority";

const uuid = z.string().regex(UUID_LOWER_RE);
const shortKey = z.string().regex(/^[A-Z0-9]{2,6}-[1-9][0-9]{0,18}$/u);
const revision = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const priority = z.enum(["none", "low", "medium", "high", "urgent"]);
const sort = z.enum(["rank", "due", "priority", "updated"]);
const group = z.enum(["state_group", "priority"]);
const lens = z.enum(["board", "needs_me", "running", "waiting", "triage"]);
const kind = z.enum(["workspace_tools", "shared_publish", "spend_override", "external_send"]);
const category = z.string().regex(/^[a-z][a-z0-9_-]{0,47}$/u);
const path = z.string().min(9).max(768);
const payload = z.looseObject({ agentId: uuid, category });
const filters = z.strictObject({
  priority: priority.optional(),
  channelId: uuid.optional(),
  projectId: uuid.optional(),
  executorBot: uuid.optional(),
  label: z.string().min(1).max(32).optional(),
});
const view = z.strictObject({
  layout: z.enum(["board", "list"]), group_by: group, sort, filters,
  display_properties: z.array(z.enum(["short_key", "status", "priority", "owners", "due", "labels", "executor", "ball"])).max(8),
});
const patch = z.strictObject({
  status: z.enum(["cancelled", "to_do"]).optional(),
  priority: priority.optional(),
  labels: z.array(z.string().min(1).max(32)).max(10).optional(),
  sortRank: z.string().regex(/^[0-9A-Za-z]{1,64}$/u).optional(),
  snoozedUntil: z.iso.datetime().nullable().optional(),
  duplicateOfCard: uuid.nullable().optional(),
  parentCard: uuid.nullable().optional(),
  executorBot: uuid.nullable().optional(),
  acceptanceCriteria: z.string().min(1).max(4000).nullable().optional(),
  spendCeilingMicroUsd: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER).nullable().optional(),
  executionCategory: category.nullable().optional(),
  requiresApproval: z.boolean().optional(),
}).refine(value => Object.keys(value).length > 0);
const card = { cardId: uuid, expectedRevision: revision };
const commands = z.discriminatedUnion("operation", [
  z.strictObject({ operation: z.literal("list"), lens: lens.optional(), sort: sort.optional(),
    groupBy: group.optional(), limit: z.number().int().min(1).max(100).optional(),
    filters: filters.optional(), cursors: z.record(z.string().max(16), z.string().max(103)).optional() }),
  z.strictObject({ operation: z.literal("card"), cardId: uuid }),
  z.strictObject({ operation: z.literal("key"), shortKey }),
  z.strictObject({ operation: z.literal("backlinks"), docPath: path }),
  z.strictObject({ operation: z.literal("patch"), ...card, patch }),
  z.strictObject({ operation: z.enum(["block", "unblock"]), ...card, targetCard: uuid }),
  z.strictObject({ operation: z.enum(["link_doc", "unlink_doc"]), ...card, docPath: path,
    linkKind: z.enum(["source", "artifact", "reference"]) }),
  z.strictObject({ operation: z.literal("request"), ...card, kind, payload,
    requestedBot: uuid.optional(), summary: z.string().trim().min(1).max(400) }),
  z.strictObject({ operation: z.enum(["approve", "reject"]), cardId: uuid, id: uuid }),
  z.strictObject({ operation: z.literal("execution_options"), cardId: uuid }),
  z.strictObject({ operation: z.literal("assign"), cardId: uuid, dispatchId: uuid,
    cardRevision: revision, agentId: uuid, category,
    action: z.strictObject({ approvalId: uuid, approvalKind: kind, actionPayload: payload }).optional() }),
  z.strictObject({ operation: z.literal("views") }),
  z.strictObject({ operation: z.literal("create_view"), scope: z.enum(["personal", "channel", "company"]),
    channelId: uuid.optional(), name: z.string().trim().min(1).max(100), definition: view }),
  z.strictObject({ operation: z.literal("update_view"), id: uuid, expectedRevision: revision,
    name: z.string().trim().min(1).max(100), definition: view }),
  z.strictObject({ operation: z.literal("delete_view"), id: uuid, expectedRevision: revision }),
]);

const reads = new Set(["list", "card", "key", "backlinks"]);
const approvals = new Set(["request", "approve", "reject"]);
const views: Record<string, string> = {
  views: "list", create_view: "create", update_view: "update", delete_view: "delete",
};
const responseField: Record<string, string> = {
  list: "groups", key: "card", backlinks: "cards",
  request: "state", approve: "state", reject: "state", assign: "dispatchId", execution_options: "agentIds",
  views: "views", create_view: "view", update_view: "view", delete_view: "deleted",
};
const listFields = new Set(["groups", "cards", "views", "agentIds"]);

export function companyBoardWaveA(
  config: Parameters<typeof nativeDomainAdmission>[0], mas: Pick<MasAuthority, "introspect">,
  rpc: Rpc, enabled: () => boolean, executionEnabled: () => boolean,
) {
  const native = nativeDomainAdmission(config);
  return async (request: Request, companyId: string): Promise<Response> => {
    try {
      if (!enabled()) return fleetFailure(404);
      if (findForbiddenHeader(request.headers, REFUSED_BOUNDARY_HEADERS))
        return fleetFailure(403);
      const token = bearerToken(request);
      if (!token) return fleetFailure(401);
      if (!uuid.safeParse(companyId).success) return fleetFailure(404);
      if (request.method !== "POST" || new URL(request.url).search) return fleetFailure(400);
      const identity = introspectedRequestIdentity(await mas.introspect(token), native, token,
        request.headers.get("x-atum-matrix-authorization"));
      const parsed = commands.safeParse(await boundedJson(request, 24000));
      if (!parsed.success) return fleetFailure(400);
      const { operation, ...input } = parsed.data;
      const execution = operation === "assign" || operation === "execution_options";
      if (execution && !executionEnabled()) return fleetFailure(503);
      const domainArgs: Record<string, unknown> = { p_company: companyId };
      let method: string;
      if (reads.has(operation)) {
        method = "read";
        domainArgs.p_input = input;
      } else if (Object.hasOwn(views, operation)) {
        method = "views";
        domainArgs.p_input = { ...input, operation: views[operation] };
      } else {
        method = approvals.has(operation) ? "approval" : execution ? "dispatch" : "card";
        const { cardId, ...fields } = input as { cardId: string } & Record<string, unknown>;
        domainArgs.p_card = cardId;
        domainArgs.p_input = { ...fields, operation };
      }
      let result: any;
      try {
        result = await rpc("company_board_wave_a_admitted", {
          p_issuer: identity.issuer,
          p_subject: identity.subject,
          p_method: method,
          ...domainArgs,
        });
      } catch (error) {
        if (!isMissingAdmittedRpcError("company_board_wave_a_admitted", error)) throw error;
        const actor = await rpc("matrix_resolve_principal", { p_issuer: identity.issuer, p_subject: identity.subject });
        if (!uuid.safeParse(actor?.principal).success) return fleetFailure(503);
        result = await rpc(`company_board_wave_a_${method}`, { p_actor: actor.principal, ...domainArgs });
      }
      const field = responseField[operation] ?? "card";
      if (!result || typeof result !== "object" || Array.isArray(result) || "error" in result
        || result[field] == null || (listFields.has(field) && !Array.isArray(result[field]))) return fleetFailure(503);
      return Response.json(result, { status: result.state === "expired" ? 409 : 200,
        headers: { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" } });
    } catch (error) {
      return error instanceof MatrixAuthorityError ? fleetFailure(error.status, error.retryAfterSeconds) : fleetFailure(503);
    }
  };
}
