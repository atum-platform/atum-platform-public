import type { AgentSourceProjection, AgentSourceProjectionHost } from "./agent-sources.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import {
  activeCloudParticipants,
  controllerCloudBinding,
  type ControllerAuthorityInput,
} from "./cloud-controller-definition.ts";
import { unavailableReasonOf } from "./matrix-503-log.ts";
import { cloudReply } from "./matrix-cloud-domain.ts";
import {
  consoleDiagnostics,
  MatrixAuthorityError,
  type DomainIdentity,
  type MatrixDiagnostics,
} from "./matrix-authority.ts";

export type AgentSourceProjector = (owner: DomainIdentity, agentPrincipal: string,
  host: AgentSourceProjectionHost) => Promise<AgentSourceProjection>;

export type SourceProjectionPhase =
  | "binding_verify_pre"
  | "participant_verify_pre"
  | "source_project"
  | "binding_verify_post"
  | "participant_verify_post";

function sameBinding(left: Awaited<ReturnType<typeof controllerCloudBinding>>,
  right: Awaited<ReturnType<typeof controllerCloudBinding>>): boolean {
  return ["ownerPrincipal", "agentPrincipal", "masUser", "ownerMasUser", "deviceId"]
    .every(key => left[key as keyof typeof left] === right[key as keyof typeof right]);
}

function isUnavailableFailure(error: unknown): boolean {
  return !(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError) || error.status >= 500;
}

/** Project through the controller-derived owner/agent and discard a result if that binding moves. */
export async function controllerSourceProjection(input: ControllerAuthorityInput & {
  sources: AgentSourceProjector;
  report?: MatrixDiagnostics;
  route?: "sources" | "sweeps";
  onPhase?: (phase: SourceProjectionPhase) => void;
}): Promise<AgentSourceProjection> {
  const participantDiagnostics = input.report
    ? { route: input.route ?? "sources", report: input.report }
    : undefined;
  input.onPhase?.("binding_verify_pre");
  const binding = await controllerCloudBinding(input);
  input.onPhase?.("participant_verify_pre");
  await activeCloudParticipants(input.mas, input.issuer, binding, participantDiagnostics);
  input.onPhase?.("source_project");
  const projection = await input.sources({
    principal: binding.ownerPrincipal,
    issuer: input.issuer,
    subject: binding.ownerMasUser,
  }, binding.agentPrincipal, { kind: "cloud" });
  input.onPhase?.("binding_verify_post");
  const current = await controllerCloudBinding(input);
  if (!sameBinding(binding, current)) throw new CloudAuthorityError(403, "stale_authority");
  input.onPhase?.("participant_verify_post");
  await activeCloudParticipants(input.mas, input.issuer, current, participantDiagnostics);
  return projection;
}

export async function controllerSources(input: ControllerAuthorityInput & {
  request: Request;
  sources: AgentSourceProjector;
  report?: MatrixDiagnostics;
}): Promise<Response> {
  if (input.request.method !== "GET" || input.request.body !== null || new URL(input.request.url).search) {
    throw new CloudAuthorityError(400, "invalid");
  }
  const report = input.report ?? consoleDiagnostics;
  let phase: SourceProjectionPhase = "binding_verify_pre";
  try {
    return cloudReply((await controllerSourceProjection({
      ...input,
      route: "sources",
      onPhase: (next) => { phase = next; },
    })).access);
  } catch (error) {
    if (isUnavailableFailure(error)) {
      try {
        report("atum_cloud_sources_failure", {
          route: "sources",
          operation: "sources",
          phase,
          status: 503,
          reason: unavailableReasonOf(error),
        });
      } catch { /* diagnostics never change the outcome */ }
    }
    throw error;
  }
}
