import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";
import { assistantHasPaidContent, type StoreCloudOptions } from "./matrix-store.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;

/** Admission only. Gateway resolves the live model grant and paid prefix for each
 * model call with ledger_service; Shell never accepts or manufactures that binding. */
export async function admitCloudStoreAgent(owner: DomainIdentity, agentPrincipal: string,
  rpc: Rpc, options: StoreCloudOptions = {}): Promise<void> {
  if (!UUID.test(agentPrincipal)) throw new CloudAuthorityError(400, "invalid");
  if ((options.env ?? process.env).ATUM_STORE_CLOUD_DELIVERY === "true") return;
  const rows = await rpc("matrix_agents_projection", { p_owner: owner.principal });
  if (!Array.isArray(rows)) throw new CloudAuthorityError(503, "unavailable");
  const agents = rows.filter(row => row?.principal === agentPrincipal.toLowerCase());
  if (agents.length !== 1 || !UUID.test(agents[0]?.id ?? "")) throw new CloudAuthorityError(403);
  if (await assistantHasPaidContent(owner, agents[0].id, rpc, options)) {
    throw new CloudAuthorityError(403, "not_eligible");
  }
}
