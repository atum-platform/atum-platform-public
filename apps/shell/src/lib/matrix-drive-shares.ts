import "server-only";
import { createHash, randomBytes } from "node:crypto";
import { z } from "zod";
import {
  DriveShareConfirmRequestSchema, DriveShareConfirmResponseSchema, DriveShareErrorSchema,
  DriveShareListResponseSchema, DriveShareOpenRequestSchema, DriveShareOpenResponseSchema,
  DriveSharePrepareRequestSchema, DriveSharePrepareResponseSchema, DriveShareReceiptSchema,
  DriveShareRevokeRequestSchema, DriveShareRevokeResponseSchema,
  IDENTITY_FORWARD_WIRE, IDENTITY_FORWARD_WIRE_HEADER,
} from "@atum/protocol";
import {
  boundedJson, introspectedRequestIdentity, MatrixAuthorityError, nativeDomainAdmission,
  type MasAuthority, type Rpc,
} from "./matrix-authority";
import { matrixHumanUserRecorder } from "./matrix-human-user";
import { NO_STORE_REFERRER_HEADERS, bearerToken, isPlainObject as object } from "./http-guards";

const id = DriveShareOpenRequestSchema.shape.grantId;
const digest = (value: string) => createHash("sha256").update(value).digest("hex");
const itemSchema = DriveShareOpenResponseSchema.shape.item.omit({ kind: true });
const listSchema = z.object({
  role: z.enum(["grantor", "recipient"]),
  limit: z.string().regex(/^(?:[1-9][0-9]?|100)$/u).default("50").transform(Number),
  cursor: id.optional(),
}).strict();

export interface DriveShareStorageConfig { endpoint: URL; key: string }
export function driveShareStorageConfig(env: NodeJS.ProcessEnv): DriveShareStorageConfig | undefined {
  if (env.ATUM_IDENTITY_FORWARD_ENABLED !== "true" || !env.ATUM_DRIVE_SHARE_METADATA_KEY
      || !/^[A-Za-z0-9_-]{43,128}$/u.test(env.ATUM_DRIVE_SHARE_METADATA_KEY)) return;
  try {
    const origin = new URL(env.ATUM_DRIVE_SHARE_ORIGIN ?? "");
    if (origin.protocol !== "https:" || origin.username || origin.password || origin.pathname !== "/" || origin.search || origin.hash) return;
    return { endpoint: new URL("/atum/drive-shares/internal/stat", origin), key: env.ATUM_DRIVE_SHARE_METADATA_KEY };
  } catch { return; }
}

function reply(body: unknown, status = 200, enabled = true, retryAfter?: number) {
  return Response.json(body, { status, headers: {
    ...NO_STORE_REFERRER_HEADERS,
    ...(enabled ? { [IDENTITY_FORWARD_WIRE_HEADER]: IDENTITY_FORWARD_WIRE } : {}),
    ...(retryAfter === undefined ? {} : { "Retry-After": String(retryAfter) }),
  } });
}

export const forwardDisabled = () =>
  reply({ schemaVersion: 1, error: "matrix_503", reason: "provider_unavailable" }, 503, false);

function refusal(status: number, reason?: string) {
  return reply({ schemaVersion: 1, error: `matrix_${status}`, reason }, status);
}

function settle(value: unknown, schema: z.ZodTypeAny) {
  const failure = DriveShareErrorSchema.safeParse(value);
  if (failure.success)
    return reply(failure.data, Number(failure.data.error.slice(-3)), true, failure.data.retryAfterSeconds);
  if (object(value) && value.schemaVersion === 1 && ["matrix_400", "matrix_409"].includes(String(value.error)))
    return refusal(Number(String(value.error).slice(-3)));
  const parsed = schema.safeParse(value);
  return parsed.success ? reply(parsed.data) : refusal(503, "provider_unavailable");
}

