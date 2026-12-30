import { createHash } from "node:crypto";

// Consume this branch's built frozen protocol. The shared-deps workspace link is
// intentionally older, while raw Node cannot resolve source-level `.js` imports
// from TypeScript when running these provider tests with strip-types.
import {
  COMPANY_AI_DISPLAY_NAME,
  CompanyAIAssignmentWorkPageSchema,
  CompanyAIBindingSchema,
  CompanyAIConfigureRequestSchema,
  CompanyAICustodyRequestSchema,
  CompanyAICustodyResponseSchema,
  CompanyAILeaseRequestSchema,
  CompanyAILeaseResponseSchema,
  CompanyAISessionRequestSchema,
  CompanyAISessionResponseSchema,
  CompanyAIViewSchema,
  type CompanyAIBinding,
} from "@atum/protocol/company-ai";
import { unavailableReasonOf } from "./matrix-503-log.ts";
import { keepSessionAfterRotation, type SessionOutcomeCode } from "./session-rotation-keep.ts";
import { readBoundedJson } from "./http-body.ts";
import {
  NO_STORE_JSON_HEADERS,
  REFUSED_BOUNDARY_HEADERS,
  UUID_LOWER_RE,
  exactKeys as exact,
  findForbiddenHeader,
  hasJsonContentType,
  isPlainObject as object,
} from "./http-guards.ts";

const UUID = UUID_LOWER_RE;
const CURSOR = /^[A-Za-z0-9_-]{1,512}$/u;
const MAS_USER = /^[A-Za-z0-9]{1,64}$/u;
const SESSION = /^[A-Za-z0-9]{1,255}$/u;
const USERNAME = /^agent-[a-f0-9]{20}$/u;

type ObjectValue = Record<string, unknown>;

export type CompanyAIRpc = (name: string, args: Record<string, unknown>) => Promise<unknown>;
export interface CompanyAIDomainIdentity { issuer: string; subject: string; principal: string }
export interface CompanyAIMasAuthority {
  agentUser(username: string, displayName?: string): Promise<{ id: string; matrixUser: string }>;
  userStatus(binding: { issuer: string; masUser: string }): Promise<"active" | "locked" | "deactivated">;
  userProfile?(matrixUser: string): Promise<{displayName:string|null}>;
  updateAgentProfile?(binding: {
    issuer: string;
    masUser: string;
    matrixUser: string;
    displayName: string;
    avatarMxc: string | null;
  }): Promise<void>;
  userMatrixId?(binding: { issuer: string; masUser: string }): Promise<string>;
  session(action: "create" | "rotate" | "revoke", binding: unknown): Promise<unknown>;
}
export interface CompanyAIIdentityConfig {
  issuer: string;
  /** One closed, secret-free line per abandoned session operation (default: console.warn). */
  report?: (line: string) => void;
}

/** Why a session create/rotate was abandoned. Closed vocabulary; never a provider body or identifier. */
export type CompanyAISessionAbandonCode = SessionOutcomeCode;

/** `[company-ai] session_abandoned action=rotate code=provider_mas_unavailable revoke=revoked operation=<uuid>` */
export function companyAISessionAbandonLine(action: "create" | "rotate", code: CompanyAISessionAbandonCode,
  revoke: "revoked" | "revoke_failed" | "acknowledge_failed" | "no_session", operationId: string): string {
  return `[company-ai] session_abandoned action=${action} code=${code} revoke=${revoke}`
    + ` operation=${UUID.test(operationId) ? operationId : "invalid"}`;
}

export class CompanyAIHandlerError extends Error {
  readonly status: 400 | 403 | 404 | 409 | 426 | 503;
  readonly code: "invalid" | "denied" | "not_found" | "conflict" | "update_required" | "unavailable";

  constructor(status: CompanyAIHandlerError["status"], code: CompanyAIHandlerError["code"]) {
    super(code);
    this.status = status;
    this.code = code;
  }
}

/** The provider proved this identity withdrawn (locked, deactivated or remapped). Same external 503. */
class CompanyAIProviderWithdrawn extends CompanyAIHandlerError {
  constructor() { super(503, "unavailable"); }
}

