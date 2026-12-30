import {
  ContactFactsResponseSchema,
  HostContactsSourceSchema,
  type ContactFactsResponse,
} from "@atum/protocol/contacts";
import { BoundaryError, failure, reply } from "./connection-device-flow.ts";
import {
  admitHostBackend,
  boundaryOf,
  isRecord,
  reauthenticateHost,
  type HostBackendDeps,
} from "./host-backend.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";

export interface HostContactsDeps extends HostBackendDeps {
  rpc: Rpc;
  synapse: Pick<MasAuthority, "synapseRoomState" | "synapseRoomEvent">;
}

const MATRIX_USER_RE = /^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u;

function verifyPrivatePlainOwnerTurn(
  current: unknown,
  context: unknown,
  expected: { room: string; event: string; ownerUser: string; agentUser: string },
): boolean {
  if (!isRecord(current) || !isRecord(context) || !isRecord(context.event)) return false;

  // Both current room state and event-context room state must be an unencrypted,
  // non-tombstoned private pair room containing exactly owner + agent as joined members.
  for (const state of [current.state, context.state]) {
    if (!Array.isArray(state)) return false;
    const activeMembers = state.filter(
      (entry): entry is Record<string, unknown> =>
        isRecord(entry)
        && entry.type === "m.room.member"
        && isRecord(entry.content)
        && (entry.content.membership === "join" || entry.content.membership === "invite"),
    );
    if (activeMembers.length !== 2) return false;
    const bothJoined = [expected.ownerUser, expected.agentUser].every(user =>
      activeMembers.some(
        entry =>
          entry.state_key === user
          && isRecord(entry.content)
          && entry.content.membership === "join",
      ),
    );
    if (!bothJoined) return false;
    if (state.some(entry => isRecord(entry) && (entry.type === "m.room.encryption" || entry.type === "m.room.tombstone"))) {
      return false;
    }
  }

  const event = context.event;
  if (
    event.event_id !== expected.event
    || event.room_id !== expected.room
    || event.sender !== expected.ownerUser
    || event.type !== "m.room.message"
    || !isRecord(event.content)
    || event.content.msgtype !== "m.text"
    || typeof event.content.body !== "string"
  ) {
    return false;
  }

  const unsigned = isRecord(event.unsigned) ? event.unsigned : null;
  if (unsigned?.redacted_because) return false;
  const relations = unsigned && isRecord(unsigned["m.relations"]) ? unsigned["m.relations"] : null;
  if (relations?.["m.replace"]) return false;
  const relatesTo = isRecord(event.content["m.relates_to"]) ? event.content["m.relates_to"] : null;
  if (relatesTo?.rel_type === "m.replace") return false;

  return true;
}

function parseHostContactsPayload(
  raw: unknown,
  authority: { owner: string; agent: string; generation: number },
  expectedRoom: string,
): { room: string; ownerUser: string; agentUser: string; rawContactFacts: unknown } {
  if (!isRecord(raw)) throw new BoundaryError(503);
  if (
    raw.owner !== authority.owner
    || raw.agent !== authority.agent
    || raw.generation !== authority.generation
  ) {
    throw new BoundaryError(403);
  }
  if (
    typeof raw.room !== "string"
    || typeof raw.ownerUser !== "string"
    || !MATRIX_USER_RE.test(raw.ownerUser)
    || typeof raw.agentUser !== "string"
    || !MATRIX_USER_RE.test(raw.agentUser)
  ) {
    throw new BoundaryError(503);
  }
  if (raw.room !== expectedRoom) throw new BoundaryError(403);
  return {
    room: raw.room,
    ownerUser: raw.ownerUser,
    agentUser: raw.agentUser,
    rawContactFacts: raw.contactFacts,
  };
}

/**
 * Read B (personal, native Hermes): `POST /api/matrix/v1/cloud/host/contacts`.
 * Admits enrolled host + live personal runtime bearer, verifies owner_turn event in the
 * exact unencrypted private pair room via Synapse, re-reads authoritative SQL contact facts
 * AFTER Synapse I/O (failing closed on any binding/room drift or revocation), re-authenticates
 * the host after I/O, and returns active contact facts only (never `note`).
 */
export function hostContacts(deps: HostContactsDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential, body } = await admitHostBackend(request, deps, [
        "agent",
        "generation",
        "operationId",
        "owner",
        "processCredentialId",
        "source",
      ]);

      const parsedSource = HostContactsSourceSchema.safeParse(body.source);
      if (!parsedSource.success) throw new BoundaryError(400);
      const source = parsedSource.data;

      if (!deps.synapse.synapseRoomState || !deps.synapse.synapseRoomEvent) {
        throw new BoundaryError(503);
      }

      // Initial SQL lookup to resolve the authorized pair room and participant MXIDs.
      // Pre-Synapse contactFacts are intentionally discarded; only post-Synapse SQL facts are returned.
      const initial = parseHostContactsPayload(
        await deps.rpc("agent_runtime_host_contacts", { p_credential: credential }),
        authority,
        source.room,
      );

      const [currentState, eventContext] = await Promise.all([
        deps.synapse.synapseRoomState(source.room),
        deps.synapse.synapseRoomEvent(source.room, source.event),
      ]);

      if (
        !verifyPrivatePlainOwnerTurn(currentState, eventContext, {
          room: initial.room,
          event: source.event,
          ownerUser: initial.ownerUser,
          agentUser: initial.agentUser,
        })
      ) {
        throw new BoundaryError(403);
      }

      // Authoritative post-Synapse SQL read so contacts deleted or subjects suspended
      // while Synapse I/O was in flight are never returned, and binding/room drift fails closed.
      const fresh = parseHostContactsPayload(
        await deps.rpc("agent_runtime_host_contacts", { p_credential: credential }),
        authority,
        initial.room,
      );
      if (
        fresh.ownerUser !== initial.ownerUser
        || fresh.agentUser !== initial.agentUser
      ) {
        throw new BoundaryError(403);
      }

      const factsParsed = ContactFactsResponseSchema.safeParse(fresh.rawContactFacts);
      if (!factsParsed.success) throw new BoundaryError(503);
      const contactFacts: ContactFactsResponse = factsParsed.data;

      await reauthenticateHost(request, deps, authority);
      return reply(contactFacts);
    } catch (error) {
      return failure(boundaryOf(error));
    }
  };
}
