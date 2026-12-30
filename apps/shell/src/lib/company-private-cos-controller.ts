import { companyAgentNativeController } from "./company-agent-native.ts";
import { createHash } from "node:crypto";
import { COMPANY_PRIVATE_COS_CAPABILITY_BODY, CompanyPrivateCosWorkPageSchema } from "@atum/protocol/company-private-cos";
import {
  CompanyAINativeAttemptSchema,
  CompanyAICustodyRequestSchema,
  CompanyAICustodyResponseSchema,
  CompanyAILeaseRequestSchema,
  CompanyAILeaseResponseSchema,
  CompanyAISessionRequestSchema,
  CompanyAISessionResponseSchema,
} from "@atum/protocol/company-ai";
import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIControllerCredentials,
  companyAIReply,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";
import { unavailableReasonOf } from "./matrix-503-log.ts";
import { consoleDiagnostics, type MatrixDiagnostics } from "./matrix-authority.ts";
import type { CompanyPrivateCosEventReader } from "./company-private-cos-event.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
const MATRIX_USER = /^@[!-9;-~]{1,255}:[!-~]{1,255}$/u;
const PRIVATE_COS_PROTECTED_STATE_EVENTS = [
  "m.room.join_rules", "m.room.power_levels", "m.room.history_visibility",
  "m.room.encryption", "m.room.guest_access", "m.room.name", "m.room.avatar",
  "m.room.topic", "io.atum.company_private_cos", "m.room.server_acl", "m.room.tombstone",
] as const;
const RESOURCES = new Set([
  "identity", "room-plan", "room", "lease", "session", "custody", "ready", "intake", "authority",
  "dispatched", "commit", "outbox", "greeting", "published", "receipt", "stop", "recover",
  "teardown", "erase", "erasure", "purge",
]);
const FORBIDDEN = new Set([
  "accessToken", "matrixToken", "masToken", "selectedPayer", "payer", "personalGrant",
  "memberPrincipal", "companyPrincipal", "agentPrincipal", "homeId",
]);
type ObjectValue = Record<string, unknown>;
const object = (value: unknown): value is ObjectValue =>
  value !== null && typeof value === "object" && !Array.isArray(value);

function hasForbidden(value: unknown, allowed: ReadonlySet<string>): boolean {
  if (Array.isArray(value)) return value.some(item => hasForbidden(item, allowed));
  if (!object(value)) return false;
  return Object.entries(value).some(([key, nested]) =>
    FORBIDDEN.has(key) && !allowed.has(key) || hasForbidden(nested, allowed));
}
const exact = (value: ObjectValue, keys: readonly string[]): boolean =>
  Object.keys(value).sort().join(",") === [...keys].sort().join(",");
function privateCosPowerLevels(value: unknown, manager: unknown, member: unknown, agent: unknown): boolean {
  if (!object(value) || !object(value.users) || !object(value.events)
    || !exact(value, ["users", "users_default", "events_default", "state_default",
      "invite", "kick", "ban", "redact", "events"])
    || !exact(value.users, [String(manager), String(member), String(agent)])
    || value.users[String(manager)] !== 100 || value.users[String(member)] !== 0
    || value.users[String(agent)] !== 0 || value.users_default !== 0 || value.events_default !== 0
    || value.state_default !== 100 || value.invite !== 100 || value.kick !== 100
    || value.ban !== 100 || value.redact !== 100
    || !exact(value.events, PRIVATE_COS_PROTECTED_STATE_EVENTS)) return false;
  const events = value.events;
  return PRIVATE_COS_PROTECTED_STATE_EVENTS.every(type => events[type] === 100);
}

export type PrivateCosControllerPhase =
  | "feature_disabled"
  | "room_verify"
  | "event_read"
  | "greeting_device_mismatch"
  | "identity_provider"
  | "session_provider"
  | "rpc_call"
  | "response_validate"
  | "unknown";

function failDetails(error: unknown): { status: 400 | 403 | 404 | 409 | 503; code: string } {
  const rawStatus = error instanceof CompanyAIHandlerError ? error.status
    : object(error) && error.code === "PT409" ? 409
      : object(error) && typeof error.status === "number" ? error.status : 503;
  const status = ([400, 403, 404, 409].includes(rawStatus) ? rawStatus : 503) as 400 | 403 | 404 | 409 | 503;
  const code = error instanceof CompanyAIHandlerError ? error.code
    : ({ 400: "invalid", 403: "denied", 404: "not_found", 409: "conflict", 503: "unavailable" } as const)[status];
  return { status, code };
}

