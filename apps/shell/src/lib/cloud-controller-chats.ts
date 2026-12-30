import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import { cloudBody, cloudReply } from "./matrix-cloud-domain.ts";
import type { MatrixChatsDomain } from "./matrix-chats.ts";

const BODY_BYTES = 4096;

/**
 * POST `executors/{id}/chats` (atum.agent-chats/1): the cloud agent's read-only view of its owner's
 * chats. The controller credential names an executor; the executor names its agent and owner (read
 * again after the call, like `controllerDiscovery`), so a binding that changed while Synapse answered
 * discards the answer. The body is the tool's arguments and nothing else; the owner is never named.
 * Failures that are the contract's own (invalid, rate_limited, unavailable) answer `{error: code}`;
 * credential and binding failures keep the cloud family's `matrix_<status>` shape.
 */
export async function controllerChats(input: ControllerAuthorityInput & { request: Request; chats: MatrixChatsDomain | undefined }) {
  const { request, rpc, issuer } = input;
  let body: Record<string, unknown>;
  try {
    if (request.method !== "POST" || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");
    body = await cloudBody(request, BODY_BYTES);
  } catch (error) {
    if (error instanceof CloudAuthorityError && error.status === 400) return cloudReply({ error: "invalid" }, 400);
    throw error;
  }
  const readBinding = async () => {
    const binding = await controllerCloudBinding(input);
    const status = await rpc("cloud_execution_status", { p_owner: binding.ownerPrincipal });
    if (!Array.isArray(status?.agents)) throw new CloudAuthorityError(503, "store_unavailable");
    const rows = status.agents.filter((row: any) => row?.agentPrincipal === binding.agentPrincipal);
    if (rows.length !== 1 || rows[0].executor !== "cloud" || !["ready", "busy"].includes(rows[0].readiness)
      || rows[0].enrollment?.state !== "active" || rows[0].enrollment?.trust !== "trusted") throw new CloudAuthorityError(403);
    return binding;
  };
  const binding = await readBinding();
  await activeCloudParticipants(input.mas, issuer, binding);
  if (!input.chats) throw new CloudAuthorityError(503, "not_configured");
  const answer = await input.chats({ principal: binding.ownerPrincipal, issuer, masUser: binding.ownerMasUser }, body,
    { route: "cloud", agent: binding.agentPrincipal });
  const current = await readBinding();
  if (["ownerPrincipal", "agentPrincipal", "masUser", "ownerMasUser", "deviceId"].some(
    (key) => current[key as keyof typeof current] !== binding[key as keyof typeof binding])) throw new CloudAuthorityError(403);
  await activeCloudParticipants(input.mas, issuer, current);
  const response = cloudReply(answer.body, answer.status);
  for (const [name, value] of Object.entries(answer.headers ?? {})) response.headers.set(name, value);
  return response;
}