export function companyAIReply(value: unknown, status = 200): Response {
  return new Response(JSON.stringify(value), { status, headers: NO_STORE_JSON_HEADERS });
}

export async function companyAIBody(request: Request, maxBytes = 8192): Promise<ObjectValue> {
  if (!hasJsonContentType(request)) {
    throw new CompanyAIHandlerError(400, "invalid");
  }
  try {
    const value = await readBoundedJson(request, maxBytes);
    if (!object(value)) throw new Error("shape");
    return value;
  } catch {
    throw new CompanyAIHandlerError(400, "invalid");
  }
}

export function companyAIControllerCredentials(request: Request): { controller: string; digest: string } {
  const controller = request.headers.get("x-atum-controller") ?? "";
  const token = /^Bearer ([A-Za-z0-9_-]{43})$/u.exec(request.headers.get("authorization") ?? "")?.[1];
  if (!UUID.test(controller) || !token || findForbiddenHeader(request.headers, REFUSED_BOUNDARY_HEADERS)) {
    throw new CompanyAIHandlerError(403, "denied");
  }
  return { controller, digest: createHash("sha256").update(token, "utf8").digest("hex") };
}

export function companyAIFailure(error: unknown): Response {
  if (error instanceof CompanyAIHandlerError) {
    return companyAIReply({ schemaVersion: 1, error: { code: error.code } }, error.status);
  }
  if (object(error) && typeof error.status === "number") {
    const status = [400, 403, 404, 409].includes(error.status)
      ? error.status as 400 | 403 | 404 | 409
      : 503;
    const code = ({ 400: "invalid", 403: "denied", 404: "not_found", 409: "conflict", 503: "unavailable" } as const)[status];
    return companyAIReply({ schemaVersion: 1, error: { code } }, status);
  }
  return companyAIReply({ schemaVersion: 1, error: { code: "unavailable" } }, 503);
}

export interface CompanyAINativeIdentityHandler {
  (actor: CompanyAIDomainIdentity, request: Request, companyId: string): Promise<Response>;
}

/** Native Company AI read/off-switch handler. The caller supplies the MAS-derived actor. */
export function companyAIIdentityNative(rpc: CompanyAIRpc, enabled: () => boolean): CompanyAINativeIdentityHandler {
  return async (actor, request, companyId) => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (!UUID.test(companyId) || new URL(request.url).search) throw new CompanyAIHandlerError(400, "invalid");
      let raw: unknown;
      if (request.method === "GET") {
        if ((await request.text()).length !== 0) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_ai_read", { p_actor: actor.principal, p_company: companyId });
      } else if (request.method === "POST") {
        const parsed = CompanyAIConfigureRequestSchema.safeParse(await companyAIBody(request));
        if (!parsed.success) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_ai_configure", {
          p_actor: actor.principal,
          p_company: companyId,
          p_input: parsed.data,
        });
      } else {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      // Profile reads are opt-in at /ai/profile; legacy clients retain the frozen literal.
      const legacy = raw as Record<string, unknown>;
      const agent = legacy.agent as Record<string, unknown> | undefined;
      const view = CompanyAIViewSchema.safeParse({ schemaVersion: legacy.schemaVersion,
        companyId: legacy.companyId, agent: agent && { principal: agent.principal,
          userId: agent.userId, displayName: COMPANY_AI_DISPLAY_NAME },
        enabled: legacy.enabled, revision: legacy.revision, state: legacy.state, canManage: legacy.canManage });
      if (!view.success || view.data.companyId !== companyId) throw new CompanyAIHandlerError(503, "unavailable");
      return companyAIReply(view.data);
    } catch (error) {
      return companyAIFailure(error);
    }
  };
}
interface IdentityWork {
  companyId: string;
  agentPrincipal: string;
  executorId: string;
  username: string;
  displayName: string;
  assignmentEpoch: 1;
}

interface PrivateBinding {
  binding: CompanyAIBinding;
  issuer: string;
  masUser: string;
  sessionId: string | null;
}

interface PrivateAssignmentPage {
  schemaVersion: 1;
  items: PrivateBinding[];
  nextCursor: string | null;
  identityWork: IdentityWork[];
}

