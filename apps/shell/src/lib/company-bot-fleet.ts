import { z } from "zod";
import {
  NO_STORE_HEADERS as headers,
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

type Action = "fleet" | "default" | "bot" | "channels" | "leads";
type Params = { companyId: string; botId?: string; channelId?: string };
const id = z.string().regex(UUID_LOWER_RE);
const revision = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const textField = z.string().trim().min(1).max(120);
const profile = z.strictObject({
  displayName: textField,
  roleTitle: textField,
  avatarMode: z.enum(["company_logo", "custom"]).optional(),
  avatarUrl: z.string().max(2048).regex(/^(?:https|mxc):\/\/\S+$/u).nullable().optional(),
  handle: z.string().regex(/^[a-z][a-z0-9_]{2,27}_bot$/u).nullable().optional(),
  modelAlias: z.literal("openai/gpt-6-luna").optional(),
  soulMd: z.string().refine(value => new TextEncoder().encode(value).length <= 65536).optional(),
  publicBio: z.string().max(4000).nullable().optional(),
});
const create = profile.extend({
  botKind: z.enum(["cos", "specialist", "custom", "front_desk"]),
  audienceTier: z.enum(["owner_admin", "leadership", "members", "external"]),
});
const update = profile.partial().extend({
  expectedRevision: revision,
  state: z.enum(["active", "paused"]).optional(),
}).refine(value => Object.keys(value).length > 1);
const cas = z.strictObject({ expectedRevision: revision });
const admission = cas.extend({ channelId: id });
const lead = cas.extend({ memberId: id });
const noFields = z.strictObject({});

const commands = {
  fleet: { GET: ["company_bot_list", null], POST: ["company_bot_create", create] },
  default: { POST: ["company_bot_ensure_default_cos", noFields] },
  bot: { PATCH: ["company_bot_update", update], DELETE: ["company_bot_retire", cas] },
  channels: { POST: ["company_bot_channel_admit", admission], DELETE: ["company_bot_channel_revoke", admission] },
  leads: { POST: ["company_channel_lead_set", lead], DELETE: ["company_channel_lead_remove", lead] },
} as const;

const errors: Record<number, string> = {
  400: "invalid", 401: "unauthenticated", 403: "denied", 404: "not_found", 409: "conflict",
  413: "too_large", 429: "rate_limited", 503: "unavailable",
};

export function fleetFailure(status: number, retryAfter?: number) {
  return Response.json({ error: errors[status] ?? "unavailable" }, {
    status,
    headers: retryAfter === undefined ? headers : { ...headers, "Retry-After": String(retryAfter) },
  });
}

export function companyBotFleet(config: Parameters<typeof nativeDomainAdmission>[0],
  mas: Pick<MasAuthority, "introspect">, rpc: Rpc) {
  const native = nativeDomainAdmission(config);
  return async (request: Request, action: Action, params: Params): Promise<Response> => {
    try {
      if (findForbiddenHeader(request.headers, REFUSED_BOUNDARY_HEADERS))
        return fleetFailure(403);
      const token = bearerToken(request);
      if (!token) return fleetFailure(401);
      if (!id.safeParse(params.companyId).success
        || ((action === "bot" || action === "channels") && !id.safeParse(params.botId).success)
        || (action === "leads" && !id.safeParse(params.channelId).success)) return fleetFailure(404);
      if (new URL(request.url).search) return fleetFailure(400);

      const handlers = commands[action] as Record<string, readonly [string, z.ZodType | null]>;
      const command = Object.hasOwn(handlers, request.method) ? handlers[request.method] : undefined;
      if (!command) return new Response(null, {
        status: 405, headers: { ...headers, Allow: Object.keys(handlers).join(", ") },
      });
      const [rpcName, schema] = command;
      const identity = introspectedRequestIdentity(await mas.introspect(token), native, token,
        request.headers.get("x-atum-matrix-authorization"));
      const parsed = schema?.safeParse(schema === noFields && request.body === null ? {} : await boundedJson(request, 400_000));
      if (parsed && !parsed.success) return fleetFailure(400);
      const domainArgs: Record<string, unknown> = { p_company: params.companyId };
      if (params.botId) domainArgs.p_bot = params.botId;
      if (params.channelId) domainArgs.p_channel = params.channelId;
      if (parsed?.success) {
        const { expectedRevision, channelId, memberId, ...input } = parsed.data as Record<string, unknown>;
        if (expectedRevision !== undefined) domainArgs.p_expected_revision = expectedRevision;
        if (channelId) domainArgs.p_channel = channelId;
        if (memberId) domainArgs.p_member = memberId;
        if (schema === create || schema === update) domainArgs.p_input = input;
      }
      let result: unknown;
      try {
        result = await rpc("company_bot_fleet_admitted", {
          p_issuer: identity.issuer,
          p_subject: identity.subject,
          p_operation: rpcName,
          ...domainArgs,
        });
      } catch (error) {
        if (!isMissingAdmittedRpcError("company_bot_fleet_admitted", error)) throw error;
        const owner = await rpc("matrix_resolve_principal", { p_issuer: identity.issuer, p_subject: identity.subject });
        if (!id.safeParse(owner?.principal).success) return fleetFailure(503);
        result = await rpc(rpcName, { p_actor: owner.principal, ...domainArgs });
      }
      if (!result || typeof result !== "object" || Array.isArray(result) || "error" in result
        || (schema === null && (!("bots" in result) || !Array.isArray(result.bots))))
        return fleetFailure(503);
      return Response.json(result, { status: schema === create ? 201 : 200, headers });
    } catch (error) {
      return error instanceof MatrixAuthorityError ? fleetFailure(error.status, error.retryAfterSeconds) : fleetFailure(503);
    }
  };
}
