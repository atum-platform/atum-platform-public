import {
  CompanyBotDefinitionBodyResponseSchema,
  CompanyBotDefinitionHeadResponseSchema,
  CompanyBotDefinitionReadRequestSchema,
  CompanyBotHandleCheckResponseSchema,
  CompanyBotHandleWriteRequestSchema,
  CompanyBotHandleWriteResponseSchema,
  CompanyBotProfileViewSchema,
  CompanyBotProfileWriteRequestSchema,
  CompanyBotReconcileRequestSchema,
  CompanyBotReconcileResponseSchema,
} from "@atum/protocol/company-bot-profile";
import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIFailure,
  companyAIReply,
  type CompanyAIDomainIdentity,
  type CompanyAIMasAuthority,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
const MXC = /^mxc:\/\/([A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?)\/[A-Za-z0-9_-]{1,255}$/u;
const MAS_USER = /^[0-9A-Za-z]{1,64}$/u;
const MATRIX_USER = /^@[^\s,:]{1,255}:[^\s,:]{1,255}$/u;

type PgErrorLike = { code?: string; message?: string; details?: string; detail?: string };

function errorResponse(
  status: 400 | 403 | 404 | 409 | 429 | 503,
  code:
    | "invalid" | "denied" | "not_found" | "conflict" | "revision_conflict"
    | "name_reserved" | "unavailable" | "handle_unavailable" | "handle_reserved"
    | "rename_too_soon",
  retryAfterSeconds?: number,
): Response {
  const body = retryAfterSeconds !== undefined
    ? { schemaVersion: 1, error: { code, retryAfterSeconds } }
    : { schemaVersion: 1, error: { code } };
  const response = companyAIReply(body, status);
  if (retryAfterSeconds !== undefined) {
    response.headers.set("Retry-After", String(retryAfterSeconds));
  }
  return response;
}

function mapBotProfileError(error: unknown): Response {
  if (error instanceof CompanyAIHandlerError) return companyAIFailure(error);
  const e = (error ?? {}) as PgErrorLike;
  const msg = e.message ?? "";
  if (e.code === "PT429" && msg === "alias_rename_too_soon") {
    const rawDetail = Number.parseInt(String(e.details ?? e.detail ?? "1"), 10);
    const retry = Number.isFinite(rawDetail) && rawDetail >= 1 && rawDetail <= 2678400 ? rawDetail : 1;
    return errorResponse(429, "rename_too_soon", retry);
  }
  if (e.code === "PT409") {
    if (msg === "revision_conflict") return errorResponse(409, "revision_conflict");
    if (msg === "alias_unavailable") return errorResponse(409, "handle_unavailable");
    if (msg === "alias_reserved") return errorResponse(409, "handle_reserved");
    return errorResponse(409, "conflict");
  }
  if (e.code === "42501" || msg === "matrix_denied" || msg === "alias_denied" || msg === "alias_claims_closed") {
    return errorResponse(403, "denied");
  }
  if (msg === "assistant_name_reserved") return errorResponse(400, "name_reserved");
  if (
    e.code === "22023"
    || msg === "matrix_invalid"
    || msg === "assistant_name_invalid"
    || msg === "alias_invalid"
    || msg === "alias_bot_suffix_required"
    || msg === "alias_rename_same"
  ) {
    return errorResponse(400, "invalid");
  }
  if (msg === "matrix_not_found") return errorResponse(404, "not_found");
  return companyAIFailure(error);
}

function assertHomeserverMxc(avatarMxc: string | null | undefined, homeserver: string | undefined) {
  if (avatarMxc === undefined || avatarMxc === null) return;
  const match = MXC.exec(avatarMxc);
  if (!match) throw new CompanyAIHandlerError(400, "invalid");
  if (homeserver && match[1]!.toLowerCase() !== homeserver.toLowerCase()) {
    throw new CompanyAIHandlerError(400, "invalid");
  }
}

export function companyBotProfileNative(
  rpc: CompanyAIRpc,
  enabled: () => boolean,
  options?: { homeserver?: () => string | undefined },
) {
  return async (
    actor: CompanyAIDomainIdentity,
    request: Request,
    companyId: string,
  ): Promise<Response> => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (!UUID.test(companyId) || new URL(request.url).search) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      let raw: unknown;
      if (request.method === "GET") {
        if ((await request.text()).length !== 0) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_bot_profile_read", {
          p_actor: actor.principal,
          p_company: companyId,
        });
      } else if (request.method === "POST") {
        const parsedInput = CompanyBotProfileWriteRequestSchema.safeParse(await companyAIBody(request, 100_000));
        if (!parsedInput.success) throw new CompanyAIHandlerError(400, "invalid");
        assertHomeserverMxc(parsedInput.data.avatarMxc, options?.homeserver?.());
        raw = await rpc("company_bot_profile_write", {
          p_actor: actor.principal,
          p_company: companyId,
          p_input: parsedInput.data,
        });
      } else {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const parsed = CompanyBotProfileViewSchema.safeParse(raw);
      if (!parsed.success || parsed.data.companyId !== companyId) {
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      return companyAIReply(parsed.data);
    } catch (error) {
      return mapBotProfileError(error);
    }
  };
}