function identityWork(value: unknown): IdentityWork {
  if (!object(value) || !exact(value, ["companyId", "agentPrincipal", "executorId", "username", "displayName", "assignmentEpoch"])
    || !UUID.test(String(value.companyId)) || !UUID.test(String(value.agentPrincipal)) || !UUID.test(String(value.executorId))
    || !USERNAME.test(String(value.username)) || (typeof value.displayName !== "string" || value.displayName.length < 1 || value.displayName.length > 128) || value.assignmentEpoch !== 1) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  return value as unknown as IdentityWork;
}

function privateBinding(value: unknown, issuer: string): PrivateBinding {
  if (!object(value) || !exact(value, ["binding", "_issuer", "_masUser", "_sessionId", ...(Object.hasOwn(value,"_handle") ? ["_handle"]:[])]) || value._issuer !== issuer
    || !MAS_USER.test(String(value._masUser))
    || value._sessionId !== null && (typeof value._sessionId !== "string" || !SESSION.test(value._sessionId))) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  if (Object.hasOwn(value,"_handle") && value._handle!==null && (!object(value._handle)
    || typeof value._handle.handle!=="string" || !/^[a-z][a-z0-9_]{2,31}$/u.test(value._handle.handle)
    || !Number.isSafeInteger(value._handle.generation) || Number(value._handle.generation)<1)) throw new CompanyAIHandlerError(503,"unavailable");
  const binding = CompanyAIBindingSchema.safeParse(value.binding);
  if (!binding.success) throw new CompanyAIHandlerError(503, "unavailable");
  return { binding: binding.data, issuer, masUser: String(value._masUser), sessionId: value._sessionId as string | null };
}

function privateAssignmentPage(value: unknown, issuer: string): PrivateAssignmentPage {
  if (!object(value) || !exact(value, ["schemaVersion", "items", "nextCursor", "_identityWork"])
    || value.schemaVersion !== 1 || !Array.isArray(value.items) || value.items.length > 100
    || !Array.isArray(value._identityWork) || value._identityWork.length > 100
    || value.nextCursor !== null && (typeof value.nextCursor !== "string" || !CURSOR.test(value.nextCursor))) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
  return {
    schemaVersion: 1,
    items: value.items.map(item => privateBinding(item, issuer)),
    nextCursor: value.nextCursor as string | null,
    identityWork: value._identityWork.map(identityWork),
  };
}
async function verifyProvider(binding: PrivateBinding, mas: CompanyAIMasAuthority): Promise<void> {
  if (!mas.userMatrixId) throw new CompanyAIHandlerError(503, "unavailable");
  const identity = { issuer: binding.issuer, masUser: binding.masUser };
  const status = await mas.userStatus(identity);
  if (status === "locked" || status === "deactivated") throw new CompanyAIProviderWithdrawn();
  if (status !== "active") throw new CompanyAIHandlerError(503, "unavailable");
  if (await mas.userMatrixId(identity) !== binding.binding.agentUserId) throw new CompanyAIProviderWithdrawn();
}

async function provisionIdentity(work: IdentityWork, config: CompanyAIIdentityConfig,
  mas: CompanyAIMasAuthority, rpc: CompanyAIRpc, controller: string, digest: string): Promise<void> {
  const user = await mas.agentUser(work.username, work.displayName);
  if (!MAS_USER.test(user.id) || typeof user.matrixUser !== "string") throw new CompanyAIHandlerError(503, "unavailable");
  // Reuse the name just supplied to MAS; profile enrichment never gates provisioning.
  const bound = await rpc(mas.userProfile ? "company_ai_identity_bound_named" : "company_ai_identity_bound", {
    p_controller: controller,
    p_credential_digest: digest,
    p_company: work.companyId,
    p_agent: work.agentPrincipal,
    p_executor: work.executorId,
    p_issuer: config.issuer,
    p_mas_user: user.id,
    p_matrix_user: user.matrixUser,
    ...(mas.userProfile ? {p_display_name:COMPANY_AI_DISPLAY_NAME} : {}),
  });
  const parsed = privateBinding(bound, config.issuer);
  if (parsed.binding.owner.companyId !== work.companyId || parsed.binding.agentPrincipal !== work.agentPrincipal
    || parsed.binding.executorId !== work.executorId || parsed.binding.agentUserId !== user.matrixUser) {
    throw new CompanyAIHandlerError(503, "unavailable");
  }
}

