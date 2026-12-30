import { activeCloudParticipants } from "./cloud-controller-definition.ts";
import { agentProfileInput, agentProfileResult } from "./cloud-controller-agent-profiles.ts";
import { BoundaryError, failure, reply } from "./connection-device-flow.ts";
import { admitHostBackend, boundaryOf, hostIdentityFields, isRecord, type HostBackendDeps } from "./host-backend.ts";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "./matrix-authority.ts";
import type { MatrixAgentAvatar } from "./matrix-agent-avatar.ts";

interface HostProfilesDeps extends HostBackendDeps {
  issuer: string; rpc: Rpc; mas: Pick<MasAuthority, "userStatus">; avatar?: MatrixAgentAvatar;
}
// A 2 MiB canonical photo expands to about 2.8 MiB in base64 JSON: the controller route's bound.
const BODY_BYTES = 3 * 1024 * 1024;
const AVATAR_ERRORS: Record<number, string> = { 400: "invalid", 403: "denied", 404: "missing", 409: "conflict" };

/** The runtime's own agent reads and edits profiles, with 0220's roster rules (SQL derives the origin
 * from the bearer). Matrix participants are checked as for chats, around the one write that touches Matrix. */
export function hostProfiles(deps: HostProfilesDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential, body } = await admitHostBackend(request, deps,
        ["agent", "generation", "operationId", "owner", "payload", "processCredentialId"], BODY_BYTES);
      let payload: ReturnType<typeof agentProfileInput>;
      try { payload = agentProfileInput(body.payload); } catch { throw new BoundaryError(400); }
      const readBinding = async () => {
        const current = await deps.rpc("agent_runtime_chats_binding", { p_credential: credential, p_issuer: deps.issuer });
        if (!isRecord(current)) throw new BoundaryError(503);
        if (hostIdentityFields.some(field => current[field] !== authority[field]) || current.issuer !== deps.issuer) throw new BoundaryError(403);
        if (![current.ownerMasUser, current.masUser].every(value => typeof value === "string" && /^[A-Za-z0-9]{1,64}$/.test(value)))
          throw new BoundaryError(503);
        return current as { owner: string; agent: string; masUser: string; ownerMasUser: string };
      };
      const binding = await readBinding();
      await activeCloudParticipants(deps.mas, deps.issuer, binding);
      const profiles = (input: unknown) => deps.rpc("agent_runtime_agent_profiles", { p_credential: credential, p_input: input });
      let result: unknown;
      if (payload.operation === "avatar") {
        if (!deps.avatar) throw new BoundaryError(503);
        try { await deps.avatar(binding.owner, binding.agent, payload.target ?? binding.agent, payload.avatar); }
        catch (error) {
          if (error instanceof MatrixAuthorityError) return reply({ error: AVATAR_ERRORS[error.status] ?? "unavailable" });
          throw error;
        }
        result = await profiles({ operation: "read", ...(payload.target === undefined ? {} : { target: payload.target }) });
      } else result = await profiles(payload);
      const after = await readBinding();
      if (after.ownerMasUser !== binding.ownerMasUser || after.masUser !== binding.masUser) throw new BoundaryError(403);
      await activeCloudParticipants(deps.mas, deps.issuer, after);
      return reply(agentProfileResult(result, authority.agent, authority.agent));
    } catch (error) { return failure(boundaryOf(error)); }
  };
}
