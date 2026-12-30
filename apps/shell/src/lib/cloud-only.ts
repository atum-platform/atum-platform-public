import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";

/** Read service policy, never infer it from a client disclosure or a local flag. */
export async function cloudOnlyStatus(rpc: Rpc): Promise<{ enabled: boolean; disclosureVersion?: number }> {
  const value = await rpc("agent_home_cloud_only_status", {});
  if (!value || typeof value !== "object" || Array.isArray(value)
    || typeof value.enabled !== "boolean") throw new MatrixAuthorityError(503);
  return value as { enabled: boolean; disclosureVersion?: number };
}