export function companyBotHandleNative(rpc: CompanyAIRpc, enabled: () => boolean) {
  return async (
    actor: CompanyAIDomainIdentity,
    request: Request,
    companyId: string,
  ): Promise<Response> => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (request.method !== "POST" || !UUID.test(companyId) || new URL(request.url).search) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const parsedInput = CompanyBotHandleWriteRequestSchema.safeParse(await companyAIBody(request, 8192));
      if (!parsedInput.success) throw new CompanyAIHandlerError(400, "invalid");
      const raw = await rpc("company_bot_handle", {
        p_actor: actor.principal,
        p_company: companyId,
        p_handle: parsedInput.data.handle,
        p_request: parsedInput.data.requestId,
      });
      const parsed = CompanyBotHandleWriteResponseSchema.safeParse(raw);
      if (!parsed.success) throw new CompanyAIHandlerError(503, "unavailable");
      return companyAIReply(parsed.data);
    } catch (error) {
      return mapBotProfileError(error);
    }
  };
}

export function companyBotHandleCheckNative(rpc: CompanyAIRpc, enabled: () => boolean) {
  return async (
    actor: CompanyAIDomainIdentity,
    request: Request,
    companyId: string,
  ): Promise<Response> => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (request.method !== "GET" || !UUID.test(companyId)) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const url = new URL(request.url);
      const keys = [...url.searchParams.keys()];
      const handle = url.searchParams.get("handle");
      if (keys.length !== 1 || keys[0] !== "handle" || !handle || handle.length > 64 || (await request.text()).length !== 0) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const raw = await rpc("company_bot_handle_check", {
        p_actor: actor.principal,
        p_company: companyId,
        p_handle: handle,
      });
      const parsed = CompanyBotHandleCheckResponseSchema.safeParse(raw);
      if (!parsed.success) throw new CompanyAIHandlerError(503, "unavailable");
      return companyAIReply(parsed.data);
    } catch (error) {
      return mapBotProfileError(error);
    }
  };
}

/** Controller-side cheap definition head-read / body-read keyed by `(companyId, definitionRevision)`. */
export function companyBotDefinitionController(rpc: CompanyAIRpc, enabled: () => boolean) {
  return async (request: Request, executorId: string): Promise<Response> => {
    try {
      const { controller, digest } = companyAIControllerCredentials(request);
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (request.method !== "POST" || !UUID.test(executorId) || new URL(request.url).search) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const parsedInput = CompanyBotDefinitionReadRequestSchema.safeParse(await companyAIBody(request, 4096));
      if (!parsedInput.success) throw new CompanyAIHandlerError(400, "invalid");
      const includeBody = parsedInput.data.includeBody === true;
      const raw = await rpc("company_bot_definition_read", {
        p_controller: controller,
        p_credential_digest: digest,
        p_executor: executorId,
        p_include_body: includeBody,
      });
      const schema = includeBody ? CompanyBotDefinitionBodyResponseSchema : CompanyBotDefinitionHeadResponseSchema;
      const parsed = schema.safeParse(raw);
      if (!parsed.success) throw new CompanyAIHandlerError(503, "unavailable");
      return companyAIReply(parsed.data);
    } catch (error) {
      return mapBotProfileError(error);
    }
  };
}

interface ReconcileTarget {
  kind: "shared" | "private";
  agentPrincipal: string;
  issuer: string;
  masUser: string;
  matrixUser: string;
}

