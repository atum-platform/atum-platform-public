import {
  CHAT_MEMORY_ERROR_STATUS,
  CHAT_MEMORY_VERSION,
  ChatMemoryErrorResponseSchema,
  ChatMemoryGetQuerySchema,
  ChatMemoryIneligibleReasonSchema,
  ChatMemoryListResponseSchema,
  ChatMemoryPutRequestSchema,
  ChatMemoryRoomResponseSchema,
  ChatMemoryRoomSchema,
  type ChatMemoryErrorCode,
  type ChatMemoryErrorResponse,
  type ChatMemoryIneligibleReason,
  type ChatMemoryRoom,
} from "@atum/protocol";
import { readBoundedJson as readBoundedJsonBody } from "./http-body.ts";
import {
  NO_STORE_REFERRER_HEADERS,
  UUID_LOWER_RE,
  bearerToken,
  findForbiddenHeader,
  isMissingAdmittedRpcError,
  isPlainObject,
  noStoreJson,
  resolveMatrixTransport,
  validIntrospectedAccessToken,
} from "./http-guards.ts";
import {
  applyMatrixEligibilityOverlay,
  parseChatMemoryListPayload,
  probeRoomStreamBoundary,
  verifyOwnerMatrixRooms,
  type MatrixRoomVerification,
} from "./chat-memory-shared.ts";
import { chatViewSessions, type ChatViewOwner } from "./chat-view-session.ts";
import {
  introspectedRequestIdentity,
  MatrixAuthorityError,
  nativeDomainAdmission,
  type MasAuthority,
  type MatrixAuthorityConfig,
  type MatrixDiagnostics,
  type Rpc,
} from "./matrix-authority.ts";

const UUID_RE = UUID_LOWER_RE;
const MAX_BODY_BYTES = 16_384;
const RESPONSE_HEADERS = NO_STORE_REFERRER_HEADERS;

export type ChatMemoryAdmissionConfig = Pick<
  MatrixAuthorityConfig,
  "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId" | "macCombinedClientId"
>;

export interface MatrixChatMemoryDeps {
  config: ChatMemoryAdmissionConfig;
  mas: Pick<MasAuthority, "introspect" | "session" | "userMatrixId">;
  rpc: Rpc;
  enabled?: () => boolean;
  homeserverUrl: () => string | undefined;
  fetch?: typeof fetch;
  now?: () => number;
  report?: MatrixDiagnostics;
}

const isRecord = isPlainObject;
const jsonResponse = (body: unknown, status = 200): Response => noStoreJson(body, status, RESPONSE_HEADERS);

export function chatMemoryErrorResponse(
  code: Exclude<ChatMemoryErrorCode, "generation_conflict" | "ineligible">,
): Response;
export function chatMemoryErrorResponse(
  code: "generation_conflict",
  extra: { room: ChatMemoryRoom },
): Response;
export function chatMemoryErrorResponse(
  code: "ineligible",
  extra: { reason: ChatMemoryIneligibleReason; room?: ChatMemoryRoom },
): Response;
export function chatMemoryErrorResponse(
  code: ChatMemoryErrorCode,
  extra?: { room?: ChatMemoryRoom; reason?: ChatMemoryIneligibleReason },
): Response {
  let payload: ChatMemoryErrorResponse;
  if (code === "generation_conflict") {
    if (!extra?.room) return jsonResponse({ error: "unavailable" }, 503);
    payload = { error: "generation_conflict", room: extra.room };
  } else if (code === "ineligible") {
    if (!extra?.reason) return jsonResponse({ error: "unavailable" }, 503);
    payload = extra.room
      ? { error: "ineligible", reason: extra.reason, room: extra.room }
      : { error: "ineligible", reason: extra.reason };
  } else {
    payload = { error: code };
  }
  const checked = ChatMemoryErrorResponseSchema.safeParse(payload);
  if (!checked.success) return jsonResponse({ error: "unavailable" }, 503);
  return jsonResponse(checked.data, CHAT_MEMORY_ERROR_STATUS[code]);
}

async function readBoundedJson(request: Request, maxBytes: number): Promise<unknown> {
  try {
    return await readBoundedJsonBody(request, maxBytes, {
      checkContentLength: "decimal",
      requireBody: true,
      requireNonEmpty: true,
    });
  } catch {
    throw new MatrixAuthorityError(400);
  }
}

function parseStrictGetQuery(url: URL): { roomId?: string | undefined } | null {
  const out: Record<string, string> = {};
  for (const [key, value] of url.searchParams.entries()) {
    if (Object.prototype.hasOwnProperty.call(out, key)) return null;
    out[key] = value;
  }
  const parsed = ChatMemoryGetQuerySchema.safeParse(out);
  return parsed.success ? parsed.data : null;
}

