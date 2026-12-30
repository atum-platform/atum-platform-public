import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const REASON = /^[a-z][a-z0-9_]{0,63}$/;

export type MatrixAgentServiceStatusResource = {
  kind: "agent";
  id: string;
  action: "service-status";
};
export type AgentServiceStatus =
  | {
      profile: "atum.agent-service-status/1";
      agentPrincipal: string;
      state: "working";
      asOf: number;
      presentSince?: number;
    }
  | {
      profile: "atum.agent-service-status/1";
      agentPrincipal: string;
      state: "server_down";
      asOf: number;
      serverDownSince: number;
      presentSince?: number;
    }
  | {
      profile: "atum.agent-service-status/1";
      agentPrincipal: string;
      state: "refused";
      asOf: number;
      reason: string;
      presentSince?: number;
    };

function timestamp(value: unknown): value is number {
  return Number.isSafeInteger(value) && Number(value) >= 0;
}

/** The status chooses wording only. The client owns the three-minute no-reply/no-typing timer. */
export function agentServiceStatusResult(
  value: unknown,
  agentPrincipal: string,
): AgentServiceStatus {
  if (!value || typeof value !== "object" || Array.isArray(value))
    throw new CloudAuthorityError(503, "unavailable");
  const result = value as Record<string, unknown>;
  const common =
    result.profile === "atum.agent-service-status/1" &&
    result.agentPrincipal === agentPrincipal &&
    timestamp(result.asOf) &&
    (result.presentSince === undefined || timestamp(result.presentSince));
  const keys = Object.keys(result).sort().join(",");
  const exact = (required: string[]) =>
    keys ===
    [
      ...required,
      ...(result.presentSince === undefined ? [] : ["presentSince"]),
    ]
      .sort()
      .join(",");
  if (!common) throw new CloudAuthorityError(503, "unavailable");
  if (
    result.state === "working" &&
    exact(["agentPrincipal", "asOf", "profile", "state"])
  )
    return result as AgentServiceStatus;
  if (
    result.state === "server_down" &&
    timestamp(result.serverDownSince) &&
    Number(result.serverDownSince) <= Number(result.asOf) &&
    exact(["agentPrincipal", "asOf", "profile", "serverDownSince", "state"])
  )
    return result as AgentServiceStatus;
  if (
    result.state === "refused" &&
    typeof result.reason === "string" &&
    REASON.test(result.reason) &&
    exact(["agentPrincipal", "asOf", "profile", "reason", "state"])
  )
    return result as AgentServiceStatus;
  throw new CloudAuthorityError(503, "unavailable");
}

export function matrixAgentServiceStatus(
  rpc: Rpc,
  configuration: { open(owner: DomainIdentity): boolean },
) {
  return async (
    owner: DomainIdentity,
    request: Request,
    agentPrincipal: string,
  ): Promise<Response> => {
    try {
      if (!configuration.open(owner))
        throw new CloudAuthorityError(503, "unavailable");
      if (
        request.method !== "GET" ||
        new URL(request.url).search ||
        request.body !== null ||
        !UUID.test(agentPrincipal)
      )
        throw new CloudAuthorityError(400, "invalid");
      const result = await rpc("agent_service_status", {
        p_owner: owner.principal,
        p_agent: agentPrincipal,
      });
      return cloudReply(agentServiceStatusResult(result, agentPrincipal));
    } catch (error) {
      return cloudFailure(error);
    }
  };
}
