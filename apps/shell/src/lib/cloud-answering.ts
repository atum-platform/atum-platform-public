import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { array, int, object, oneOf, shape, timestamp, uuid } from "./contract-shape.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";

// POST /api/matrix/v1/agents/{agentPrincipal}/answering, body {mode, expectedMode}
// (S1 build plan §3.1; contract spec/cloud-answering/v1). Switching to `cloud` needs an active,
// trusted cloud enrollment and fences the agent's local entry points (0179); switching back to
// `local` waits until no cloud turn is taken (0182). The switch stops the agent's local
// executors in SQL; their MAS sessions are then revoked through the same executor path an agent's
// retirement uses, at most 8 per call, and a repeated request continues the cleanup.

export type MatrixAnsweringResource = { kind: "agent"; id: string; action: "answering" };
const answeringRequest = shape({ mode: oneOf("local", "cloud"), expectedMode: oneOf("local", "cloud") });

export function matrixAnswering(rpc: Rpc, configuration: { open(owner: DomainIdentity): boolean }) {
  return async (owner: DomainIdentity, request: Request, agentPrincipal: string,
    revokeExecutor: (executorId: string) => Promise<unknown>): Promise<Response> => {
    try {
      if (!configuration.open(owner)) throw new CloudAuthorityError(503);
      if (request.method !== "POST" || new URL(request.url).search || !uuid(agentPrincipal)) throw new CloudAuthorityError(400, "invalid");
      const input = await cloudBody(request);
      if (!answeringRequest(input)) throw new CloudAuthorityError(400, "invalid");
      const result = await rpc("matrix_agent_set_answering_mode", { p_owner: owner.principal, p_agent: agentPrincipal,
        p_mode: input.mode, p_expected: input.expectedMode });
      const revocations = object(result) ? result._revocations : undefined;
      if (!object(result) || result.agentPrincipal !== agentPrincipal || result.mode !== input.mode || !timestamp(result.changedAt)
        || !shape({ executors: array(uuid, 8, true), knownPending: int(0) })(revocations)
        || (revocations as { knownPending: number }).knownPending < (revocations as { executors: string[] }).executors.length)
        throw new CloudAuthorityError(503);
      // Best effort, as retirement: a session left behind cannot rotate and expires within the hour.
      await Promise.allSettled((revocations as { executors: string[] }).executors.map(executorId => revokeExecutor(executorId)));
      return cloudReply({ agentPrincipal, mode: result.mode, changedAt: result.changedAt });
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}
