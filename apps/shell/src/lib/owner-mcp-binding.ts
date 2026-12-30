import { BoundaryError } from "./connection-device-flow.ts";
import { activeCloudParticipants } from "./cloud-controller-definition.ts";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "./matrix-authority.ts";
import { currentMatrixDevice } from "./matrix-device-session.ts";

export interface OwnerChatsBinding {
  owner: string; agent: string; issuer: string; masUser: string; ownerMasUser: string;
}
type McpBinding = OwnerChatsBinding | (Omit<OwnerChatsBinding, "agent"> & { agent: null });
interface BindingDeps {
  issuer: string;
  mas: Pick<MasAuthority, "introspect" | "userStatus">;
  rpc: Rpc;
}
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const masId = /^[A-Za-z0-9]{1,64}$/;
// Atum Mac Matrix registration in deploy/chat/first-party-clients.json.
const humanMcpClientIds = new Set<string>(["01J00000000000000000000001"]);

export const sameMcpBinding = (a: McpBinding, b: McpBinding) =>
  (["owner", "agent", "issuer", "masUser", "ownerMasUser"] as const).every(key => a[key] === b[key]);

export function mcpAuthorizer(deps: BindingDeps, request: Request): () => Promise<McpBinding> {
  const { issuer, mas, rpc } = deps;
  const token = /^Bearer ([^\s]+)$/.exec(request.headers.get("authorization") ?? "")?.[1];
  if (!token || token.length > 16384) throw new BoundaryError(401);
  return async () => {
    let raw: unknown;
    try { raw = await mas.introspect(token); } catch { throw new BoundaryError(503); }
    const subject = (raw as { sub?: unknown } | null)?.sub;
    if (typeof subject !== "string" || !masId.test(subject)) throw new BoundaryError(401);
    const device = currentMatrixDevice(raw, issuer, subject);
    const identity = { p_issuer: issuer, p_subject: subject };
    let binding: OwnerChatsBinding;
    try {
      binding = await rpc("owner_chats_agent_binding", { ...identity, p_device: device });
    } catch (error) {
      // Only the runtime authority's explicit denial can enter the human path.
      if (!(error instanceof MatrixAuthorityError) || error.status !== 403) throw error;
      const clientId = (raw as { client_id?: unknown } | null)?.client_id;
      if (typeof clientId !== "string" || !humanMcpClientIds.has(clientId)) throw new BoundaryError(403);
      const owner = await rpc("owner_mcp_human_binding", identity);
      if (owner === null) throw error;
      if (typeof owner !== "string" || !uuid.test(owner)) throw new BoundaryError(503);
      const status = await mas.userStatus({ issuer, masUser: subject });
      if (status === "locked" || status === "deactivated") throw new BoundaryError(403);
      if (status !== "active") throw new BoundaryError(503);
      return { owner, agent: null, issuer, masUser: subject, ownerMasUser: subject };
    }
    if (!binding || !uuid.test(binding.owner) || !uuid.test(binding.agent)
      || !masId.test(binding.ownerMasUser) || binding.issuer !== issuer || binding.masUser !== subject)
      throw new BoundaryError(503);
    await activeCloudParticipants(mas, issuer, binding);
    return binding;
  };
}
