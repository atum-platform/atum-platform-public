import { activeCloudParticipants } from "./cloud-controller-definition.ts";
import { BoundaryError, failure, reply } from "./connection-device-flow.ts";
import { admitHostBackend, boundaryOf, hostIdentityFields, isRecord, type HostBackendDeps } from "./host-backend.ts";
import type { MasAuthority, MatrixAppWorkspace, Rpc } from "./matrix-authority.ts";
import type { MatrixStoreDomain } from "./matrix-store.ts";

interface HostDiscoveryDeps extends HostBackendDeps {
  issuer: string; rpc: Rpc; mas: Pick<MasAuthority, "userStatus">; store: MatrixStoreDomain; apps?: MatrixAppWorkspace;
}

/** Public catalogs only, for the runtime's own owner: no launch credential, private instructions or
 * purchase authority (controllerDiscovery's rule, with the bearer in place of the controller). */
export function hostDiscovery(deps: HostDiscoveryDeps, catalog: "store" | "apps") {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential } = await admitHostBackend(request, deps,
        ["agent", "generation", "operationId", "owner", "processCredentialId"]);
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
      const owner = { principal: binding.owner, issuer: deps.issuer, subject: binding.ownerMasUser };
      // Understanding hints only, as the controller's read: not a claim that a cloud runtime can install a skill.
      const read = new Request(new URL("/api/matrix/v1/store/catalog", request.url), {
        headers: { "Atum-Store-Capabilities": "store.ownership.1,skills.prefix.1,agents.schedules.1" }, signal: request.signal });
      const result = catalog === "store"
        ? await deps.store(owner, read, { kind: "store", action: "catalog" })
        : deps.apps ? await deps.apps(owner, "apps", null) : (() => { throw new BoundaryError(503); })();
      const after = await readBinding();
      if (after.ownerMasUser !== binding.ownerMasUser || after.masUser !== binding.masUser) throw new BoundaryError(403);
      await activeCloudParticipants(deps.mas, deps.issuer, after);
      return reply({ executorId: authority.agent, agentPrincipal: authority.agent, catalog, result });
    } catch (error) { return failure(boundaryOf(error)); }
  };
}