export function companyPrivateCosController(
  rpc: CompanyAIRpc,
  events: CompanyPrivateCosEventReader,
  enabled: () => boolean,
  identity?: {
    issuer: string;
    agentUser(username: string, displayName?: string): Promise<{ id: string; matrixUser: string }>;
    session(action: "create" | "rotate" | "revoke", binding: unknown): Promise<unknown>;
    userStatus?(binding: { issuer: string; masUser: string }): Promise<"active" | "locked" | "deactivated">;
    userProfile?(matrixUser:string): Promise<{displayName:string|null}>;
    userMatrixId?(binding: { issuer: string; masUser: string }): Promise<string>;
  },
  report: MatrixDiagnostics = consoleDiagnostics,
) {
  return async (request: Request, path: readonly string[]): Promise<Response> => {
    let operation = "unknown";
    let phase: PrivateCosControllerPhase = "unknown";
    try {
      if (path.length === 3 && path[0] === "executors" && ["native", "home", "recovery", "presentation-cleanup"].includes(path[2] ?? "")) {
        return companyAgentNativeController(rpc, enabled)(request, path);
      }
      if (path.length === 0) {
        operation = "capability";
        const url = new URL(request.url);
        if (!enabled()) return companyAIReply({ schemaVersion: 1, error: { code: "not_found" } }, 404);
        if (request.method !== "GET" || url.search || (await request.text()).length !== 0) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        return companyAIReply(COMPANY_PRIVATE_COS_CAPABILITY_BODY);
      }
      if (path.length === 1 && path[0] === "work") operation = "work";
      else if (path.length === 3 && path[0] === "executors" && RESOURCES.has(path[2] ?? "")) operation = path[2]!;
      if (!enabled()) {
        phase = "feature_disabled";
        throw new CompanyAIHandlerError(503, "unavailable");
      }
      const { controller, digest } = companyAIControllerCredentials(request);
      const url = new URL(request.url);
      if (path.length === 1 && path[0] === "work") {
        if (request.method !== "GET" || [...url.searchParams.keys()].some(key => key !== "cursor")
          || url.searchParams.getAll("cursor").length > 1 || (await request.text()).length !== 0) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const cursor = url.searchParams.get("cursor");
        if (cursor !== null && !UUID.test(cursor)) throw new CompanyAIHandlerError(400, "invalid");
        phase = "rpc_call";
        const page = await rpc("company_private_cos_work", {
          p_controller: controller, p_credential_digest: digest, p_cursor: cursor,
        });
        phase = "response_validate";
        const parsed = CompanyPrivateCosWorkPageSchema.safeParse(page);
        if (!parsed.success) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(parsed.data);
      }
      if (request.method !== "POST" || url.search || path.length !== 3 || path[0] !== "executors"
        || !UUID.test(path[1] ?? "") || !RESOURCES.has(path[2] ?? "")
        || ["x-atum-company", "x-atum-member", "x-atum-owner", "x-atum-payer", "x-atum-room"]
          .some(header => request.headers.has(header))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const input = await companyAIBody(request, 16_790_000);
      // These callbacks use the existing JSON envelope; SQL owns exact shapes
      // and current-attempt authorization. Keep the additive selector intact.
      if (Object.hasOwn(input, "nativeAttempt")
        && !CompanyAINativeAttemptSchema.safeParse(input.nativeAttempt).success) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const executorId = path[1]!;
      const resource = path[2]!;
      operation = resource;
      if (hasForbidden(input, new Set(["purge", "erase", "erasure"].includes(resource) ? ["homeId"] : []))) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      let raw: unknown;
      if (resource === "identity") {
        if (!identity || input.schemaVersion !== 1 || !UUID.test(String(input.membershipIncarnation ?? ""))
          || Object.keys(input).length !== 2) throw new CompanyAIHandlerError(400, "invalid");
        phase = "rpc_call";
        const plan = await rpc("company_private_cos_identity_plan", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId, p_input: input,
        });
        phase = "response_validate";
        if (!object(plan) || typeof plan.username !== "string" || plan.executorId !== executorId
          || plan.membershipIncarnation !== input.membershipIncarnation) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        if (plan.state === "existing") {
          raw = { schemaVersion: 1, membershipIncarnation: plan.membershipIncarnation,
            executorId, agentPrincipal: plan.agentPrincipal, homeId: plan.homeId,
            issuer: plan._issuer, masUser: plan._masUser, matrixUser: plan._matrixUser, state: "existing" };
        } else if (plan.state === "recover") {
          if (!identity.userStatus || !identity.userMatrixId || typeof plan._issuer !== "string"
            || typeof plan._masUser !== "string" || typeof plan._matrixUser !== "string") {
            throw new CompanyAIHandlerError(503, "unavailable");
          }
          const providerIdentity = { issuer: plan._issuer, masUser: plan._masUser };
          phase = "identity_provider";
          if (await identity.userStatus(providerIdentity) !== "active"
            || await identity.userMatrixId(providerIdentity) !== plan._matrixUser) {
            throw new CompanyAIHandlerError(503, "unavailable");
          }
          phase = "rpc_call";
          raw = await rpc("company_private_cos_identity_recover", {
            p_controller: controller, p_credential_digest: digest, p_executor: executorId,
            p_input: { schemaVersion: 1, membershipIncarnation: input.membershipIncarnation,
              issuer: plan._issuer, masUser: plan._masUser, matrixUser: plan._matrixUser },
          });
        } else {
          if (plan.state !== "provision") throw new CompanyAIHandlerError(503, "unavailable");
          phase = "identity_provider";
          const user = await identity.agentUser(plan.username, typeof plan.displayName === "string" ? plan.displayName : "Chief of Staff");
          phase = "rpc_call";
          raw = await rpc("company_private_cos_identity_provisioned", {
            p_controller: controller, p_credential_digest: digest, p_executor: executorId,
            p_input: { schemaVersion: 1, membershipIncarnation: input.membershipIncarnation,
              issuer: identity.issuer, masUser: user.id, matrixUser: user.matrixUser },
          });
        }
      } else if (resource === "room-plan") {
        if (input.schemaVersion !== 1 || !UUID.test(String(input.membershipIncarnation ?? ""))
          || !exact(input, ["schemaVersion", "membershipIncarnation"])) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        phase = "rpc_call";
        raw = await rpc("company_private_cos_room_plan", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId, p_input: input,
        });
        phase = "response_validate";
        if (!object(raw) || !exact(raw, ["schemaVersion", "attemptId", "companyId",
          "membershipIncarnation", "executorId", "classification", "roomType", "preset", "direct",
          "encrypted", "historyVisibility", "joinRule", "guestAccess", "invitePower", "participants",
          "roomVersion", "managerPower", "participantPower", "managerLeaves", "powerLevels",
          "state", "roomId", "roomName", "marker", "manager"])
          || raw.schemaVersion !== 1 || !UUID.test(String(raw.attemptId ?? ""))
          || !UUID.test(String(raw.companyId ?? "")) || raw.membershipIncarnation !== input.membershipIncarnation
          || raw.executorId !== executorId || raw.classification !== "company_private_cos"
          || !["create", "bound", "ready"].includes(String(raw.state))
          || (raw.state === "create") !== (raw.roomId === null)
          || raw.roomId !== null && (typeof raw.roomId !== "string" || !/^![!-9;-~]{1,255}:[!-~]{1,255}$/u.test(raw.roomId))
          || raw.roomType !== "io.atum.assistant" || raw.roomVersion !== "11"
          || raw.roomName !== "Chief of Staff" || raw.preset !== "private_chat" || raw.direct !== true
          || raw.encrypted !== false || raw.historyVisibility !== "joined" || raw.joinRule !== "invite"
          || raw.guestAccess !== "forbidden" || raw.managerPower !== 100 || raw.participantPower !== 0
          || raw.invitePower !== 100 || raw.managerLeaves !== true || !Array.isArray(raw.participants)
          || raw.participants.length !== 2 || !object(raw.participants[0]) || !object(raw.participants[1])
          || !exact(raw.participants[0], ["role", "userId"]) || !exact(raw.participants[1], ["role", "userId"])
          || raw.participants[0].role !== "member" || raw.participants[1].role !== "agent"
          || !MATRIX_USER.test(String(raw.participants[0].userId ?? ""))
          || !MATRIX_USER.test(String(raw.participants[1].userId ?? ""))
          || raw.participants[0].userId === raw.participants[1].userId || !object(raw.marker)
          || !exact(raw.marker, ["type", "stateKey", "content"])
          || raw.marker.type !== "io.atum.company_private_cos" || raw.marker.stateKey !== ""
          || !object(raw.marker.content) || !exact(raw.marker.content,
            ["v", "classification", "companyId", "membershipIncarnation", "executorId", "attemptId"])
          || raw.marker.content.v !== 1 || raw.marker.content.classification !== "company_private_cos"
          || raw.marker.content.companyId !== raw.companyId
          || raw.marker.content.membershipIncarnation !== raw.membershipIncarnation
          || raw.marker.content.executorId !== executorId || raw.marker.content.attemptId !== raw.attemptId
          || !object(raw.manager)
          || !exact(raw.manager, ["executorId", "userId", "assignmentEpoch"])
          || !UUID.test(String(raw.manager.executorId ?? ""))
          || !MATRIX_USER.test(String(raw.manager.userId ?? ""))
          || raw.participants.map(participant => object(participant) ? participant.userId : null)
            .includes(raw.manager.userId)
          || !privateCosPowerLevels(raw.powerLevels, raw.manager.userId,
            raw.participants[0].userId, raw.participants[1].userId)
          || !Number.isSafeInteger(raw.manager.assignmentEpoch) || Number(raw.manager.assignmentEpoch) < 1) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
      } else if (resource === "room") {
        if (!object(input) || typeof input.matrixUser!=="string") throw new CompanyAIHandlerError(400,"invalid");
        const named=Boolean(identity?.userProfile); // The Shell just set this provisioning name; no profile read-back.
        phase = "rpc_call";
        raw = await rpc(named ? "company_private_cos_identity_bound_named" : "company_private_cos_identity_bound", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId, p_input: input,
          ...(named ? {p_display_name:"Chief of Staff"} : {}),
        });
        phase = "response_validate";
        if (object(raw) && Object.hasOwn(raw,"_handle")) {
          if (raw._handle!==null && (!object(raw._handle) || typeof raw._handle.handle!=="string" || !/^[a-z][a-z0-9_]{2,31}$/u.test(raw._handle.handle)
            || !Number.isSafeInteger(raw._handle.generation) || Number(raw._handle.generation)<1)) throw new CompanyAIHandlerError(503,"unavailable");
          const {_handle: _assigned,...view}=raw;
          raw=view;
        }
      } else if (resource === "lease") {
        const parsed = CompanyAILeaseRequestSchema.safeParse(input);
        if (!parsed.success) throw new CompanyAIHandlerError(400, "invalid");
        phase = "rpc_call";
        raw = await rpc("company_private_cos_lifecycle", { p_controller: controller,
          p_credential_digest: digest, p_executor: executorId, p_resource: "lease", p_input: parsed.data });
        phase = "response_validate";
        if (!CompanyAILeaseResponseSchema.safeParse(raw).success) throw new CompanyAIHandlerError(503, "unavailable");
      } else if (resource === "custody") {
        const parsed = CompanyAICustodyRequestSchema.safeParse(input);
        if (!parsed.success) throw new CompanyAIHandlerError(400, "invalid");
        phase = "rpc_call";
        raw = await rpc("company_private_cos_lifecycle", { p_controller: controller,
          p_credential_digest: digest, p_executor: executorId, p_resource: "custody", p_input: parsed.data });
        phase = "response_validate";
        if (!CompanyAICustodyResponseSchema.safeParse(raw).success) throw new CompanyAIHandlerError(503, "unavailable");
      } else if (resource === "session") {
        if (!identity) {
          phase = "feature_disabled";
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        const parsed = CompanyAISessionRequestSchema.safeParse(input);
        if (!parsed.success) throw new CompanyAIHandlerError(400, "invalid");
        phase = "rpc_call";
        const mode = await rpc("company_private_cos_session_mode", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId,
        });
        phase = "response_validate";
        if (!object(mode) || mode.schemaVersion !== 1 || !["create", "rotate"].includes(String(mode.operation))) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        const operation = mode.operation as "create" | "rotate";
        const sessionInput = { ...parsed.data, operation };
        const rotate = operation === "rotate";
        phase = "rpc_call";
        const begun = rotate
          ? await rpc("company_private_cos_session_rotate_begin", { p_controller: controller,
            p_credential_digest: digest, p_executor: executorId, p_input: sessionInput })
          : await rpc("company_private_cos_lifecycle", { p_controller: controller,
            p_credential_digest: digest, p_executor: executorId, p_resource: "session_begin", p_input: sessionInput });
        phase = "response_validate";
        if (!object(begun) || !UUID.test(String(begun.operationId ?? "")) || begun.providerAllowed !== true
          || !object(begun.binding) || typeof begun._masUser !== "string" || typeof begun._issuer !== "string") {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        const issuedAtMs = Date.now();
        const retain = () => rpc("company_private_cos_session_retain", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId,
          p_input: { schemaVersion: 1, operationId: begun.operationId,
            sessionId: begun._sessionId, stale: false },
        });
        const abandon = () => rpc("company_private_cos_lifecycle", { p_controller: controller,
          p_credential_digest: digest, p_executor: executorId, p_resource: "session_abandon",
          p_input: { operationId: begun.operationId } });
        let provider: unknown;
        phase = "session_provider";
        try {
          provider = await identity.session(operation, { kind: "company_private_cos",
            issuer: begun._issuer, masUser: begun._masUser, executorId,
            userId: begun.binding.agentUserId, deviceId: begun.deviceId,
            operationId: begun.operationId, ...(begun._sessionId ? { sessionId: begun._sessionId } : {}) });
        } catch (error) {
          await (rotate && typeof begun._sessionId === "string" ? retain() : abandon()).catch(() => undefined);
          throw error;
        }
        phase = "response_validate";
        const data = object(provider) && object(provider.data) ? provider.data : null;
        const attributes = data && object(data.attributes) ? data.attributes : null;
        const expiresAtMs = typeof attributes?.expires_at === "string" ? Date.parse(attributes.expires_at) : Number.NaN;
        if (typeof data?.id !== "string" || rotate && data.id !== begun._sessionId
          || typeof attributes?.access_token !== "string"
          || attributes.access_token.length < 32 || !Number.isSafeInteger(expiresAtMs) || expiresAtMs <= issuedAtMs) {
          await (rotate && typeof begun._sessionId === "string" ? retain() : abandon()).catch(() => undefined);
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        phase = "rpc_call";
        try {
          await rpc("company_private_cos_lifecycle", { p_controller: controller,
            p_credential_digest: digest, p_executor: executorId, p_resource: "session_commit",
            p_input: { operationId: begun.operationId, sessionId: data.id,
              expiresAt: new Date(expiresAtMs).toISOString(), holderId: sessionInput.holderId,
              leaseToken: sessionInput.leaseToken } });
        } catch (error) {
          await (rotate && typeof begun._sessionId === "string" ? retain() : abandon()).catch(() => undefined);
          throw error;
        }
        phase = "response_validate";
        raw = { schemaVersion: 1, state: "active", executorId,
          agentUserId: begun.binding.agentUserId, deviceId: begun.deviceId,
          assignmentEpoch: sessionInput.assignmentEpoch, homeEpoch: sessionInput.homeEpoch,
          storeGeneration: sessionInput.storeGeneration, accessToken: attributes.access_token,
          issuedAtMs, expiresAtMs };
        if (!CompanyAISessionResponseSchema.safeParse(raw).success) throw new CompanyAIHandlerError(503, "unavailable");
      } else if (resource === "teardown") {
        if (!identity || input.schemaVersion !== 1 || !UUID.test(String(input.membershipIncarnation ?? ""))
          || !exact(input, ["schemaVersion", "membershipIncarnation"])) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        phase = "rpc_call";
        const plan = await rpc("company_private_cos_teardown_plan", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId, p_input: input,
        });
        phase = "response_validate";
        if (!object(plan) || plan.schemaVersion !== 1 || plan.executorId !== executorId
          || plan.membershipIncarnation !== input.membershipIncarnation
          || !["revoking", "complete"].includes(String(plan.state))
          || typeof plan.providerAllowed !== "boolean") throw new CompanyAIHandlerError(503, "unavailable");
        if (plan.providerAllowed) {
          if (plan.state !== "revoking" || typeof plan._sessionId !== "string") {
            throw new CompanyAIHandlerError(503, "unavailable");
          }
          phase = "session_provider";
          await identity.session("revoke", { sessionId: plan._sessionId });
          phase = "rpc_call";
          raw = await rpc("company_private_cos_teardown_complete", {
            p_controller: controller, p_credential_digest: digest, p_executor: executorId,
            p_input: { schemaVersion: 1, membershipIncarnation: input.membershipIncarnation,
              sessionId: plan._sessionId },
          });
        } else {
          raw = { schemaVersion: 1, membershipIncarnation: plan.membershipIncarnation,
            executorId, state: "complete" };
        }
      } else if (resource === "intake") {
        if (input.schemaVersion !== 1 || !UUID.test(String(input.requestId ?? ""))
          || input.executorId !== executorId || typeof input.roomId !== "string"
          || typeof input.eventId !== "string" || Object.keys(input).length !== 5) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        phase = "event_read";
        const verified = await events.read({ executorId, roomId: input.roomId,
          eventId: input.eventId, controller, credentialDigest: digest });
        phase = "rpc_call";
        raw = await rpc("company_private_cos_intake", {
          p_controller: controller, p_credential_digest: digest, p_input: input,
          p_verified_event: verified,
        });
      } else if (resource === "greeting") {
        phase = "room_verify";
        await events.room({ executorId, controller, credentialDigest: digest });
        phase = "rpc_call";
        // 0625: answered from the greeting row, never from a stored receipt. Same request body.
        raw = await rpc("company_private_cos_greeting_claim", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId, p_input: input,
        });
        if (object(raw) && Object.hasOwn(raw, "_deviceMismatch")) {
          const { _deviceMismatch: _signal, ...view } = raw;
          raw = view;
          try { report("atum_private_cos_controller_failure", { route: "company-private-cos", operation,
            phase: "greeting_device_mismatch", status: 200, code: "not_claimed" }); } catch { /* never changes the outcome */ }
        }
      } else if (resource === "published" && Object.hasOwn(input, "intentId")) {
        // A welcome is recorded only for the exact event the Shell itself read. The facts travel
        // beside the acknowledgement, never inside its fingerprinted body; SQL is the judge.
        phase = "event_read";
        const verified = await events.welcome({ executorId, eventId: String(input.publishedEventId),
          controller, credentialDigest: digest });
        phase = "rpc_call";
        raw = await rpc("company_private_cos_greeting_published", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId, p_input: input,
          p_verified_event: verified,
        });
      } else {
        phase = "rpc_call";
        raw = await rpc("company_private_cos_controller", {
          p_controller: controller, p_credential_digest: digest, p_executor: executorId,
          p_resource: resource, p_input: input,
        });
      }
      phase = "response_validate";
      if (!object(raw)) throw new CompanyAIHandlerError(503, "unavailable");
      if (resource === "identity") {
        if (!object(raw) || raw.schemaVersion !== 1 || raw.executorId !== executorId
          || !UUID.test(String(raw.membershipIncarnation ?? ""))) throw new CompanyAIHandlerError(503, "unavailable");
      } else if (["lease", "session", "custody"].includes(resource)) {
        // Strict schemas were checked above.
      } else if (resource === "teardown") {
        if (raw.schemaVersion !== 1 || raw.executorId !== executorId || raw.state !== "complete"
          || !UUID.test(String(raw.membershipIncarnation ?? ""))) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
      } else if (resource === "intake") {
        if (raw.schemaVersion !== 1 || !["queued", "duplicate"].includes(String(raw.state))
          || !UUID.test(String(raw.taskId ?? "")) || typeof raw.seq !== "number") {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
      } else if (!["room", "room-plan"].includes(resource)) {
        if (raw.schemaVersion !== 1 || raw.executorId !== executorId || raw.resource !== resource
          || !UUID.test(String(raw.requestId ?? ""))
          || resource !== "greeting" && raw.accepted !== true) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
      }
      return companyAIReply(raw);
    } catch (error) {
      const { status, code } = failDetails(error);
      if (status === 503) {
        try {
          report("atum_private_cos_controller_failure", {
            route: "company-private-cos",
            operation,
            phase,
            status: 503,
            code: code === "unavailable" ? "unavailable" : "internal",
            reason: unavailableReasonOf(error),
          });
        } catch { /* diagnostics never change the outcome */ }
      }
      return companyAIReply({ schemaVersion: 1, error: { code } }, status);
    }
  };
}

export function companyPrivateCosProfileDigest(value: unknown): string {
  return createHash("sha256").update(JSON.stringify(value), "utf8").digest("hex");
}
