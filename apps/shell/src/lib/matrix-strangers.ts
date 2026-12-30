import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { uuid } from "./contract-shape.ts";
import { isPlainObject as isObj, onlyAllowedKeys } from "./http-guards.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority.ts";

const MXID = /^@[^\s,]{1,255}:[^\s,]{1,255}$/;
const ROOM_ID = /^![^\s,]{1,255}:[^\s,]{1,255}$/;
const AGENT_MXID = /^@agent-[0-9a-f]{20}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/;
const HANDLE = /^[A-Za-z0-9_.-]{1,64}$/;
const MAS_USER = /^[0-9A-Za-z]{1,64}$/;
const AUDIENCE_MODES = new Set(["only_me", "friends", "anyone_requests", "anyone_front_desk"]);
const PUBLIC_START_PER_HOUR = 10;

// REQ-BOT-COMMS-SETTINGS-AND-CONTACTS-DEFAULT-01 (0654) & OD-6 defaults:
// Personal-agent default is Contacts-only ON (audienceMode='friends', contactsReach=true)
// with US$0.50 per contact and US$10/month total caps.
export const DEFAULT_ACCESS_AUDIENCE_MODE = "friends" as const;
export const DEFAULT_CONTACTS_REACH = true;
export const DEFAULT_CONTACT_MONTHLY_MICRO_USD = 500_000;
export const DEFAULT_CONTACTS_MONTHLY_BUDGET_MICRO_USD = 10_000_000;

export type StrangerOwnerAction =
  | "access-policy"
  | "strangers"
  | "strangers-approve"
  | "strangers-block"
  | "strangers-unblock"
  | "contacts-block"
  | "contacts-unblock"
  | "contacts-blocks";

export type StrangerParticipantGate =
  | { restricted: false }
  | { restricted: true; participants: ReadonlySet<string> | null };

/**
 * Parse ATUM_MATRIX_STRANGER_BOT_PARTICIPANTS (comma-separated principal UUIDs).
 * Fail-closed by default: an unset or empty/whitespace list denies all principals unless
 * general availability is explicitly enabled via `allowAll: true` (ATUM_MATRIX_STRANGER_BOT_ALLOW_ALL=true)
 * with no allowlist set. Any conflicting, empty, malformed, control-char, wildcard, or duplicate
 * allowlist value fails closed (`participants: null`).
 */
export function parseStrangerParticipants(
  source: string | undefined,
  options: { allowAll?: boolean } = {},
): StrangerParticipantGate {
  const allowAll = options.allowAll === true;
  if (source === undefined) {
    return allowAll ? { restricted: false } : { restricted: true, participants: null };
  }
  if (allowAll) {
    return { restricted: true, participants: null };
  }
  if (source.trim().length === 0 || /[\r\n\0]/u.test(source)) {
    return { restricted: true, participants: null };
  }
  const parts = source.split(",").map((part) => part.trim().toLowerCase());
  if (parts.length === 0 || parts.some((part) => !uuid(part))) {
    return { restricted: true, participants: null };
  }
  const participants = new Set(parts);
  if (participants.size !== parts.length) {
    return { restricted: true, participants: null };
  }
  return { restricted: true, participants };
}

export function isStrangerParticipantAllowed(gate: StrangerParticipantGate, principal: string): boolean {
  if (!gate.restricted) return true;
  if (!gate.participants) return false;
  const normalized = principal.toLowerCase();
  return uuid(normalized) && gate.participants.has(normalized);
}

const requireObj = (v: unknown): Record<string, unknown> => {
  if (!isObj(v)) throw new CloudAuthorityError(503);
  return v;
};
const parseOptBool = (v: unknown, fallback: boolean): boolean => {
  if (v === undefined) return fallback;
  if (typeof v !== "boolean") throw new CloudAuthorityError(400, "invalid");
  return v;
};

function assertAllowedKeys(body: Record<string, unknown>, allowed: readonly string[]) {
  if (!onlyAllowedKeys(body, allowed)) throw new CloudAuthorityError(400, "invalid");
}

function parseOptionalInt(value: unknown, min: number, max: number): number | undefined {
  if (value === undefined) return undefined;
  if (!Number.isSafeInteger(value) || (value as number) < min || (value as number) > max) throw new CloudAuthorityError(400, "invalid");
  return value as number;
}