interface ReconcilePlan {
  companyId: string;
  profileRevision: number;
  reconciledProfileRevision: number;
  needsReconcile: boolean;
  displayName: string;
  avatarMxc: string | null;
  handle: string | null;
  targets: ReconcileTarget[];
}

function parseReconcilePlan(raw: unknown, expectedCompanyId: string): ReconcilePlan {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) throw new CompanyAIHandlerError(503, "unavailable");
  const r = raw as Record<string, unknown>;
  if (r.schemaVersion !== 1 || r.companyId !== expectedCompanyId
    || !Number.isSafeInteger(r.profileRevision) || Number(r.profileRevision) < 1
    || !Number.isSafeInteger(r.reconciledProfileRevision) || Number(r.reconciledProfileRevision) < 0
    || typeof r.needsReconcile !== "boolean"
    || typeof r.displayName !== "string" || r.displayName.length < 1 || r.displayName.length > 128
    || (r.avatarMxc !== null && (typeof r.avatarMxc !== "string" || !MXC.test(r.avatarMxc)))
    || (r.handle !== null && typeof r.handle !== "string")
    || !Array.isArray(r.targets)) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  const targets: ReconcileTarget[] = [];
  for (const item of r.targets) {
    if (!item || typeof item !== "object" || Array.isArray(item)) throw new CompanyAIHandlerError(503, "unavailable");
    const t = item as Record<string, unknown>;
    if ((t.kind !== "shared" && t.kind !== "private")
      || typeof t.agentPrincipal !== "string" || !UUID.test(t.agentPrincipal)
      || typeof t.issuer !== "string"
      || typeof t.masUser !== "string" || !MAS_USER.test(t.masUser)
      || typeof t.matrixUser !== "string" || !MATRIX_USER.test(t.matrixUser)) {
      throw new CompanyAIHandlerError(503, "unavailable");
    }
    targets.push({
      kind: t.kind,
      agentPrincipal: t.agentPrincipal,
      issuer: t.issuer,
      masUser: t.masUser,
      matrixUser: t.matrixUser,
    });
  }
  return {
    companyId: expectedCompanyId,
    profileRevision: Number(r.profileRevision),
    reconciledProfileRevision: Number(r.reconciledProfileRevision),
    needsReconcile: r.needsReconcile,
    displayName: r.displayName,
    avatarMxc: r.avatarMxc as string | null,
    handle: r.handle as string | null,
    targets,
  };
}

/** Strictly parse `atum.company_s2_reconcile_companies` (0655 §3.6) into the set of cohort company ids. */
function parseReconcileCompanies(raw: unknown): Set<string> {
  const value = raw as { schemaVersion?: unknown; companies?: unknown };
  if (!value || typeof value !== "object" || Array.isArray(value) || value.schemaVersion !== 1
    || Object.keys(value).length !== 2 || !Array.isArray(value.companies)) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  const out = new Set<string>();
  for (const item of value.companies) {
    const companyId = (item as { companyId?: unknown } | null)?.companyId;
    if (!item || typeof item !== "object" || Object.keys(item).length !== 1
      || typeof companyId !== "string" || !UUID.test(companyId)) {
      throw new CompanyAIHandlerError(503, "unavailable");
    }
    out.add(companyId);
  }
  return out;
}

export const COMPANY_BOT_RECONCILE_CALLER_HEADER = "x-atum-reconcile-caller";
export const COMPANY_BOT_RECONCILE_CALLER_S2 = "company-s2";

