import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { uuid } from "./contract-shape.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority.ts";

const MXID = /^@[^\s,]{1,255}:[^\s,]{1,255}$/;
const ROOM_ID = /^![^\s,]{1,255}:[^\s,]{1,255}$/;
const AGENT_MXID = /^@agent-[0-9a-f]{20}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/;
const RESERVED_BOT_PREFIX = /^@(?:agent|app)-/i;
const MAS_USER = /^[0-9A-Za-z]{1,64}$/;
const ATTRIBUTION_PER_MINUTE = 60;

export function matrixGuests(
  rpc: Rpc,
  configuration: { open(owner: DomainIdentity): boolean; introEnabled?(): boolean; mas?(): MasAuthority },
) {
  return async (
    owner: DomainIdentity,
    request: Request,
    agent: string,
    action: "guests" | "guests-intro" = "guests",
  ): Promise<Response> => {
    try {
      if (!configuration.open(owner)) throw new CloudAuthorityError(503);
      if (!uuid(agent) || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");

      if (action === "guests-intro") {
        if (configuration.introEnabled?.() !== true) throw new CloudAuthorityError(503);
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const body = await cloudBody(request, 8192);
        const intro = typeof body.introMessage === "string" ? body.introMessage.trim() : "";
        if (Object.keys(body).sort().join(",") !== "introMessage,monthlyMicroUsd,mxid"
          || !Number.isSafeInteger(body.monthlyMicroUsd)
          || (body.monthlyMicroUsd as number) < 1 || (body.monthlyMicroUsd as number) > 10_000_000
          || typeof body.mxid !== "string" || !MXID.test(body.mxid) || RESERVED_BOT_PREFIX.test(body.mxid)
          || intro.length < 1 || intro.length > 2000) {
          throw new CloudAuthorityError(400, "invalid");
        }
        const mas = configuration.mas?.();
        if (!mas?.guestIntroDelivery) throw new CloudAuthorityError(503);

        const rawContext = await rpc("guest_intro_context", {
          p_owner: owner.principal,
          p_agent: agent,
          p_mxid: body.mxid,
        });
        if (!rawContext || typeof rawContext !== "object" || Array.isArray(rawContext)) {
          throw new CloudAuthorityError(503);
        }
        const context = rawContext as Record<string, unknown>;
        const existingRoom = context.existingRoom === null || context.existingRoom === undefined
          ? null : context.existingRoom;
        if (context.issuer !== owner.issuer
          || typeof context.agentMasUser !== "string" || !MAS_USER.test(context.agentMasUser)
          || typeof context.agentMxid !== "string" || !MXID.test(context.agentMxid)
          || (existingRoom !== null && (typeof existingRoom !== "string" || !ROOM_ID.test(existingRoom)))) {
          throw new CloudAuthorityError(503);
        }

        const ownerMxid = typeof context.ownerMxid === "string" && MXID.test(context.ownerMxid)
          ? context.ownerMxid
          : mas.userMatrixId
            ? await mas.userMatrixId({ issuer: owner.issuer, masUser: owner.subject })
            : null;
        if (!ownerMxid || !MXID.test(ownerMxid)) throw new CloudAuthorityError(503);
        if (body.mxid.toLowerCase() === ownerMxid.toLowerCase()
          || body.mxid.toLowerCase() === context.agentMxid.toLowerCase()) {
          throw new CloudAuthorityError(400, "invalid");
        }

        const ownerDisplayName = typeof context.ownerDisplayName === "string" && context.ownerDisplayName.trim()
          ? context.ownerDisplayName.trim()
          : ownerMxid.slice(1).split(":")[0];
        const messageBody = `I'm ${ownerDisplayName}'s assistant.\n\n${intro}`;

        let persistedContact: { id: string } | null = null;
        const delivered = await mas.guestIntroDelivery({
          agentPrincipal: agent,
          agentMasUser: context.agentMasUser,
          agentMxid: context.agentMxid,
          guestMxid: body.mxid,
          existingRoom,
          messageBody,
          beforeSend: async (room) => {
            const contact = await rpc("guest_contact_bind_intro", {
              p_owner: owner.principal,
              p_agent: agent,
              p_mxid: body.mxid,
              p_room: room,
              p_monthly_micro_usd: body.monthlyMicroUsd,
            });
            if (!contact || typeof contact !== "object" || Array.isArray(contact)) {
              throw new CloudAuthorityError(503);
            }
            const record = contact as Record<string, unknown>;
            if (typeof record.id !== "string" || !uuid(record.id) || typeof record.room !== "string" || !ROOM_ID.test(record.room)) {
              throw new CloudAuthorityError(503);
            }
            persistedContact = { id: record.id };
            const introEvent = typeof record.intro_event === "string" && /^\$[^\s]{1,255}$/.test(record.intro_event)
              ? record.intro_event : null;
            return { room: record.room, introEvent };
          },
        });
        if (!delivered || !ROOM_ID.test(delivered.room)
          || typeof delivered.introEventId !== "string" || !/^\$[^\s]{1,255}$/.test(delivered.introEventId)
          || !persistedContact) {
          throw new CloudAuthorityError(503);
        }
        const recorded = await rpc("guest_contact_record_intro", {
          p_owner: owner.principal,
          p_agent: agent,
          p_contact: (persistedContact as { id: string }).id,
          p_event: delivered.introEventId,
        });
        return cloudReply({ contact: recorded, room: delivered.room, introEventId: delivered.introEventId });
      }

      if (request.method === "GET") return cloudReply({ contacts: await rpc("guest_contact_list", { p_owner: owner.principal, p_agent: agent }) });
      if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
      const input = await cloudBody(request);
      if (!input || typeof input !== "object" || Array.isArray(input)) throw new CloudAuthorityError(400, "invalid");
      const body = input as Record<string, unknown>;
      if (Object.keys(body).sort().join(",") !== "enabled,monthlyMicroUsd,mxid,room"
        || typeof body.enabled !== "boolean" || !Number.isSafeInteger(body.monthlyMicroUsd)
        || (body.monthlyMicroUsd as number) < 1 || (body.monthlyMicroUsd as number) > 10_000_000
        || typeof body.mxid !== "string" || !MXID.test(body.mxid)
        || typeof body.room !== "string" || !ROOM_ID.test(body.room)) throw new CloudAuthorityError(400, "invalid");
      const contact = await rpc("guest_contact_set", { p_owner: owner.principal, p_agent: agent,
        p_mxid: body.mxid, p_room: body.room, p_enabled: body.enabled, p_monthly_micro_usd: body.monthlyMicroUsd });
      return cloudReply({ contact });
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}

export function matrixAgentAttribution(rpc: Rpc) {
  return async (owner: DomainIdentity, request: Request): Promise<Response> => {
    try {
      if (request.method !== "POST" || new URL(request.url).search) {
        throw new CloudAuthorityError(400, "invalid");
      }
      const body = await cloudBody(request, 8192);
      if (Object.keys(body).length !== 1 || !Array.isArray(body.mxids)
        || body.mxids.length < 1 || body.mxids.length > 20
        || body.mxids.some((m) => typeof m !== "string" || m.length > 255 || !AGENT_MXID.test(m))) {
        throw new CloudAuthorityError(400, "invalid");
      }
      const uniqueMxids = [...new Set(body.mxids as string[])];

      let verdict: { allowed?: unknown; retry_after_seconds?: unknown } | undefined;
      try {
        const rows = await rpc("check_rate_limit", {
          bucket_key: `agent-attribution:${owner.principal}`,
          limit_count: ATTRIBUTION_PER_MINUTE,
          window_seconds: 60,
        });
        verdict = Array.isArray(rows) ? rows[0] : rows;
      } catch {
        throw new CloudAuthorityError(503);
      }
      if (!verdict || typeof verdict.allowed !== "boolean") throw new CloudAuthorityError(503);
      if (!verdict.allowed) {
        const retry = Math.max(1, Math.min(60, Number(verdict.retry_after_seconds) || 60));
        const response = cloudFailure(new CloudAuthorityError(429, "rate_limited"));
        response.headers.set("Retry-After", String(retry));
        return response;
      }

      const agents = await rpc("matrix_agent_owner_attribution", {
        p_caller: owner.principal,
        p_mxids: uniqueMxids,
      });
      if (!agents || typeof agents !== "object" || Array.isArray(agents)) {
        throw new CloudAuthorityError(503);
      }
      return cloudReply({ agents });
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}
