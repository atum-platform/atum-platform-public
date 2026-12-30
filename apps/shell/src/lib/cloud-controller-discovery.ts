import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import type { MatrixAppWorkspace } from "./matrix-authority.ts";
import type { MatrixStoreDomain } from "./matrix-store.ts";

/** Public catalogs only. No launch credential, private instructions or purchase authority. */
export async function controllerDiscovery(input: ControllerAuthorityInput & {
  request: Request; catalog: "store" | "apps"; store: MatrixStoreDomain; apps?: MatrixAppWorkspace;
}) {
  const { request, catalog, rpc, executor, issuer } = input;
  if (request.method !== "GET" || new URL(request.url).search || request.body !== null)
    throw new CloudAuthorityError(400, "invalid");
  const readBinding = async () => {
    const binding = await controllerCloudBinding(input);
    const status = await rpc("cloud_execution_status", { p_owner: binding.ownerPrincipal });
    if (!Array.isArray(status?.agents)) throw new CloudAuthorityError(503, "store_unavailable");
    const rows = status.agents.filter((row: any) => row?.agentPrincipal === binding.agentPrincipal);
    if (rows.length !== 1 || rows[0].executor !== "cloud" || !["ready", "busy"].includes(rows[0].readiness)
      || rows[0].enrollment?.state !== "active" || rows[0].enrollment?.trust !== "trusted")
      throw new CloudAuthorityError(403);
    return binding;
  };
  const binding = await readBinding();
  await activeCloudParticipants(input.mas, issuer, binding);
  const owner = { principal: binding.ownerPrincipal, issuer, subject: binding.ownerMasUser };
  // Understanding hints only: fixed, not model-selected delivery/install grants. This read
  // does not claim that a cloud runtime can install a Hub skill or render desktop pets.
  const read = new Request(new URL("/api/matrix/v1/store/catalog", request.url), {
    headers: { "Atum-Store-Capabilities": "store.ownership.1,skills.prefix.1,agents.schedules.1" },
    signal: request.signal,
  });
  const result = catalog === "store"
    ? await input.store(owner, read, { kind: "store", action: "catalog" })
    : input.apps ? await input.apps(owner, "apps", null) : (() => { throw new CloudAuthorityError(503, "not_configured"); })();
  const current = await readBinding();
  if (["ownerPrincipal", "agentPrincipal", "masUser", "ownerMasUser", "deviceId"].some(
    key => current[key as keyof typeof current] !== binding[key as keyof typeof binding])) throw new CloudAuthorityError(403);
  await activeCloudParticipants(input.mas, issuer, current);
  return { executorId: executor, agentPrincipal: binding.agentPrincipal, catalog, result };
}