/** Synapse admin room state is current. Event context proves room, event and sender separately. */
async function roomEvidence(mas: MasAuthority, roomId: string, eventId?: string) {
  if (!mas.synapseRoomState || eventId && !mas.synapseRoomEvent) throw new MatrixAuthorityError(503);
  const [snapshot, context] = await Promise.all([
    mas.synapseRoomState(roomId),
    eventId && mas.synapseRoomEvent!(roomId, eventId),
  ]);
  if (snapshot !== null && (!object(snapshot) || !Array.isArray(snapshot.state))) throw new MatrixAuthorityError(503);
  const state: unknown[] = snapshot === null ? [] : (snapshot as { state: unknown[] }).state;
  const validState = state.filter(raw => object(raw) && typeof raw.type === "string"
    && typeof raw.state_key === "string" && object(raw.content)) as Record<string, unknown>[];
  if (state.length !== validState.length) throw new MatrixAuthorityError(503);
  const rules = validState.filter(raw => raw.type === "m.room.join_rules" && raw.state_key === "");
  const rule = rules[0];
  const members = validState.filter(raw => raw.type === "m.room.member"
    && object(raw.content) && raw.content.membership === "join").map(raw => raw.state_key);
  const event = object(context) && object(context.event) ? context.event : {};
  return {
    roomId, members,
    private: rules.length === 1 && object(rule) && object(rule.content) && rule.content.join_rule === "invite",
    ...(event.event_id === eventId && event.room_id === roomId && event.state_key === undefined
      && ["m.room.message", "m.room.encrypted"].includes(String(event.type))
      ? { eventId, sender: event.sender } : {}),
  };
}

/**
 * Checks that need no configuration, so authentication precedes any feature flag: a cookie or
 * forged principal header is refused, then a missing bearer, then a missing wire marker.
 */
export function driveShareEarlyRefusal(request: Request) {
  if (request.headers.has("cookie") || request.headers.has("x-atum-principal")) return refusal(403);
  if (!bearerToken(request)) return refusal(401);
  if (request.headers.get(IDENTITY_FORWARD_WIRE_HEADER) !== IDENTITY_FORWARD_WIRE) return refusal(400);
}

type Route = "list" | "read" | "prepare" | "confirm" | "open" | "revoke";
interface DriveShareDependencies {
  rpc: Rpc;
  mas: MasAuthority;
  admission: ReturnType<typeof nativeDomainAdmission>;
  storage: DriveShareStorageConfig;
  fetch?: typeof fetch;
}

