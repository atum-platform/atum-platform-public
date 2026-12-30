import { canonicalAgentRows, canonicalRoomId } from "./canonical-room.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;

const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);

/**
 * GET /cloud/controller/executors/{executorId}/conversation.
 *
 * The controller credential derives the owner and agent from its live enrollment. The existing
 * owner projection supplies migration 0312's canonical room mapping; no caller can name an owner,
 * agent or room and this read requires no MAS operator-status round trip.
 */
export async function controllerConversationRoom(input: Omit<ControllerAuthorityInput, "mas"> & { request: Request }) {
  if (input.request.method !== "GET" || input.request.body !== null || new URL(input.request.url).search
    || !UUID.test(input.executor)) throw new CloudAuthorityError(400, "invalid");
  const binding = await controllerCloudBinding(input);
  const rows = canonicalAgentRows(await input.rpc("matrix_agents_projection", {
    p_owner: binding.ownerPrincipal,
  }));
  const matches = rows.filter(row => object(row)
    && row.principal === binding.agentPrincipal
    && row.agentPrincipal === binding.agentPrincipal);
  if (matches.length !== 1) throw new CloudAuthorityError(503, "binding_invalid");
  return {
    profile: "atum.controller-agent-conversation/1" as const,
    roomId: canonicalRoomId((matches[0] as Record<string, unknown>).roomId),
  };
}