function parseOptionalBoundedString(value: unknown, maxLen: number): string | null | undefined {
  if (value === undefined) return undefined;
  if (value === null) return null;
  if (typeof value !== "string") throw new CloudAuthorityError(400, "invalid");
  const trimmed = value.trim();
  if (trimmed.length > maxLen) throw new CloudAuthorityError(400, "invalid");
  return trimmed.length > 0 ? trimmed : null;
}

const isHumanMxid = (value: unknown): value is string =>
  typeof value === "string" && MXID.test(value) && !/^@(agent|app)-/i.test(value);

function policyReply(raw: unknown, reachOn: boolean): Response {
  const rec = requireObj(raw);
  if (reachOn) return cloudReply(rec);
  const policy: Record<string, unknown> = { ...rec };
  for (const key of ["contactsReach", "contactMonthlyMicroUsd", "contactsMonthlyBudgetMicroUsd",
    "contactsAllocatedMicroUsd", "contactsSpendMicroUsd"]) delete policy[key];
  return cloudReply(policy);
}

const invalidBindResultError = () =>
  new MatrixAuthorityError(503, undefined, undefined, undefined, "store_unavailable", { cleanupCreatedRoom: true });

function validateContactReachBindResult(
  raw: unknown,
  proposedRoom: string,
  allowExistingSessionRoom: boolean,
): { room: string; state: "active" | "preparing"; created: boolean; attribution?: Record<string, unknown> } {
  if (!isObj(raw)) throw invalidBindResultError();
  if (raw.bindAs !== "contact" || typeof raw.room !== "string" || !ROOM_ID.test(raw.room)
    || (raw.state !== "active" && raw.state !== "preparing") || typeof raw.created !== "boolean"
    || raw.sessionId !== null || typeof raw.promotedFromSession !== "boolean")
    throw invalidBindResultError();
  if (raw.created && raw.room !== proposedRoom && !(allowExistingSessionRoom && raw.promotedFromSession === true))
    throw invalidBindResultError();
  return {
    room: raw.room, state: raw.state, created: raw.created,
    ...(isObj(raw.attribution) ? { attribution: raw.attribution } : {}),
  };
}

