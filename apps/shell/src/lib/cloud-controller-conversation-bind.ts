import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import { cloudBody } from "./matrix-cloud-domain.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const ROOM = /^![!-~]{1,1023}$/u;
const MATRIX_USER = /^@[!-9;-~]+:[!-~]+$/u;
const ASSISTANT_ROOM_TYPE = "io.atum.assistant";

const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);

/**
 * Pure proof that a Synapse room-state snapshot is exactly this owner's and this agent's
 * direct assistant conversation: the typed assistant room, an invite/knock join rule, and
 * exactly two active members, both joined.  A group, a company room, or a room holding any
 * other participant never qualifies, so binding cannot record it as the agent's canonical room.
 */
export function verifiedAgentDirectRoom(
  snapshot: unknown,
  roomId: string,
  ownerUserId: string,
  agentUserId: string,
): boolean {
  if (!ROOM.test(roomId) || !MATRIX_USER.test(ownerUserId) || !MATRIX_USER.test(agentUserId)
    || ownerUserId === agentUserId || !object(snapshot) || !Array.isArray(snapshot.state)
    || snapshot.state.length > 128) return false;

  let createSeen = false;
  let tombstoneSeen = false;
  let joinRule: string | null = null;
  const members = new Map<string, { membership: "join" | "invite"; sender: unknown }>();
  for (const raw of snapshot.state) {
    if (!object(raw) || typeof raw.type !== "string" || typeof raw.state_key !== "string" || !object(raw.content)) return false;
    if (raw.type === "m.room.create" && raw.state_key === "") {
      if (createSeen || raw.content.type !== ASSISTANT_ROOM_TYPE
        || (raw.sender !== ownerUserId && raw.sender !== agentUserId)
        || (raw.content.creator !== undefined && raw.content.creator !== ownerUserId && raw.content.creator !== agentUserId)) return false;
      createSeen = true;
    } else if (raw.type === "m.room.tombstone" && raw.state_key === "") {
      tombstoneSeen = true;
    } else if (raw.type === "m.room.join_rules" && raw.state_key === "") {
      if (joinRule !== null || !["invite", "knock"].includes(String(raw.content.join_rule))) return false;
      joinRule = String(raw.content.join_rule);
    } else if (raw.type === "m.room.member") {
      const membership = raw.content.membership;
      if (membership === "join" || membership === "invite") {
        if (!MATRIX_USER.test(raw.state_key) || members.has(raw.state_key)) return false;
        members.set(raw.state_key, { membership, sender: raw.sender });
      }
    }
  }
  const owner = members.get(ownerUserId);
  // A phone/sign-up assistant is created by its agent: the owner may still be on the agent's
  // invitation when the controller binds that room.  The agent itself must have joined.
  const ownerAdmitted = owner?.membership === "join"
    || (owner?.membership === "invite" && owner.sender === agentUserId);
  return createSeen && !tombstoneSeen && joinRule !== null && members.size === 2
    && ownerAdmitted && members.get(agentUserId)?.membership === "join";
}

/**
 * POST /cloud/controller/executors/{executorId}/conversation.
 *
 * The controller credential derives the owner and agent from its live enrollment, and the request
 * may only name one room.  Before the platform records that room as canonical it proves, through
 * Synapse, that the room is exactly the owner-and-agent direct assistant conversation.  The
 * existing lifecycle RPC still owns the binding, conflict, and canonical record semantics.
 */
export async function controllerConversationBind(input: ControllerAuthorityInput & { request: Request }) {
  if (input.request.method !== "POST" || new URL(input.request.url).search || !UUID.test(input.executor)) {
    throw new CloudAuthorityError(400, "invalid");
  }
  const body = await cloudBody(input.request, 4096);
  if (Object.keys(body).join(",") !== "roomId" || typeof body.roomId !== "string" || !ROOM.test(body.roomId)) {
    throw new CloudAuthorityError(400, "invalid");
  }
  const binding = await controllerCloudBinding(input);
  if (!binding.userId || !MATRIX_USER.test(binding.userId)) throw new CloudAuthorityError(503, "binding_invalid");
  if (!input.mas.userMatrixId || !input.mas.synapseRoomState) throw new CloudAuthorityError(503, "not_configured");
  let ownerUserId: string;
  let state: unknown;
  try {
    ownerUserId = await input.mas.userMatrixId({ issuer: binding.issuer, masUser: binding.ownerMasUser });
    state = await input.mas.synapseRoomState(body.roomId);
  } catch {
    throw new CloudAuthorityError(503, "mas_unavailable");
  }
  if (state === null || !verifiedAgentDirectRoom(state, body.roomId, ownerUserId, binding.userId)) {
    throw new CloudAuthorityError(409, "room_mismatch");
  }
  return input.rpc("cloud_controller_agent_lifecycle_room", {
    p_controller: input.controller,
    p_executor: input.executor,
    p_credential_digest: input.digest,
    p_room: body.roomId,
  });
}
