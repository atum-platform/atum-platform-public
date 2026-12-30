import {
  ExecutionPolicySnapshotSchema,
  ExecutionPolicyUpdateSchema,
  ExecutionStatusSnapshotSchema,
  type ExecutionPolicySnapshot,
  type ExecutionPolicyUpdate,
  type ExecutionStatusSnapshot,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iu;

export type MatrixExecutionPolicyResource =
  | { kind: "agent"; id: string; action: "execution-policy" }
  | { kind: "agent"; id: string; action: "execution-status" };

function object(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function policyProviderResult(value: unknown, agentPrincipal: string): ExecutionPolicySnapshot {
  if (object(value) && Object.keys(value).length === 1 && object(value._executionPolicyError)) {
    const error = value._executionPolicyError;
    const reason = error.reason;
    if (reason === "request_conflict" && Object.keys(error).sort().join(",") === "reason") {
      throw new CloudAuthorityError(409, reason);
    }
    if (
      ["revision_conflict", "inventory_changed"].includes(String(reason)) &&
      Object.keys(error).sort().join(",") === "reason,revision" &&
      Number.isSafeInteger(error.revision) &&
      Number(error.revision) >= 0
    ) {
      throw new CloudAuthorityError(409, String(reason), Number(error.revision));
    }
    throw new CloudAuthorityError(503, "unavailable");
  }
  const parsed = ExecutionPolicySnapshotSchema.safeParse(value);
  if (!parsed.success || parsed.data.agentPrincipal !== agentPrincipal) throw new CloudAuthorityError(503, "unavailable");
  return parsed.data;
}

function statusProviderResult(value: unknown, agentPrincipal: string): ExecutionStatusSnapshot {
  const parsed = ExecutionStatusSnapshotSchema.safeParse(value);
  if (!parsed.success || parsed.data.agentPrincipal !== agentPrincipal) throw new CloudAuthorityError(503, "unavailable");
  return parsed.data;
}

function policyInput(value: unknown): ExecutionPolicyUpdate {
  const parsed = ExecutionPolicyUpdateSchema.safeParse(value);
  if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
  return parsed.data;
}

export function matrixExecutionPolicy(
  rpc: Rpc,
  configuration: { open(owner: DomainIdentity): boolean },
) {
  return async (
    owner: DomainIdentity,
    request: Request,
    agentPrincipal: string,
    action: MatrixExecutionPolicyResource["action"],
  ): Promise<Response> => {
    try {
      if (!configuration.open(owner)) throw new CloudAuthorityError(503, "unavailable");
      const normalizedAgent = agentPrincipal.toLowerCase();
      if (new URL(request.url).search || !UUID.test(normalizedAgent)) {
        throw new CloudAuthorityError(400, "invalid");
      }
      if (action === "execution-status") {
        if (request.method !== "GET" || request.body !== null) throw new CloudAuthorityError(400, "invalid");
        const result = await rpc("matrix_execution_status", {
          p_owner: owner.principal,
          p_agent: normalizedAgent,
        });
        return cloudReply(statusProviderResult(result, normalizedAgent));
      }
      if (request.method === "GET") {
        if (request.body !== null) throw new CloudAuthorityError(400, "invalid");
        const result = await rpc("matrix_execution_policy_read", {
          p_owner: owner.principal,
          p_agent: normalizedAgent,
        });
        return cloudReply(policyProviderResult(result, normalizedAgent));
      }
      if (request.method !== "PUT") throw new CloudAuthorityError(400, "invalid");
      const input = policyInput(await cloudBody(request));
      const result = await rpc("matrix_execution_policy_write", {
        p_owner: owner.principal,
        p_agent: normalizedAgent,
        p_input: input,
      });
      return cloudReply(policyProviderResult(result, normalizedAgent));
    } catch (error) {
      return cloudFailure(error);
    }
  };
}