export function matrixDriveShares({ rpc, mas, admission, storage, fetch: requestImpl = (...args) => fetch(...args) }: DriveShareDependencies) {
  const recordHuman = matrixHumanUserRecorder(rpc, mas);
  const stat = async (scope: unknown) => {
    const response = await requestImpl(storage.endpoint, {
      method: "POST", redirect: "error", cache: "no-store", credentials: "omit",
      signal: AbortSignal.timeout(10_000), body: JSON.stringify(scope),
      headers: { authorization: `Bearer ${storage.key}`, "content-type": "application/json" },
    });
    if (response.status === 404) { await response.body?.cancel(); return null; }
    if (!response.ok) { await response.body?.cancel(); throw new MatrixAuthorityError(503); }
    const parsed = itemSchema.safeParse(await boundedJson(response, 8192).catch(() => null));
    if (!parsed.success) throw new MatrixAuthorityError(503);
    return parsed.data;
  };
  return async (request: Request, route: Route, grantId?: string): Promise<Response> => {
    try {
      const early = driveShareEarlyRefusal(request);
      if (early) return early;
      const token = bearerToken(request)!;
      const identity = introspectedRequestIdentity(await mas.introspect(token), admission, token,
        request.headers.get("x-atum-matrix-authorization"));
      const url = new URL(request.url);
      if (route !== "list" && url.search || grantId !== undefined && !id.safeParse(grantId).success) return refusal(400);
      const subject = { p_issuer: identity.issuer, p_subject: identity.subject };
      const grant = { ...subject, p_grant: grantId };
      if (route === "list") {
        if (new Set(url.searchParams.keys()).size !== url.searchParams.size) return refusal(400);
        const query = listSchema.safeParse(Object.fromEntries(url.searchParams));
        if (!query.success) return refusal(400);
        const { role, limit, cursor } = query.data;
        return settle(await rpc("drive_share_list_for_subject", { ...subject, p_role: role, p_limit: limit, p_cursor: cursor ?? null }),
          DriveShareListResponseSchema);
      }
      if (route === "read") return settle(await rpc("drive_share_read_for_subject", grant), DriveShareReceiptSchema);
      const body: unknown = await boundedJson(request, 8192);
      if (route === "prepare") {
        const parsed = DriveSharePrepareRequestSchema.safeParse(body);
        if (!parsed.success) return refusal(400);
        const p_input = parsed.data;
        const args = { ...subject, p_input };
        let initial = await rpc("drive_share_prepare_for_subject", { ...args, p_evidence: null });
        if (initial?.needsHumanRecord === true) {
          if (!id.safeParse(initial.actorPrincipal).success) return refusal(503, "provider_unavailable");
          await recordHuman({ ...identity, principal: initial.actorPrincipal });
          initial = await rpc("drive_share_prepare", { p_actor: initial.actorPrincipal, p_input, p_evidence: null });
        }
        if (!initial?.storageScope) return settle(initial, DriveSharePrepareResponseSchema);
        const [evidence, item] = await Promise.all([roomEvidence(mas, p_input.roomId), stat(initial.storageScope)]);
        if (!item) return refusal(404, "item_unavailable");
        return settle(await rpc("drive_share_prepare_for_subject", { ...args, p_evidence: { ...evidence, name: item.name } }),
          DriveSharePrepareResponseSchema);
      }
      if (!object(body) || body.grantId !== grantId) return refusal(400);
      if (route === "confirm") {
        const parsed = DriveShareConfirmRequestSchema.safeParse(body);
        if (!parsed.success) return refusal(400);
        const args = { ...grant, p_input: parsed.data };
        const initial = await rpc("drive_share_confirm_for_subject", { ...args, p_evidence: null });
        if (initial?.verifyDelivery !== true) return settle(initial, DriveShareConfirmResponseSchema);
        const evidence = await roomEvidence(mas, parsed.data.roomId, parsed.data.eventId);
        return settle(await rpc("drive_share_confirm_for_subject", { ...args, p_evidence: evidence }), DriveShareConfirmResponseSchema);
      }
      if (route === "revoke") {
        const parsed = DriveShareRevokeRequestSchema.safeParse(body);
        if (!parsed.success) return refusal(400);
        return settle(await rpc("drive_share_revoke_for_subject", { ...grant, p_request: parsed.data.requestId }), DriveShareRevokeResponseSchema);
      }
      if (!DriveShareOpenRequestSchema.safeParse(body).success) return refusal(400);
      const initial = await rpc("drive_share_open_for_subject", { ...grant, p_token_digest: null, p_session_digest: null, p_item: null });
      if (!initial?.storageScope) return settle(initial, DriveShareOpenResponseSchema);
      const item = await stat(initial.storageScope);
      if (!item) return refusal(404, "item_unavailable");
      const value = randomBytes(32).toString("base64url");
      const result = await rpc("drive_share_open_for_subject", { ...grant, p_token_digest: digest(value), p_session_digest: digest(token), p_item: item });
      if (result?.state !== "ready") return settle(result, DriveShareOpenResponseSchema);
      const { issuedAtMs, expiresAtMs, ...rest } = result;
      return settle({ ...rest, streamGrant: { value, issuedAtMs, expiresAtMs } }, DriveShareOpenResponseSchema);
    } catch (error) {
      if (error instanceof MatrixAuthorityError && [400, 401, 403].includes(error.status)) return refusal(error.status);
      return refusal(503, "provider_unavailable");
    }
  };
}
