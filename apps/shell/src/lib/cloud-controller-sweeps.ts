import {
  AgentSweepAnyClaimResponseSchema,
  AgentSweepRecoveryResponseSchema,
  AgentSweepAnyCloudExecutorRequestSchema,
  AgentSweepAnyDispatchResponseSchema,
  AgentSweepAnyReleaseResponseSchema,
  AgentSweepAnySettlementResponseSchema,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import {
  controllerSourceProjection,
  type AgentSourceProjector,
  type SourceProjectionPhase,
} from "./cloud-controller-sources.ts";
import { unavailableReasonOf } from "./matrix-503-log.ts";
import { cloudBody } from "./matrix-cloud-domain.ts";
import { consoleDiagnostics, MatrixAuthorityError, type MatrixDiagnostics } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;

export type SweepFailurePhase =
  | "not_configured"
  | SourceProjectionPhase
  | "rpc_call"
  | "response_validate";

function isUnavailableFailure(error: unknown): boolean {
  return !(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError) || error.status >= 500;
}

function sweepProfileCode(profile: string): "v1" | "v1.1" | "v2" | "v2.1" | "recovery" {
  switch (profile) {
    case "atum.agent-sweep/1": return "v1";
    case "atum.agent-sweep/1.1": return "v1.1";
    case "atum.agent-sweep/2": return "v2";
    case "atum.agent-sweep/2.1": return "v2.1";
    default: return "recovery";
  }
}

export function controllerSweepResult(
  operation: "claim" | "dispatch" | "settle" | "release" | "recover", value: unknown,
) {
  if (operation === "recover") {
    const parsed = AgentSweepRecoveryResponseSchema.safeParse(value);
    if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
    return parsed.data;
  }
  if (operation === "claim") {
    const parsed = AgentSweepAnyClaimResponseSchema.safeParse(value);
    if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
    return parsed.data;
  }
  if (operation === "dispatch") {
    const parsed = AgentSweepAnyDispatchResponseSchema.safeParse(value);
    if (!parsed.success || parsed.data.decision === "dispatched" && parsed.data.authorization.kind !== "cloud") {
      throw new CloudAuthorityError(503, "store_unavailable");
    }
    return parsed.data;
  }
  if (operation === "release") {
    const parsed = AgentSweepAnyReleaseResponseSchema.safeParse(value);
    if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
    return parsed.data;
  }
  const parsed = AgentSweepAnySettlementResponseSchema.safeParse(value);
  if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
  return parsed.data;
}

/** POST /cloud/controller/executors/{executorId}/sweeps — one closed claim/dispatch/settle/release RPC. */
export async function controllerSweep(input: ControllerAuthorityInput & {
  request: Request;
  report?: MatrixDiagnostics;
  sources?: AgentSourceProjector;
}) {
  if (input.request.method !== "POST" || new URL(input.request.url).search || !UUID.test(input.executor)) {
    throw new CloudAuthorityError(400, "invalid");
  }
  const parsed = AgentSweepAnyCloudExecutorRequestSchema.safeParse(await cloudBody(input.request, 262_144));
  if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
  const report = input.report ?? consoleDiagnostics;
  const operation = parsed.data.operation;
  const profile = sweepProfileCode(parsed.data.profile);
  let phase: SweepFailurePhase = "binding_verify_pre";
  try {
    if (parsed.data.profile === "atum.agent-sweep/2" || parsed.data.profile === "atum.agent-sweep/2.1") {
      if (!input.sources) {
        phase = "not_configured";
        throw new CloudAuthorityError(503, "not_configured");
      }
      const projection = await controllerSourceProjection({
        ...input,
        sources: input.sources,
        route: "sweeps",
        onPhase: (next) => { phase = next; },
      });
      phase = "rpc_call";
      const raw = await input.rpc("cloud_controller_agent_sweep_v2", {
        p_controller: input.controller,
        p_credential_digest: input.digest,
        p_executor: input.executor,
        p_input: parsed.data,
        p_admitted_sources: projection.admission,
        p_gate_revision: projection.gateRevision,
      });
      phase = "response_validate";
      return controllerSweepResult(operation, raw);
    }
    phase = "binding_verify_pre";
    const binding = await controllerCloudBinding(input);
    phase = "participant_verify_pre";
    await activeCloudParticipants(input.mas, input.issuer, binding,
      input.report ? { route: "sweeps", report: input.report } : undefined);
    phase = "rpc_call";
    const raw = await input.rpc("cloud_controller_agent_sweep", {
      p_controller: input.controller,
      p_credential_digest: input.digest,
      p_executor: input.executor,
      p_input: parsed.data,
    });
    phase = "response_validate";
    return controllerSweepResult(operation, raw);
  } catch (error) {
    if (isUnavailableFailure(error)) {
      try {
        report("atum_cloud_sweep_failure", {
          route: "sweeps",
          operation,
          profile,
          phase,
          status: 503,
          reason: unavailableReasonOf(error),
        });
      } catch { /* diagnostics never change the outcome */ }
    }
    throw error;
  }
}
