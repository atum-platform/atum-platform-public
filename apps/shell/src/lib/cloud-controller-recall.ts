import { ManagedRecallRequestSchema } from "@atum/protocol";

import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import { cloudBody, cloudReply } from "./matrix-cloud-domain.ts";
import type { MatrixRecallDomain } from "./managed-recall.ts";

const BODY_BYTES = 16_384;

/**
 * The cloud controller equivalent of the native owner-token recall route.
 * The executor credential derives both owner and agent, and both bindings are
 * re-read after retrieval so revocation or reassignment discards the answer.
 */
export async function controllerRecall(input: ControllerAuthorityInput & {
  request: Request;
  recall: MatrixRecallDomain | undefined;
}) {
  const { request, rpc, issuer } = input;
  let body: unknown;
  try {
    if (request.method !== "POST" || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");
    body = await cloudBody(request, BODY_BYTES);
  } catch (error) {
    if (error instanceof CloudAuthorityError && error.status === 400) return cloudReply({ error: "invalid" }, 400);
    throw error;
  }
  const parsed = ManagedRecallRequestSchema.safeParse(body);
  if (!parsed.success) return cloudReply({ error: "invalid" }, 400);

  const readBinding = async () => {
    const binding = await controllerCloudBinding(input);
    const status = await rpc("cloud_execution_status", { p_owner: binding.ownerPrincipal });
    if (!Array.isArray(status?.agents)) throw new CloudAuthorityError(503, "store_unavailable");
    const rows = status.agents.filter((row: any) => row?.agentPrincipal === binding.agentPrincipal);
    if (rows.length !== 1 || rows[0].executor !== "cloud" || !["ready", "busy"].includes(rows[0].readiness)
      || rows[0].enrollment?.state !== "active" || rows[0].enrollment?.trust !== "trusted") {
      throw new CloudAuthorityError(403);
    }
    return binding;
  };

  const binding = await readBinding();
  await activeCloudParticipants(input.mas, issuer, binding);
  if (parsed.data.agentPrincipal !== binding.agentPrincipal) throw new CloudAuthorityError(403);
  if (!input.recall) throw new CloudAuthorityError(503, "not_configured");
  const answer = await input.recall(
    { principal: binding.ownerPrincipal, issuer },
    binding.agentPrincipal,
    parsed.data,
    { route: "cloud", signal: request.signal },
  );
  const current = await readBinding();
  if (["ownerPrincipal", "agentPrincipal", "masUser", "ownerMasUser", "deviceId"].some(
    (key) => current[key as keyof typeof current] !== binding[key as keyof typeof binding])) {
    throw new CloudAuthorityError(403);
  }
  await activeCloudParticipants(input.mas, issuer, current);
  return cloudReply(answer.body, answer.status);
}
