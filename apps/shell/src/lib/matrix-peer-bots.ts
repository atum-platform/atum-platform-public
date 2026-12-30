import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { uuid } from "./contract-shape.ts";
import { isPlainObject as isObj, onlyAllowedKeys } from "./http-guards.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority.ts";

const MXID = /^@[^\s,]{1,255}:[^\s,]{1,255}$/;
const ROOM_ID = /^![^\s,]{1,255}:[^\s,]{1,255}$/;
const AGENT_MXID = /^@agent-[0-9a-f]{20}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/;
const RESERVED_BOT_PREFIX = /^@(?:agent|app)-/i;
const MAS_USER = /^[0-9A-Za-z]{1,64}$/;
const REQUEST_ID = /^[A-Za-z0-9._:-]{1,128}$/;

export type PeerBotAction = "peer-bots" | "peer-bots-accept" | "peer-bots-revoke" | "peer-bots-room";

const requireObj = (v: unknown): Record<string, unknown> => {
  if (!isObj(v)) throw new CloudAuthorityError(503);
  return v;
};

function parseOptionalInt(value: unknown, min: number, max: number, fallback: number): number {
  if (value === undefined) return fallback;
  if (!Number.isSafeInteger(value) || (value as number) < min || (value as number) > max) throw new CloudAuthorityError(400, "invalid");
  return value as number;
}

function parseOptionalScope(value: unknown): string | null {
  if (value === undefined || value === null) return null;
  if (typeof value !== "string") throw new CloudAuthorityError(400, "invalid");
  const trimmed = value.trim();
  if (trimmed.length > 2000) throw new CloudAuthorityError(400, "invalid");
  return trimmed.length > 0 ? trimmed : null;
}

function assertAllowedKeys(body: Record<string, unknown>, allowed: readonly string[]) {
  if (!onlyAllowedKeys(body, allowed)) throw new CloudAuthorityError(400, "invalid");
}