/** Revision-ordered, idempotent controller reconciler for company bot profiles & held handles. */
export function companyBotReconcileController(
  rpc: CompanyAIRpc,
  mas: Pick<CompanyAIMasAuthority, "updateAgentProfile">,
  enabled: () => boolean,
  options?: { s2RuntimeEnabled?: () => boolean },
) {
  return async (request: Request, action: "work" | "reconcile"): Promise<Response> => {
    try {
      const { controller, digest } = companyAIControllerCredentials(request);
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      const callerClass = request.headers.get(COMPANY_BOT_RECONCILE_CALLER_HEADER);
      const isS2Caller = callerClass === COMPANY_BOT_RECONCILE_CALLER_S2;
      if (callerClass !== null && !isS2Caller) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      if (isS2Caller && options?.s2RuntimeEnabled?.() !== true) {
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      if (action === "work") {
        if (request.method !== "GET") throw new CompanyAIHandlerError(400, "invalid");
        const url = new URL(request.url);
        const cursor = url.searchParams.get("cursor");
        if ([...url.searchParams.keys()].some(k => k !== "cursor")
          || (cursor !== null && !UUID.test(cursor))
          || (await request.text()).length !== 0) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        // The existing listing authenticates the controller and writes nothing. The new S2 caller
        // only ever sees cohort companies from it (Plan Rev 4 §4.6, 0655 §3.6).
        const work = await rpc("company_bot_profile_reconcile_work", {
          p_controller: controller,
          p_credential_digest: digest,
          p_cursor: cursor,
        });
        if (!isS2Caller) return companyAIReply(work);
        const cohort = parseReconcileCompanies(await rpc("company_s2_reconcile_companies", { p_controller: controller }));
        const listing = work as { schemaVersion?: unknown; items?: unknown; nextCursor?: unknown };
        if (!listing || typeof listing !== "object" || Array.isArray(listing) || listing.schemaVersion !== 1
          || !Array.isArray(listing.items)) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply({
          schemaVersion: 1,
          items: listing.items.filter(item => !!item && typeof item === "object"
            && cohort.has(String((item as { companyId?: unknown }).companyId))),
          nextCursor: listing.nextCursor ?? null,
        });
      }

      if (request.method !== "POST" || new URL(request.url).search) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const parsedInput = CompanyBotReconcileRequestSchema.safeParse(await companyAIBody(request, 4096));
      if (!parsedInput.success) throw new CompanyAIHandlerError(400, "invalid");

      if (isS2Caller) {
        // Read-only cohort gate BEFORE company_bot_profile_reconcile_plan (which writes profile/alias rows).
        // Non-cohort companies (including Atum Review Team) receive zero DB writes and zero MAS calls (U1-12).
        // 0655's eligibility RPC is STABLE and takes no credential, so the controller is authenticated first by
        // the existing read-only listing (it raises matrix_denied for a stale or foreign controller credential).
        await rpc("company_bot_profile_reconcile_work", {
          p_controller: controller,
          p_credential_digest: digest,
          p_cursor: null,
        });
        const eligible = await rpc("company_s2_reconcile_eligible", {
          p_controller: controller,
          p_company: parsedInput.data.companyId,
        });
        if (eligible !== true) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
      }

      const plan = parseReconcilePlan(await rpc("company_bot_profile_reconcile_plan", {
        p_controller: controller,
        p_credential_digest: digest,
        p_company: parsedInput.data.companyId,
      }), parsedInput.data.companyId);

      let targetsUpdated = 0;
      let applied = false;
      let reconciledProfileRevision = plan.reconciledProfileRevision;
      let handle = plan.handle;

      if (plan.needsReconcile && plan.targets.length > 0) {
        if (!mas.updateAgentProfile) throw new CompanyAIHandlerError(503, "unavailable");
        for (const target of plan.targets) {
          await mas.updateAgentProfile({
            issuer: target.issuer,
            masUser: target.masUser,
            matrixUser: target.matrixUser,
            displayName: plan.displayName,
            avatarMxc: plan.avatarMxc,
          });
          targetsUpdated += 1;
        }
        const completed = await rpc("company_bot_profile_reconcile_complete", {
          p_controller: controller,
          p_credential_digest: digest,
          p_company: plan.companyId,
          p_applied_revision: plan.profileRevision,
          p_applied_agents: plan.targets.map(target => target.agentPrincipal),
        }) as Record<string, unknown>;
        if (completed?.companyId !== plan.companyId || typeof completed.applied !== "boolean"
          || !Number.isSafeInteger(completed.reconciledProfileRevision)) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        applied = completed.applied;
        reconciledProfileRevision = Number(completed.reconciledProfileRevision);
        handle = (completed?.handle as string | null) ?? handle;
      }

      const response = CompanyBotReconcileResponseSchema.safeParse({
        schemaVersion: 1,
        companyId: plan.companyId,
        profileRevision: plan.profileRevision,
        reconciledProfileRevision,
        applied,
        targetsUpdated,
        handle,
      });
      if (!response.success) throw new CompanyAIHandlerError(503, "unavailable");
      return companyAIReply(response.data);
    } catch (error) {
      return mapBotProfileError(error);
    }
  };
}