/**
 * REQ-AGENT-INCOGNITO-01 Wave P2a — Shell Owner Route (`atum.chat-memory/1`).
 *
 * Implements:
 * - `GET /api/matrix/v1/chat-memory` (list)
 * - `GET /api/matrix/v1/chat-memory?roomId=<id>` (fresh single-room read, send authority)
 * - `PUT /api/matrix/v1/chat-memory` (ON, or two-phase OFF with live Synapse probe)
 *
 * Safe default OFF behind `ATUM_CHAT_MEMORY_ENABLED === "true"` (`503 unavailable`).
 */
export function matrixChatMemory(deps: MatrixChatMemoryDeps) {
  const enabled = deps.enabled ?? (() => process.env.ATUM_CHAT_MEMORY_ENABLED === "true");
  const now = deps.now ?? Date.now;
  const native = nativeDomainAdmission(deps.config);
  let sessions: { origin: string; value: ReturnType<typeof chatViewSessions> } | undefined;

  const sessionsFor = (origin: string) => {
    if (sessions?.origin !== origin) {
      sessions = {
        origin,
        value: chatViewSessions({
          mas: deps.mas,
          rpc: deps.rpc,
          homeserverUrl: origin,
          now,
          ...(deps.fetch ? { fetch: deps.fetch } : {}),
          ...(deps.report ? { report: deps.report } : {}),
        }),
      };
    }
    return sessions.value;
  };

  async function completeResumingRoom(
    http: ReturnType<ReturnType<typeof chatViewSessions>["http"]>,
    owner: ChatViewOwner,
    room: ChatMemoryRoom,
    verification: MatrixRoomVerification | undefined,
  ): Promise<{ room: ChatMemoryRoom; needsRefresh: boolean }> {
    if (room.state !== "resuming" || !verification?.ok) {
      return { room, needsRefresh: false };
    }
    const probe = await probeRoomStreamBoundary(http, room.roomId);
    if (!probe.ok) return { room, needsRefresh: false };
    let rawBoundary: unknown;
    try {
      rawBoundary = await deps.rpc("chat_memory_set_boundary", {
        p_owner: owner.principal,
        p_room_id: room.roomId,
        p_generation: room.generation,
        p_token: probe.token,
        p_position: probe.position,
      });
    } catch {
      // The write may have committed even if the response was lost.
      return { room, needsRefresh: true };
    }
    if (!isRecord(rawBoundary)) return { room, needsRefresh: true };
    if (rawBoundary.outcome === "ok" || rawBoundary.outcome === "generation_conflict") {
      const parsed = ChatMemoryRoomSchema.safeParse(rawBoundary.room);
      if (parsed.success) {
        return { room: parsed.data, needsRefresh: true };
      }
    }
    return { room, needsRefresh: true };
  }

  const parseOverlayRoom = (rawRoom: unknown, verification: MatrixRoomVerification | undefined): ChatMemoryRoom | null => {
    const parsed = ChatMemoryRoomSchema.safeParse(rawRoom);
    return parsed.success ? applyMatrixEligibilityOverlay(parsed.data, verification) : null;
  };
  const roomWireResponse = (room: ChatMemoryRoom): Response => {
    const wire = ChatMemoryRoomResponseSchema.safeParse(room);
    return wire.success ? jsonResponse(wire.data, 200) : chatMemoryErrorResponse("unavailable");
  };
  const listWireResponse = (revision: number, rooms: ChatMemoryRoom[]): Response => {
    const wire = ChatMemoryListResponseSchema.safeParse({ v: CHAT_MEMORY_VERSION, revision, rooms });
    return wire.success ? jsonResponse(wire.data, 200) : chatMemoryErrorResponse("unavailable");
  };

  return async (request: Request): Promise<Response> => {
    try {
      const origin = enabled() ? deps.homeserverUrl() : undefined;
      if (!origin) return chatMemoryErrorResponse("unavailable");
      if (request.method !== "GET" && request.method !== "PUT")
        return new Response(null, { status: 405, headers: { ...RESPONSE_HEADERS, Allow: "GET, PUT" } });
      if (findForbiddenHeader(request.headers)) return chatMemoryErrorResponse("not_owner_room");

      const token = bearerToken(request);
      if (!token) return chatMemoryErrorResponse("unauthorized");

      const introspected = validIntrospectedAccessToken(await deps.mas.introspect(token), native.issuer, now() / 1000);
      if (!introspected) return chatMemoryErrorResponse("unauthorized");
      if (!resolveMatrixTransport(deps.config, introspected.client_id)) return chatMemoryErrorResponse("not_owner_room");

      const identity = introspectedRequestIdentity(
        introspected, native, token, request.headers.get("x-atum-matrix-authorization"), now(),
      );

      const url = new URL(request.url);
      let getQuery: { roomId?: string | undefined } | undefined;
      let putInput: ReturnType<typeof ChatMemoryPutRequestSchema.safeParse> | undefined;
      if (request.method === "GET") {
        getQuery = parseStrictGetQuery(url) ?? undefined;
        if (!getQuery) return chatMemoryErrorResponse("invalid");
      } else {
        if (url.search || request.headers.get("content-type")?.split(";", 1)[0]?.trim().toLowerCase() !== "application/json")
          return chatMemoryErrorResponse("invalid");
        putInput = ChatMemoryPutRequestSchema.safeParse(await readBoundedJson(request, MAX_BODY_BYTES));
        if (!putInput.success) return chatMemoryErrorResponse("invalid");
      }

      // ── GET /api/matrix/v1/chat-memory (list): 0680 single-RPC with 42883/PGRST202 fallback ──
      if (request.method === "GET" && getQuery?.roomId === undefined) {
        let ownerPrincipal: string | null = null;
        let rawList: unknown;
        let usedAdmitted = false;
        try {
          const admitted = await deps.rpc("chat_memory_list_admitted", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
          });
          if (!isRecord(admitted) || typeof admitted.ownerPrincipal !== "string" || !UUID_RE.test(admitted.ownerPrincipal)) {
            return chatMemoryErrorResponse("unavailable");
          }
          ownerPrincipal = admitted.ownerPrincipal;
          rawList = admitted.result;
          usedAdmitted = true;
        } catch (error) {
          if (!isMissingAdmittedRpcError("chat_memory_list_admitted", error)) throw error;
        }
        if (!usedAdmitted) {
          const rawOwner = await deps.rpc("matrix_resolve_principal", { p_issuer: identity.issuer, p_subject: identity.subject });
          ownerPrincipal = isRecord(rawOwner) && typeof rawOwner.principal === "string" ? rawOwner.principal : null;
          if (!ownerPrincipal || !UUID_RE.test(ownerPrincipal)) return chatMemoryErrorResponse("unavailable");
          rawList = await deps.rpc("chat_memory_list", { p_owner: ownerPrincipal });
        }

        const owner: ChatViewOwner = { principal: ownerPrincipal!, issuer: identity.issuer, masUser: identity.subject };
        let payload = parseChatMemoryListPayload(rawList);
        if (!payload) return chatMemoryErrorResponse("unavailable");
        if (payload.rooms.length === 0) return listWireResponse(payload.revision, []);

        const http = sessionsFor(origin).http(owner);
        const verifications = await verifyOwnerMatrixRooms(http, payload.rooms.map((r) => r.roomId));
        if (!verifications) return chatMemoryErrorResponse("unavailable");
        const resumingRooms = payload.rooms.filter((room) => room.state === "resuming");
        let needsRefresh = false;
        if (resumingRooms.length > 0) {
          const concurrency = Math.min(4, resumingRooms.length);
          let nextIndex = 0;
          await Promise.all(Array.from({ length: concurrency }, async () => {
            while (nextIndex < resumingRooms.length) {
              const room = resumingRooms[nextIndex++]!;
              const outcome = await completeResumingRoom(http, owner, room, verifications.get(room.roomId));
              if (outcome.needsRefresh) needsRefresh = true;
            }
          }));
        }
        if (needsRefresh) {
          payload = parseChatMemoryListPayload(await deps.rpc("chat_memory_list", { p_owner: owner.principal }));
          if (!payload || payload.rooms.some((room) => !verifications.has(room.roomId)))
            return chatMemoryErrorResponse("unavailable");
        }
        return listWireResponse(payload.revision, payload.rooms.map((room) => applyMatrixEligibilityOverlay(room, verifications.get(room.roomId))));
      }

      const rawOwner = await deps.rpc("matrix_resolve_principal", { p_issuer: identity.issuer, p_subject: identity.subject });
      const ownerPrincipal = isRecord(rawOwner) && typeof rawOwner.principal === "string" ? rawOwner.principal : null;
      if (!ownerPrincipal || !UUID_RE.test(ownerPrincipal)) return chatMemoryErrorResponse("unavailable");

      const owner: ChatViewOwner = { principal: ownerPrincipal, issuer: identity.issuer, masUser: identity.subject };
      const http = sessionsFor(origin).http(owner);

      // ── GET /api/matrix/v1/chat-memory?roomId=<id> (single room, parallel Synapse + SQL) ───
      if (request.method === "GET") {
        const roomId = getQuery!.roomId!;
        const [verifyOutcome, roomOutcome] = await Promise.allSettled([
          verifyOwnerMatrixRooms(http, [roomId]),
          deps.rpc("chat_memory_room_read", { p_owner: owner.principal, p_room_id: roomId }),
        ]);
        if (verifyOutcome.status === "rejected") throw verifyOutcome.reason;
        const verification = verifyOutcome.value?.get(roomId);
        if (!verification) return chatMemoryErrorResponse("unavailable");
        if (!verification.ok) return chatMemoryErrorResponse("not_owner_room");
        if (roomOutcome.status === "rejected") throw roomOutcome.reason;
        const parsedRoom = ChatMemoryRoomSchema.safeParse(roomOutcome.value);
        if (!parsedRoom.success) return chatMemoryErrorResponse("unavailable");
        const room = parsedRoom.data.state === "resuming"
          ? (await completeResumingRoom(http, owner, parsedRoom.data, verification)).room
          : parsedRoom.data;
        return roomWireResponse(applyMatrixEligibilityOverlay(room, verification));
      }

      // ── PUT /api/matrix/v1/chat-memory (ON, or two-phase OFF with probe) ───
      if (!putInput?.success) return chatMemoryErrorResponse("invalid");
      const input = putInput.data;
      const verification = (await verifyOwnerMatrixRooms(http, [input.roomId]))?.get(input.roomId);
      if (!verification) return chatMemoryErrorResponse("unavailable");
      if (!verification.ok) return chatMemoryErrorResponse("not_owner_room");

      const rawSet = await deps.rpc("chat_memory_set", {
        p_owner: owner.principal, p_room_id: input.roomId, p_excluded: input.excluded,
        p_expected_generation: input.expectedGeneration, p_request_id: input.requestId,
      });
      if (!isRecord(rawSet) || typeof rawSet.outcome !== "string") return chatMemoryErrorResponse("unavailable");
      if (rawSet.outcome === "ineligible") {
        const parsedReason = ChatMemoryIneligibleReasonSchema.safeParse(rawSet.reason);
        if (!parsedReason.success) return chatMemoryErrorResponse("unavailable");
        const overlaid = rawSet.room !== undefined ? parseOverlayRoom(rawSet.room, verification) : undefined;
        if (rawSet.room !== undefined && !overlaid) return chatMemoryErrorResponse("unavailable");
        return chatMemoryErrorResponse("ineligible", { reason: parsedReason.data, ...(overlaid ? { room: overlaid } : {}) });
      }
      if (rawSet.outcome === "generation_conflict") {
        const room = parseOverlayRoom(rawSet.room, verification);
        return room ? chatMemoryErrorResponse("generation_conflict", { room }) : chatMemoryErrorResponse("unavailable");
      }
      if (rawSet.outcome === "enforcement_unavailable") return chatMemoryErrorResponse("enforcement_unavailable");
      if (rawSet.outcome !== "ok") return chatMemoryErrorResponse("unavailable");

      const parsedPhase1Room = ChatMemoryRoomSchema.safeParse(rawSet.room);
      if (!parsedPhase1Room.success) return chatMemoryErrorResponse("unavailable");

      if (rawSet.needsBoundary === true) {
        const probe = await probeRoomStreamBoundary(http, input.roomId);
        if (!probe.ok) return chatMemoryErrorResponse("unavailable");
        const rawBoundary = await deps.rpc("chat_memory_set_boundary", {
          p_owner: owner.principal, p_room_id: input.roomId, p_generation: parsedPhase1Room.data.generation,
          p_token: probe.token, p_position: probe.position,
        });
        if (!isRecord(rawBoundary) || typeof rawBoundary.outcome !== "string") return chatMemoryErrorResponse("unavailable");
        if (rawBoundary.outcome === "generation_conflict") {
          const room = parseOverlayRoom(rawBoundary.room, verification);
          return room ? chatMemoryErrorResponse("generation_conflict", { room }) : chatMemoryErrorResponse("unavailable");
        }
        if (rawBoundary.outcome !== "ok") return chatMemoryErrorResponse("unavailable");
        const finalRoom = parseOverlayRoom(rawBoundary.room, verification);
        return finalRoom ? roomWireResponse(finalRoom) : chatMemoryErrorResponse("unavailable");
      }

      return roomWireResponse(applyMatrixEligibilityOverlay(parsedPhase1Room.data, verification));
    } catch (error) {
      if (error instanceof MatrixAuthorityError) {
        if (error.status === 400) return chatMemoryErrorResponse("invalid");
        if (error.status === 401) return chatMemoryErrorResponse("unauthorized");
        if (error.status === 403) return chatMemoryErrorResponse("not_owner_room");
      }
      return chatMemoryErrorResponse("unavailable");
    }
  };
}
