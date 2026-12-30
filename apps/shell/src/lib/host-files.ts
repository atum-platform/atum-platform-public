import { BoundaryError, failure, reply } from "./connection-device-flow.ts";
import { wsOperationInput } from "./cloud-workspace-input.ts";
import { admitHostBackend, boundaryOf, isRecord, type HostBackendDeps } from "./host-backend.ts";
import type { Rpc } from "./matrix-authority.ts";

interface HostFilesDeps extends HostBackendDeps { rpc: Rpc }
const HOST_FIELDS = ["processCredentialId", "operationId", "owner", "agent", "generation"] as const;
const PLACEHOLDER_LEASE = "00000000-0000-4000-8000-000000000000";
const STATES = new Set(["active", "pending", "none", "terminal", "recorded", "abandoned", "denied", "revoked"]);

/** The host form of a drive-ingress workspace step: the controller form with `leaseToken` replaced
 * by the process's own identity. The ws_* validators are the controller route's, applied to the
 * form with those fields swapped, so one definition of every shape serves both paths. */
function hostWorkspaceInput(body: Record<string, unknown>, agent: string): Record<string, unknown> {
  if (body.executorId !== agent || "leaseToken" in body) throw new BoundaryError(400);
  const controllerForm: Record<string, unknown> = { ...body };
  for (const field of HOST_FIELDS) delete controllerForm[field];
  if (controllerForm.operation !== "ws_grant") controllerForm.leaseToken = PLACEHOLDER_LEASE;
  try { wsOperationInput(controllerForm); } catch { throw new BoundaryError(400); }
  return body;
}

/** POST /cloud/host/files: drive-ingress forwards a Hermes agent's host headers and one ws_* step.
 * SQL is the authority (supabase/migrations/0473); this route only validates the shape and
 * keeps the controller credential out of the path. */
export function hostFiles(deps: HostFilesDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential, body } = await admitHostBackend(request, deps,
        value => HOST_FIELDS.every(field => field in value) && typeof value.operation === "string", 65_536);
      const input = hostWorkspaceInput(body, authority.agent);
      const result = await deps.rpc("agent_runtime_file_operation", { p_credential: credential, p_input: input });
      if (!isRecord(result) || typeof result.state !== "string" || !STATES.has(result.state)) throw new BoundaryError(503);
      return reply(result);
    } catch (error) { return failure(boundaryOf(error)); }
  };
}