export function matrixPeerBots(
  rpc: Rpc,
  configuration: { open(owner: DomainIdentity): boolean; enabled(): boolean; mas?(): MasAuthority },
) {
  return async (
    owner: DomainIdentity,
    request: Request,
    agent: string,
    action: PeerBotAction = "peer-bots",
    rawRoomId?: string,
  ): Promise<Response> => {
    try {
      if (!configuration.open(owner) || configuration.enabled() !== true) throw new CloudAuthorityError(503);
      if (!uuid(agent) || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");

      if (action === "peer-bots") {
        if (request.method === "GET") {
          const [rooms, funding] = await Promise.all([
            rpc("peer_bot_room_list", { p_owner: owner.principal, p_agent: agent }),
            rpc("peer_bot_funding_status", { p_owner: owner.principal }),
          ]);
          if (!Array.isArray(rooms) || !isObj(funding) || typeof funding.fundingReady !== "boolean") throw new CloudAuthorityError(503);
          return cloudReply({ rooms, fundingReady: funding.fundingReady });
        }
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const body = await cloudBody(request, 8192);
        assertAllowedKeys(body, ["peerOwnerMxid", "peerAgentMxid", "dailyTurns", "maxDepth", "scope", "requestId"]);
        const headerRequestId = request.headers.get("idempotency-key")?.trim() ?? null;
        if (headerRequestId !== null && !REQUEST_ID.test(headerRequestId)) throw new CloudAuthorityError(400, "invalid");
        const bodyRequestId = body.requestId === undefined ? null
          : typeof body.requestId === "string" && REQUEST_ID.test(body.requestId) ? body.requestId
          : (() => { throw new CloudAuthorityError(400, "invalid"); })();
        if (headerRequestId !== null && bodyRequestId !== null && headerRequestId !== bodyRequestId) throw new CloudAuthorityError(400, "invalid");
        const requestId = bodyRequestId ?? headerRequestId;
        if (!requestId || typeof body.peerOwnerMxid !== "string" || !MXID.test(body.peerOwnerMxid) || RESERVED_BOT_PREFIX.test(body.peerOwnerMxid))
          throw new CloudAuthorityError(400, "invalid");
        const peerAgentMxid = body.peerAgentMxid == null ? null
          : typeof body.peerAgentMxid === "string" && AGENT_MXID.test(body.peerAgentMxid) ? body.peerAgentMxid
          : (() => { throw new CloudAuthorityError(400, "invalid"); })();
        const dailyTurns = parseOptionalInt(body.dailyTurns, 1, 200, 20);
        const maxDepth = parseOptionalInt(body.maxDepth, 1, 3, 3);
        const scope = parseOptionalScope(body.scope);
        const mas = configuration.mas?.();
        if (!mas?.peerBotRoomCreate || !mas?.peerBotEnsureInitiatorInvited) throw new CloudAuthorityError(503);

        const context = requireObj(await rpc("peer_bot_propose_context", {
          p_owner: owner.principal, p_agent: agent, p_peer_owner_mxid: body.peerOwnerMxid, p_peer_agent_mxid: peerAgentMxid,
          p_request_id: requestId, p_daily_turns: dailyTurns, p_max_depth: maxDepth, p_scope: scope,
        }));
        if (isObj(context.existingProposal)) {
          const existing = context.existingProposal;
          if (existing.myState === "active" && existing.peerState !== "revoked") {
            if (context.issuer !== owner.issuer || typeof context.initiatorMasUser !== "string" || !MAS_USER.test(context.initiatorMasUser)
              || typeof context.initiatorMxid !== "string" || !MXID.test(context.initiatorMxid)
              || typeof existing.room !== "string" || !ROOM_ID.test(existing.room))
              throw new CloudAuthorityError(503);
            await mas.peerBotEnsureInitiatorInvited({
              agentPrincipal: agent, room: existing.room, initiatorMasUser: context.initiatorMasUser, initiatorMxid: context.initiatorMxid,
            });
          }
          return cloudReply(existing);
        }
        if (context.issuer !== owner.issuer || typeof context.initiatorMasUser !== "string" || !MAS_USER.test(context.initiatorMasUser)
          || typeof context.initiatorAgentMxid !== "string" || !AGENT_MXID.test(context.initiatorAgentMxid)
          || typeof context.initiatorMxid !== "string" || !MXID.test(context.initiatorMxid)
          || typeof context.peerMxid !== "string" || !MXID.test(context.peerMxid))
          throw new CloudAuthorityError(503);

        const created = await mas.peerBotRoomCreate({
          agentPrincipal: agent, initiatorMasUser: context.initiatorMasUser, initiatorAgentMxid: context.initiatorAgentMxid,
          initiatorMxid: context.initiatorMxid, peerMxid: context.peerMxid, peerAgentMxid,
          beforeBind: async (room) => requireObj(await rpc("peer_bot_room_propose", {
            p_owner: owner.principal, p_agent: agent, p_room: room, p_peer_owner_mxid: body.peerOwnerMxid,
            p_peer_agent_mxid: peerAgentMxid, p_daily_turns: dailyTurns, p_max_depth: maxDepth, p_scope: scope, p_request_id: requestId,
          })),
        });
        if (!created || !ROOM_ID.test(created.room) || !isObj(created.bound)) throw new CloudAuthorityError(503);
        return cloudReply(created.bound);
      }

      const roomId = typeof rawRoomId === "string" ? rawRoomId : "";
      if (!ROOM_ID.test(roomId)) throw new CloudAuthorityError(400, "invalid");

      if (action === "peer-bots-room") {
        if (request.method !== "PATCH") throw new CloudAuthorityError(400, "invalid");
        const body = await cloudBody(request, 8192);
        assertAllowedKeys(body, ["dailyTurns", "scope"]);
        const hasDailyTurns = Object.hasOwn(body, "dailyTurns"), hasScope = Object.hasOwn(body, "scope");
        if (!hasDailyTurns && !hasScope) throw new CloudAuthorityError(400, "invalid");
        const dailyTurns = hasDailyTurns ? parseOptionalInt(body.dailyTurns, 1, 200, -1) : null;
        if (hasDailyTurns && dailyTurns === -1) throw new CloudAuthorityError(400, "invalid");
        const parsedScope = hasScope ? parseOptionalScope(body.scope) : null;
        const clearScope = hasScope && parsedScope === null;
        return cloudReply(requireObj(await rpc("peer_bot_room_update", {
          p_owner: owner.principal, p_agent: agent, p_room: roomId,
          p_daily_turns: dailyTurns, p_scope: parsedScope, p_clear_scope: clearScope,
        })));
      }

      if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");

      if (action === "peer-bots-accept") {
        const body = await cloudBody(request, 8192);
        assertAllowedKeys(body, ["dailyTurns", "scope"]);
        const dailyTurns = parseOptionalInt(body.dailyTurns, 1, 200, 20);
        const scope = parseOptionalScope(body.scope);
        const mas = configuration.mas?.();
        if (!mas?.peerBotRoomAccept) throw new CloudAuthorityError(503);
        const context = requireObj(await rpc("peer_bot_accept_context", { p_owner: owner.principal, p_agent: agent, p_room: roomId }));
        if (context.issuer !== owner.issuer || typeof context.initiatorAgentMasUser !== "string" || !MAS_USER.test(context.initiatorAgentMasUser)
          || typeof context.initiatorAgentMxid !== "string" || !AGENT_MXID.test(context.initiatorAgentMxid)
          || typeof context.initiatorMxid !== "string" || !MXID.test(context.initiatorMxid)
          || typeof context.peerAgentMasUser !== "string" || !MAS_USER.test(context.peerAgentMasUser)
          || typeof context.peerAgentMxid !== "string" || !AGENT_MXID.test(context.peerAgentMxid)
          || typeof context.peerMxid !== "string" || !MXID.test(context.peerMxid))
          throw new CloudAuthorityError(503);
        await mas.peerBotRoomAccept({
          room: roomId, initiatorAgentMasUser: context.initiatorAgentMasUser, initiatorAgentMxid: context.initiatorAgentMxid,
          initiatorMxid: context.initiatorMxid, peerAgentPrincipal: agent, peerAgentMasUser: context.peerAgentMasUser,
          peerAgentMxid: context.peerAgentMxid, peerMxid: context.peerMxid,
        });
        return cloudReply(requireObj(await rpc("peer_bot_room_accept", {
          p_owner: owner.principal, p_agent: agent, p_room: roomId, p_daily_turns: dailyTurns, p_scope: scope,
        })));
      }

      const body = await cloudBody(request, 4096);
      assertAllowedKeys(body, ["leaveRoom"]);
      if (body.leaveRoom !== undefined && typeof body.leaveRoom !== "boolean") throw new CloudAuthorityError(400, "invalid");
      const revoked = requireObj(await rpc("peer_bot_room_revoke", { p_owner: owner.principal, p_agent: agent, p_room: roomId }));
      const agentMasUser = typeof revoked.agentMasUser === "string" && MAS_USER.test(revoked.agentMasUser) ? revoked.agentMasUser : null;
      if (body.leaveRoom === true && agentMasUser) {
        const mas = configuration.mas?.();
        if (mas?.peerBotRoomLeave) {
          try { await mas.peerBotRoomLeave({ room: roomId, agentPrincipal: agent, agentMasUser }); }
          catch { /* DB revocation already committed atomically; Matrix leave is best-effort. */ }
        }
      }
      return cloudReply({
        room: revoked.room, state: revoked.state, revision: revoked.revision, myState: revoked.myState, peerState: revoked.peerState,
      });
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}