export function matrixStrangersOwner(
  rpc: Rpc,
  configuration: {
    open(owner: DomainIdentity): boolean;
    enabled(): boolean;
    reachEnabled?(): boolean;
    promotionEnabled?(): boolean;
    participants?(): StrangerParticipantGate;
    mas?(): MasAuthority;
  },
) {
  return async (
    owner: DomainIdentity,
    request: Request,
    agent: string,
    action: StrangerOwnerAction,
    rawSessionId?: string,
  ): Promise<Response> => {
    try {
      const gate = configuration.participants?.() ?? { restricted: true, participants: null };
      const strangerOn = configuration.enabled() === true && isStrangerParticipantAllowed(gate, owner.principal);
      const reachOn = configuration.reachEnabled?.() === true;

      if (!configuration.open(owner)) throw new CloudAuthorityError(503);
      if (action === "contacts-block" || action === "contacts-unblock" || action === "contacts-blocks") {
        if (!reachOn) throw new CloudAuthorityError(503);
      } else if (action === "access-policy") {
        if (!strangerOn && !reachOn) throw new CloudAuthorityError(503);
      } else if (!strangerOn) {
        throw new CloudAuthorityError(503);
      }
      if (!uuid(agent) || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");

      if (action === "contacts-block") {
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const body = await cloudBody(request, 4096);
        assertAllowedKeys(body, ["visitorMxid", "blockAllAssistants", "leaveRoom"]);
        if (!isHumanMxid(body.visitorMxid)) throw new CloudAuthorityError(400, "invalid");
        const blockAllAssistants = parseOptBool(body.blockAllAssistants, false);
        const leaveRoom = parseOptBool(body.leaveRoom, true);
        const blocked = requireObj(await rpc("agent_contact_block", {
          p_owner: owner.principal, p_agent: agent, p_visitor_mxid: body.visitorMxid, p_block_all: blockAllAssistants,
        }));
        if (blocked.blocked !== true || blocked.visitorMxid !== body.visitorMxid
          || blocked.blockAllAssistants !== blockAllAssistants || !Array.isArray(blocked.rooms))
          throw new CloudAuthorityError(503);
        let roomsRevoked = 0;
        const mas = configuration.mas?.();
        if (leaveRoom && mas?.strangerRoomRevoke) {
          for (const entry of blocked.rooms) {
            if (!isObj(entry)) continue;
            const roomAgent = typeof entry.agent === "string" && uuid(entry.agent) ? entry.agent : null;
            const agentMasUser = typeof entry.agentMasUser === "string" && MAS_USER.test(entry.agentMasUser) ? entry.agentMasUser : null;
            const room = typeof entry.room === "string" && ROOM_ID.test(entry.room) ? entry.room : null;
            if (!roomAgent || !agentMasUser || !room) continue;
            try {
              if ((await mas.strangerRoomRevoke({ agentPrincipal: roomAgent, agentMasUser, room, visitorMxid: body.visitorMxid }))?.revokedMatrix === true)
                roomsRevoked += 1;
            } catch { /* Database block is authoritative; Matrix leave is best-effort. */ }
          }
        }
        return cloudReply({ blocked: true, visitorMxid: body.visitorMxid, blockAllAssistants, roomsRevoked, roomsTotal: blocked.rooms.length });
      }

      if (action === "contacts-unblock") {
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const body = await cloudBody(request, 4096);
        assertAllowedKeys(body, ["visitorMxid", "unblockAllAssistants"]);
        if (!isHumanMxid(body.visitorMxid)) throw new CloudAuthorityError(400, "invalid");
        const unblockAllAssistants = parseOptBool(body.unblockAllAssistants, false);
        const unblocked = requireObj(await rpc("agent_contact_unblock", {
          p_owner: owner.principal, p_agent: agent, p_visitor_mxid: body.visitorMxid, p_unblock_all_assistants: unblockAllAssistants,
        }));
        if (typeof unblocked.blocked !== "boolean" || typeof unblocked.unblocked !== "boolean"
          || unblocked.unblocked !== !unblocked.blocked || unblocked.visitorMxid !== body.visitorMxid
          || typeof unblocked.blockedAllAssistants !== "boolean" || (unblocked.blockedAllAssistants && !unblocked.blocked)
          || (unblockAllAssistants && (unblocked.blocked || unblocked.blockedAllAssistants))
          || !Number.isSafeInteger(unblocked.clearedRows) || (unblocked.clearedRows as number) < 0)
          throw new CloudAuthorityError(503);
        return cloudReply({
          blocked: unblocked.blocked, unblocked: unblocked.unblocked, visitorMxid: body.visitorMxid,
          blockedAllAssistants: unblocked.blockedAllAssistants, clearedRows: unblocked.clearedRows,
        });
      }

      if (action === "contacts-blocks") {
        if (request.method !== "GET") throw new CloudAuthorityError(400, "invalid");
        const listed = requireObj(await rpc("agent_contact_blocks_list", { p_owner: owner.principal, p_agent: agent }));
        if (!Array.isArray(listed.blocks)) throw new CloudAuthorityError(503);
        const blocks = listed.blocks.map((entry) => {
          const item = requireObj(entry);
          if (!isHumanMxid(item.visitorMxid) || typeof item.visitorPrincipal !== "string" || !uuid(item.visitorPrincipal)
            || typeof item.blockAllAssistants !== "boolean" || typeof item.blockedAt !== "string" || !item.blockedAt.length)
            throw new CloudAuthorityError(503);
          return {
            visitorMxid: item.visitorMxid, visitorPrincipal: item.visitorPrincipal,
            blockAllAssistants: item.blockAllAssistants, blockedAt: item.blockedAt,
          };
        });
        return cloudReply({ blocks });
      }

      if (action === "access-policy") {
        if (request.method === "GET")
          return policyReply(await rpc("agent_public_access_read", { p_owner: owner.principal, p_agent: agent }), reachOn);
        if (request.method !== "PUT") throw new CloudAuthorityError(400, "invalid");
        const body = await cloudBody(request, 16_384);
        assertAllowedKeys(body, [
          "expectedRevision", "audienceMode", "publicDiscoverable", "publicBio", "publicGreeting",
          "strangerMonthlyMicroUsd", "strangerDailyTurns", "strangerMaxMonthlyVisitors",
          ...(reachOn ? ["contactsReach", "contactMonthlyMicroUsd", "contactsMonthlyBudgetMicroUsd"] : []),
        ]);
        if (!Number.isSafeInteger(body.expectedRevision) || (body.expectedRevision as number) < 0
          || typeof body.audienceMode !== "string" || !AUDIENCE_MODES.has(body.audienceMode))
          throw new CloudAuthorityError(400, "invalid");
        if (!strangerOn && (body.audienceMode === "anyone_requests" || body.audienceMode === "anyone_front_desk" || body.publicDiscoverable === true))
          throw new CloudAuthorityError(503);
        if (body.publicDiscoverable !== undefined && typeof body.publicDiscoverable !== "boolean") throw new CloudAuthorityError(400, "invalid");
        if (body.audienceMode === "only_me" && body.publicDiscoverable === true) throw new CloudAuthorityError(400, "invalid");
        if (body.publicDiscoverable === true && gate.restricted) throw new CloudAuthorityError(403, "public_discovery_unavailable");
        const publicBio = parseOptionalBoundedString(body.publicBio, 4000);
        const publicGreeting = parseOptionalBoundedString(body.publicGreeting, 500);
        const monthly = parseOptionalInt(body.strangerMonthlyMicroUsd, 0, 50_000_000);
        if (body.audienceMode === "anyone_front_desk" && monthly !== undefined && monthly < 1) throw new CloudAuthorityError(400, "invalid");
        const dailyTurns = parseOptionalInt(body.strangerDailyTurns, 1, 50);
        const maxMonthlyVisitors = parseOptionalInt(body.strangerMaxMonthlyVisitors, 1, 500);
        let contactsReach: boolean | undefined, contactMonthlyMicroUsd: number | undefined, contactsMonthlyBudgetMicroUsd: number | undefined;
        if (reachOn) {
          if (body.contactsReach !== undefined && typeof body.contactsReach !== "boolean") throw new CloudAuthorityError(400, "invalid");
          contactsReach = body.contactsReach as boolean | undefined;
          if (body.audienceMode === "only_me" && contactsReach === true) throw new CloudAuthorityError(400, "invalid");
          contactMonthlyMicroUsd = parseOptionalInt(body.contactMonthlyMicroUsd, 0, 10_000_000);
          contactsMonthlyBudgetMicroUsd = parseOptionalInt(body.contactsMonthlyBudgetMicroUsd, 0, 50_000_000);
          if (contactsReach === true && ((contactMonthlyMicroUsd !== undefined && contactMonthlyMicroUsd < 1)
            || (contactMonthlyMicroUsd !== undefined && contactsMonthlyBudgetMicroUsd !== undefined && contactsMonthlyBudgetMicroUsd < contactMonthlyMicroUsd)))
            throw new CloudAuthorityError(400, "invalid");
        }
        const input: Record<string, unknown> = { audienceMode: body.audienceMode };
        for (const [k, v] of [
          ["publicDiscoverable", body.publicDiscoverable], ["publicBio", publicBio], ["publicGreeting", publicGreeting],
          ["strangerMonthlyMicroUsd", monthly], ["strangerDailyTurns", dailyTurns], ["strangerMaxMonthlyVisitors", maxMonthlyVisitors],
          ["contactsReach", contactsReach], ["contactMonthlyMicroUsd", contactMonthlyMicroUsd], ["contactsMonthlyBudgetMicroUsd", contactsMonthlyBudgetMicroUsd],
        ] as const) if (v !== undefined) input[k] = v;
        return policyReply(await rpc("agent_public_access_write", {
          p_owner: owner.principal, p_agent: agent, p_expected_revision: body.expectedRevision, p_input: input,
        }), reachOn);
      }

      if (action === "strangers") {
        if (request.method !== "GET") throw new CloudAuthorityError(400, "invalid");
        return cloudReply(requireObj(await rpc("agent_strangers_list", { p_owner: owner.principal, p_agent: agent })));
      }

      const sessionId = typeof rawSessionId === "string" ? rawSessionId : "";
      if (!uuid(sessionId) || request.method !== "POST") throw new CloudAuthorityError(400, "invalid");

      if (action === "strangers-approve") {
        const body = await cloudBody(request, 4096);
        assertAllowedKeys(body, ["promoteToGuest", "monthlyMicroUsd"]);
        const promoteToGuest = parseOptBool(body.promoteToGuest, false);
        if (promoteToGuest && configuration.promotionEnabled?.() !== true) throw new CloudAuthorityError(503);
        let monthlyMicroUsd: number | null = null;
        if (!promoteToGuest) {
          if (body.monthlyMicroUsd !== undefined) throw new CloudAuthorityError(400, "invalid");
        } else {
          if (!Number.isSafeInteger(body.monthlyMicroUsd) || (body.monthlyMicroUsd as number) < 1 || (body.monthlyMicroUsd as number) > 10_000_000)
            throw new CloudAuthorityError(400, "invalid");
          monthlyMicroUsd = body.monthlyMicroUsd as number;
        }
        return cloudReply(requireObj(await rpc("agent_stranger_approve", {
          p_owner: owner.principal, p_agent: agent, p_session: sessionId,
          p_promote_to_guest: promoteToGuest, p_monthly_micro_usd: monthlyMicroUsd,
        })));
      }

      if (action === "strangers-block") {
        const body = await cloudBody(request, 4096);
        assertAllowedKeys(body, ["blockAllAssistants", "leaveRoom"]);
        const blockAllAssistants = parseOptBool(body.blockAllAssistants, false);
        const leaveRoom = parseOptBool(body.leaveRoom, true);
        const blocked = requireObj(await rpc("agent_stranger_block", {
          p_owner: owner.principal, p_agent: agent, p_session: sessionId, p_block_all_assistants: blockAllAssistants,
        }));
        const agentMasUser = typeof blocked.agentMasUser === "string" && MAS_USER.test(blocked.agentMasUser) ? blocked.agentMasUser : null;
        const room = typeof blocked.room === "string" && ROOM_ID.test(blocked.room) ? blocked.room : null;
        const visitorMxid = typeof blocked.visitorMxid === "string" && MXID.test(blocked.visitorMxid) ? blocked.visitorMxid : null;
        let matrixRevoked = false;
        if (leaveRoom && agentMasUser && room && visitorMxid) {
          const mas = configuration.mas?.();
          if (mas?.strangerRoomRevoke) {
            try {
              matrixRevoked = (await mas.strangerRoomRevoke({ agentPrincipal: agent, agentMasUser, room, visitorMxid }))?.revokedMatrix === true;
            } catch { /* DB block already committed atomically; Matrix leave is best-effort. */ }
          }
        }
        return cloudReply({ session: blocked.session, blockAllAssistants, matrixRevoked });
      }

      // action === "strangers-unblock"
      assertAllowedKeys(await cloudBody(request, 4096), []);
      return cloudReply(requireObj(await rpc("agent_stranger_unblock", { p_owner: owner.principal, p_agent: agent, p_session: sessionId })));
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}

export function matrixPublicAgentStart(
  rpc: Rpc,
  configuration: {
    enabled(): boolean;
    reachEnabled?(): boolean;
    participants?(): StrangerParticipantGate;
    mas?(): MasAuthority;
  },
) {
  return async (caller: DomainIdentity, request: Request): Promise<Response> => {
    try {
      const gate = configuration.participants?.() ?? { restricted: true, participants: null };
      const strangerCallerAllowed = configuration.enabled() === true && isStrangerParticipantAllowed(gate, caller.principal);
      const reachOn = configuration.reachEnabled?.() === true;
      if (!strangerCallerAllowed && !reachOn) throw new CloudAuthorityError(503);
      if (request.method !== "POST" || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");
      const body = await cloudBody(request, 8192);
      assertAllowedKeys(body, ["handle", "agentMxid", "ownerMxid", "introNote"]);

      let handle: string | null = null, agentMxid: string | null = null, ownerMxid: string | null = null;
      if (body.handle !== undefined && body.handle !== null) {
        if (typeof body.handle !== "string") throw new CloudAuthorityError(400, "invalid");
        const normalized = body.handle.trim().replace(/^@/, "");
        if (!HANDLE.test(normalized)) throw new CloudAuthorityError(400, "invalid");
        handle = normalized;
      }
      if (body.agentMxid !== undefined && body.agentMxid !== null) {
        if (typeof body.agentMxid !== "string" || !AGENT_MXID.test(body.agentMxid)) throw new CloudAuthorityError(400, "invalid");
        agentMxid = body.agentMxid;
      }
      if (body.ownerMxid !== undefined && body.ownerMxid !== null) {
        if (!reachOn) throw new CloudAuthorityError(503);
        if (!isHumanMxid(body.ownerMxid)) throw new CloudAuthorityError(400, "invalid");
        ownerMxid = body.ownerMxid;
      }
      if ((handle !== null ? 1 : 0) + (agentMxid !== null ? 1 : 0) + (ownerMxid !== null ? 1 : 0) !== 1)
        throw new CloudAuthorityError(400, "invalid");
      const introNote = parseOptionalBoundedString(body.introNote, 500) ?? null;

      let verdict: { allowed?: unknown; retry_after_seconds?: unknown } | undefined;
      try {
        const rows = await rpc("check_rate_limit", { bucket_key: `public-agent-start:${caller.principal}`, limit_count: PUBLIC_START_PER_HOUR, window_seconds: 3600 });
        verdict = Array.isArray(rows) ? rows[0] : rows;
      } catch { throw new CloudAuthorityError(503); }
      if (!verdict || typeof verdict.allowed !== "boolean") throw new CloudAuthorityError(503);
      if (!verdict.allowed) {
        const retry = Math.max(1, Math.min(3600, Number(verdict.retry_after_seconds) || 3600));
        return cloudFailure(new MatrixAuthorityError(429, undefined, retry, undefined, "rate_limited"));
      }

      const mas = configuration.mas?.();
      if (!mas?.strangerRoomStart) throw new CloudAuthorityError(503);

      const context = requireObj(await rpc("public_agent_start_context", {
        p_caller: caller.principal, p_handle: handle, p_agent_mxid: agentMxid, p_intro_note: introNote,
        ...(ownerMxid !== null ? { p_owner_mxid: ownerMxid } : {}),
      }));
      const existingRoom = context.existingRoom == null ? null : context.existingRoom;
      const ownerRoom = context.ownerRoom == null ? null : context.ownerRoom;
      const publicGreeting = typeof context.publicGreeting === "string" && context.publicGreeting.trim() ? context.publicGreeting.trim() : null;
      if (context.issuer !== caller.issuer || typeof context.owner !== "string" || !uuid(context.owner)
        || typeof context.agent !== "string" || !uuid(context.agent)
        || typeof context.agentMasUser !== "string" || !MAS_USER.test(context.agentMasUser)
        || typeof context.agentMxid !== "string" || !AGENT_MXID.test(context.agentMxid)
        || typeof context.callerMxid !== "string" || !MXID.test(context.callerMxid)
        || typeof context.ownerMxid !== "string" || !MXID.test(context.ownerMxid)
        || (existingRoom !== null && (typeof existingRoom !== "string" || !ROOM_ID.test(existingRoom)))
        || (ownerRoom !== null && (typeof ownerRoom !== "string" || !ROOM_ID.test(ownerRoom))))
        throw new CloudAuthorityError(503);

      const ownerDisplayName = typeof context.ownerDisplayName === "string" && context.ownerDisplayName.trim()
        ? context.ownerDisplayName.trim() : (context.ownerMxid.slice(1).split(":")[0] || "Owner");
      const assistantDisplayName = typeof context.assistantDisplayName === "string" && context.assistantDisplayName.trim()
        ? context.assistantDisplayName.trim() : "Atum";
      const callerDisplayName = typeof context.callerDisplayName === "string" && context.callerDisplayName.trim()
        ? context.callerDisplayName.trim() : (context.callerMxid.slice(1).split(":")[0] || "Visitor");
      const attribution = { ownerMxid: context.ownerMxid, ownerDisplayName, assistantDisplayName, kind: "assistant" as const };
      const baseStart = {
        agentPrincipal: context.agent, agentMasUser: context.agentMasUser, agentMxid: context.agentMxid,
        callerMxid: context.callerMxid, callerDisplayName, ownerDisplayName,
        ownerRoom: null as string | null, existingRoom: null as string | null,
        publicGreeting: null as string | null, introNote: null as string | null,
      };
      const accessKind = context.accessKind;

      if (accessKind === "contact") {
        if (!reachOn) {
          if (context.audienceMode === "friends") throw new MatrixAuthorityError(403, undefined, undefined, undefined, "friends_only");
          throw new CloudAuthorityError(503);
        }
        const bindContact = async (room: string) =>
          validateContactReachBindResult(await rpc("contact_reach_bind", { p_caller: caller.principal, p_agent: context.agent, p_room: room }), room, true);
        let bound: Awaited<ReturnType<typeof bindContact>> | null = existingRoom !== null ? await bindContact(existingRoom) : null;
        try {
          const started = await mas.strangerRoomStart({
            ...baseStart,
            existingRoom: bound ? bound.room : null,
            ...(bound ? {} : {
              beforeBind: async (room: string) => {
                bound = await bindContact(room);
                return { room: bound.room, state: bound.state, sessionId: null, created: bound.created, bindAs: "contact" as const };
              },
            }),
          });
          if (!started || !ROOM_ID.test(started.room) || !bound) throw new CloudAuthorityError(503);
          return cloudReply({
            room: started.room, state: bound.state, sessionId: null,
            attribution: bound.attribution ?? attribution, reused: !bound.created,
          });
        } catch (error) {
          if (error instanceof MatrixAuthorityError && error.reason === "invite_denied" && bound?.created) {
            try { await rpc("contact_reach_unbind", { p_caller: caller.principal, p_agent: context.agent, p_room: bound.room }); } catch { /* best-effort */ }
          }
          throw error;
        }
      }

      if (accessKind === "friend" && existingRoom !== null) {
        if (strangerCallerAllowed && gate.restricted && !isStrangerParticipantAllowed(gate, context.owner))
          throw new MatrixAuthorityError(403, undefined, undefined, undefined, "public_agent_unavailable");
        await mas.strangerRoomStart({ ...baseStart, existingRoom });
        return cloudReply({ room: existingRoom, state: context.desiredState === "preparing" ? "preparing" : "active", sessionId: null, attribution, reused: true });
      }

      if (accessKind !== "stranger" || !strangerCallerAllowed) throw new CloudAuthorityError(503);
      if (gate.restricted && !isStrangerParticipantAllowed(gate, context.owner))
        throw new MatrixAuthorityError(403, undefined, undefined, undefined, "public_agent_unavailable");

      let boundSession: Record<string, unknown> | null = null;
      const started = await mas.strangerRoomStart({
        ...baseStart, ownerRoom, existingRoom, publicGreeting, introNote,
        ...(existingRoom === null ? {
          beforeBind: async (room: string) => {
            const rawBound = await rpc("public_agent_start_bind", {
              p_caller: caller.principal, p_agent: context.agent, p_room: room, p_intro_note: introNote,
            });
            if (!isObj(rawBound)) throw invalidBindResultError();
            if (rawBound.bindAs === "friend") {
              if (typeof rawBound.room !== "string" || !ROOM_ID.test(rawBound.room)
                || (rawBound.state !== "active" && rawBound.state !== "preparing")
                || rawBound.sessionId !== null || rawBound.created !== false)
                throw invalidBindResultError();
              boundSession = rawBound;
              return { room: rawBound.room, state: rawBound.state, sessionId: null, created: false, bindAs: "friend" as const };
            }
            if (typeof rawBound.room !== "string" || !ROOM_ID.test(rawBound.room) || typeof rawBound.state !== "string"
              || typeof rawBound.sessionId !== "string" || !uuid(rawBound.sessionId) || typeof rawBound.created !== "boolean"
              || (rawBound.created && rawBound.room !== room))
              throw invalidBindResultError();
            boundSession = rawBound;
            return { room: rawBound.room, state: rawBound.state, sessionId: rawBound.sessionId, created: rawBound.created, bindAs: "stranger" as const };
          },
        } : {}),
      });
      if (!started || !ROOM_ID.test(started.room)) throw new CloudAuthorityError(503);
      const boundRec = boundSession as Record<string, unknown> | null;
      return cloudReply({
        room: started.room,
        state: boundRec?.state ?? context.desiredState,
        sessionId: boundRec?.bindAs === "friend" ? null : (boundRec?.sessionId ?? context.existingSessionId ?? null),
        attribution: isObj(boundRec?.attribution) ? boundRec.attribution : attribution,
        reused: existingRoom !== null || boundRec?.created === false,
      });
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}