async function assignmentPage(config: CompanyAIIdentityConfig, mas: CompanyAIMasAuthority, rpc: CompanyAIRpc,
  controller: string, digest: string, cursor: string | null): Promise<PrivateAssignmentPage> {
  let page = privateAssignmentPage(await rpc("company_ai_assignment_work", {
    p_controller: controller,
    p_credential_digest: digest,
    p_cursor: cursor,
  }), config.issuer);
  if (page.identityWork.length > 0) {
    let next = 0;
    await Promise.all(Array.from({ length: Math.min(8, page.identityWork.length) }, async () => {
      while (next < page.identityWork.length) {
        const item = page.identityWork[next++]!;
        await provisionIdentity(item, config, mas, rpc, controller, digest);
      }
    }));
    page = privateAssignmentPage(await rpc("company_ai_assignment_work", {
      p_controller: controller,
      p_credential_digest: digest,
      p_cursor: cursor,
    }), config.issuer);
    if (page.identityWork.some(item => page.items.every(bound => bound.binding.owner.companyId !== item.companyId))) {
      throw new CompanyAIHandlerError(503, "unavailable");
    }
  }
  return page;
}

async function currentBinding(config: CompanyAIIdentityConfig, mas: CompanyAIMasAuthority, rpc: CompanyAIRpc,
  controller: string, digest: string, executorId: string): Promise<PrivateBinding> {
  const value = privateBinding(await rpc("company_ai_controller", {
    p_controller: controller,
    p_credential_digest: digest,
    p_executor: executorId,
    p_resource: "plan",
    p_input: {},
  }), config.issuer);
  if (value.binding.executorId !== executorId) throw new CompanyAIHandlerError(503, "unavailable");
  await verifyProvider(value, mas);
  return value;
}

function assertBindingFence(binding: CompanyAIBinding, input: { assignmentEpoch: number; homeEpoch: number }): void {
  if (binding.assignmentEpoch !== input.assignmentEpoch || binding.homeEpoch !== input.homeEpoch
    || binding.assignmentState !== "active") throw new CompanyAIHandlerError(403, "denied");
}

export interface CompanyAIIdentityControllerHandler {
  (request: Request, path: readonly string[]): Promise<Response>;
}

/** Controller assignment plus lease/session/custody boundary. */
export function companyAIIdentityController(config: CompanyAIIdentityConfig,
  mas: CompanyAIMasAuthority, rpc: CompanyAIRpc, enabled: () => boolean): CompanyAIIdentityControllerHandler {
  return async (request, path) => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      const { controller, digest } = companyAIControllerCredentials(request);
      if (["x-atum-company", "x-atum-owner", "x-atum-agent"].some(header => request.headers.has(header))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const url = new URL(request.url);
      if (request.method === "GET" && path.length === 1 && path[0] === "work") {
        if ([...url.searchParams.keys()].some(key => key !== "cursor") || url.searchParams.getAll("cursor").length > 1) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const cursor = url.searchParams.get("cursor");
        if (cursor !== null && !CURSOR.test(cursor)) throw new CompanyAIHandlerError(400, "invalid");
        const privatePage = await assignmentPage(config, mas, rpc, controller, digest, cursor);
        await Promise.all(privatePage.items.map(item => verifyProvider(item, mas)));
        const page = CompanyAIAssignmentWorkPageSchema.safeParse({
          schemaVersion: 1,
          items: privatePage.items.map(item => item.binding),
          nextCursor: privatePage.nextCursor,
        });
        if (!page.success) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(page.data);
      }
      if (request.method !== "POST" || path.length !== 2 || !UUID.test(path[0] ?? "")
        || !["lease", "session", "custody"].includes(path[1] ?? "") || url.search) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const executorId = path[0]!;
      const resource = path[1]!;
      const binding = await currentBinding(config, mas, rpc, controller, digest, executorId);
      const call = (sqlResource: string, input: ObjectValue) => rpc("company_ai_controller", {
        p_controller: controller,
        p_credential_digest: digest,
        p_executor: executorId,
        p_resource: sqlResource,
        p_input: input,
      });
      if (resource === "lease") {
        const input = CompanyAILeaseRequestSchema.safeParse(await companyAIBody(request));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        assertBindingFence(binding.binding, input.data);
        const response = CompanyAILeaseResponseSchema.safeParse(await call("lease", input.data));
        if (!response.success || response.data.assignmentEpoch !== binding.binding.assignmentEpoch
          || response.data.homeEpoch !== binding.binding.homeEpoch
          || response.data.state === "held" && response.data.executorId !== executorId) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply(response.data);
      }
      if (resource === "custody") {
        const input = CompanyAICustodyRequestSchema.safeParse(await companyAIBody(request, 16_790_000));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        assertBindingFence(binding.binding, input.data);
        if (input.data.storeGeneration !== binding.binding.storeGeneration) throw new CompanyAIHandlerError(403, "denied");
        const response = CompanyAICustodyResponseSchema.safeParse(await call("custody", input.data));
        if (!response.success || response.data.executorId !== executorId
          || response.data.assignmentEpoch !== input.data.assignmentEpoch
          || response.data.homeEpoch !== input.data.homeEpoch
          || response.data.storeGeneration !== input.data.storeGeneration) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply(response.data);
      }
      const input = CompanyAISessionRequestSchema.safeParse(await companyAIBody(request));
      if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
      assertBindingFence(binding.binding, input.data);
      if (input.data.storeGeneration !== binding.binding.storeGeneration) throw new CompanyAIHandlerError(403, "denied");
      const rotate = input.data.operation === "rotate";
      const retain = (operationId: string, sessionId: string) => rpc("company_ai_session_retain", {
        p_controller: controller,
        p_credential_digest: digest,
        p_executor: executorId,
        p_input: { schemaVersion: 1, operationId, sessionId, stale: false },
      });
      // A rotate begins through 0391's fenced rotate-begin. In SQL it also retains a rotate
      // a dead request left pending (superseded epoch, or older than any live request) and
      // renews a session past its recorded expiry; regenerate keeps the session ID.
      const begunRaw = rotate
        ? await rpc("company_ai_session_rotate_begin", {
          p_controller: controller,
          p_credential_digest: digest,
          p_executor: executorId,
          p_input: input.data,
        })
        : await call("session_begin", input.data);
      if (!object(begunRaw) || !exact(begunRaw,
        ["binding", "_issuer", "_masUser", "_sessionId", "operationId", "action", "providerAllowed"])) {
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      const begun = privateBinding({ binding: begunRaw.binding, _issuer: begunRaw._issuer,
        _masUser: begunRaw._masUser, _sessionId: begunRaw._sessionId }, config.issuer);
      if (!UUID.test(String(begunRaw.operationId)) || begunRaw.action !== input.data.operation
        || begunRaw.providerAllowed !== true || begun.binding.executorId !== executorId
        || begun.binding.assignmentEpoch !== binding.binding.assignmentEpoch
        || begun.binding.homeEpoch !== binding.binding.homeEpoch || rotate && begun.sessionId === null) {
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      const operationId = String(begunRaw.operationId);
      const report = config.report ?? ((line: string) => console.warn(line));
      const keep = (code: CompanyAISessionAbandonCode) => keepSessionAfterRotation("company-ai", code, operationId,
        () => retain(operationId, begun.sessionId!), report);
      const abandon = async (code: CompanyAISessionAbandonCode, sessionId: string | null, expiresAt?: number) => {
        let revoke: "revoked" | "revoke_failed" | "acknowledge_failed" | "no_session" = "no_session";
        try {
          await call("session_abandon", { operationId, sessionId,
            expiresAt: expiresAt === undefined ? null : new Date(expiresAt).toISOString() }).catch(() => undefined);
          if (sessionId === null) return;
          try { await mas.session("revoke", { sessionId }); } catch { revoke = "revoke_failed"; return; }
          revoke = await call("session_revoked", { sessionId }).then(() => "revoked" as const,
            () => "acknowledge_failed" as const);
        } finally {
          try { report(companyAISessionAbandonLine(input.data.operation, code, revoke, operationId)); } catch { /* never changes the outcome */ }
        }
      };
      const issuedAtMs = Date.now();
      let provider: unknown;
      try {
        provider = await mas.session(input.data.operation, {
          kind: "company_ai",
          issuer: begun.issuer,
          masUser: begun.masUser,
          executorId,
          userId: begun.binding.agentUserId,
          deviceId: begun.binding.deviceId,
          operationId,
          ...(begun.sessionId === null ? {} : { sessionId: begun.sessionId }),
        });
      } catch (error) {
        const code = `provider_${unavailableReasonOf(error)}` as const;
        await (rotate ? keep(code) : abandon(code, null));
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      const data = object(provider) && object(provider.data) ? provider.data : null;
      const attributes = data && object(data.attributes) ? data.attributes : null;
      const sessionId = data?.id;
      const expiresAtMs = typeof attributes?.expires_at === "string" ? Date.parse(attributes.expires_at) : Number.NaN;
      const knownSession = typeof sessionId === "string" && SESSION.test(sessionId) ? sessionId : null;
      let stage: CompanyAISessionAbandonCode = "provider_response_invalid";
      let withdrawn = false;
      try {
        if (typeof sessionId !== "string" || !SESSION.test(sessionId)
          || input.data.operation === "rotate" && sessionId !== begun.sessionId
          || typeof attributes?.access_token !== "string" || attributes.access_token.length < 32
          || attributes.access_token.length > 4096 || /[\r\n\0]/u.test(attributes.access_token)
          || !Number.isSafeInteger(expiresAtMs) || expiresAtMs <= Date.now() || expiresAtMs > Date.now() + 3_605_000) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        stage = "authority_changed";
        let current: PrivateBinding;
        try {
          current = await currentBinding(config, mas, rpc, controller, digest, executorId);
        } catch (error) {
          // A known post-issuance withdrawal: the provider locked/deactivated or remapped the
          // identity, or SQL no longer recognises this controller's executor. Revoke the session.
          withdrawn = error instanceof CompanyAIProviderWithdrawn || object(error) && error.status === 403;
          throw error;
        }
        // A fence moved (Off/On, home epoch) while the identity stays authorised: ambiguous, keep.
        assertBindingFence(current.binding, input.data);
        stage = "commit_refused";
        const committed = await call("session_commit", {
          operationId,
          sessionId,
          expiresAt: new Date(expiresAtMs).toISOString(),
          assignmentEpoch: input.data.assignmentEpoch,
          homeEpoch: input.data.homeEpoch,
          holderId: input.data.holderId,
          leaseToken: input.data.leaseToken,
          storeGeneration: input.data.storeGeneration,
        });
        if (!object(committed) || !exact(committed, ["schemaVersion", "committed"])
          || committed.schemaVersion !== 1 || committed.committed !== true) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        stage = "response_invalid";
        const response = CompanyAISessionResponseSchema.safeParse({
          schemaVersion: 1,
          state: "active",
          executorId,
          agentUserId: begun.binding.agentUserId,
          deviceId: begun.binding.deviceId,
          assignmentEpoch: input.data.assignmentEpoch,
          homeEpoch: input.data.homeEpoch,
          storeGeneration: input.data.storeGeneration,
          accessToken: attributes.access_token,
          issuedAtMs,
          expiresAtMs,
        });
        if (!response.success) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(response.data);
      } catch (error) {
        // A rotate never names a new session, so the live one is kept unless its authority was
        // proven withdrawn after issuance; then, as for create, the exact session is revoked.
        await (rotate && !withdrawn ? keep(stage)
          : abandon(stage, knownSession, Number.isSafeInteger(expiresAtMs) ? expiresAtMs : undefined));
        throw error;
      }
    } catch (error) {
      return companyAIFailure(error);
    }
  };
}
