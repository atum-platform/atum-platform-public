import {
  ControllerJobDefinitionResponseSchema,
  ControllerJobFireRequestSchema,
  ControllerJobFireResponseSchema,
  ControllerJobReconcileRequestSchema,
  ControllerJobResolveRequestSchema,
  ControllerJobsSnapshotSchema,
  ControllerJobsV2SnapshotSchema,
  type ControllerJobDefinitionResponse,
  type ControllerJobFireRequest,
  type ControllerJobFireResponse,
  type ControllerJobReconcileRequest,
  type ControllerJobResolveRequest,
  type ControllerJobsSnapshot,
  type ControllerJobsV2Snapshot,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import { cloudBody } from "./matrix-cloud-domain.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const invalid = () => new CloudAuthorityError(400, "invalid");
const unavailable = () => new CloudAuthorityError(503, "store_unavailable");

export function controllerJobsSnapshot(value: unknown, agentPrincipal: string): ControllerJobsSnapshot | ControllerJobsV2Snapshot {
  const projection = ControllerJobsSnapshotSchema.safeParse(value);
  const parsed = projection.success ? projection : ControllerJobsV2SnapshotSchema.safeParse(value);
  if (!parsed.success || parsed.data.agentPrincipal !== agentPrincipal) throw unavailable();
  return parsed.data;
}

export function controllerJobFireResponse(value: unknown, agentPrincipal: string): ControllerJobFireResponse {
  const parsed = ControllerJobFireResponseSchema.safeParse(value);
  if (!parsed.success || parsed.data.agentPrincipal !== agentPrincipal) throw unavailable();
  return parsed.data;
}

export function controllerJobDefinition(value: unknown, agentPrincipal: string): ControllerJobDefinitionResponse {
  const parsed = ControllerJobDefinitionResponseSchema.safeParse(value);
  if (!parsed.success || parsed.data.agentPrincipal !== agentPrincipal) throw unavailable();
  return parsed.data;
}

export async function controllerJobs(input: ControllerAuthorityInput & { request: Request }) {
  if (input.request.method !== "GET" || new URL(input.request.url).search || input.request.body !== null
    || !UUID.test(input.executor)) throw invalid();
  const binding = await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas, input.issuer, binding);
  return controllerJobsSnapshot(await input.rpc("cloud_controller_agent_jobs", {
    p_controller: input.controller,
    p_executor: input.executor,
    p_credential_digest: input.digest,
  }), binding.agentPrincipal);
}

export async function controllerJobResolve(input: ControllerAuthorityInput & { request: Request }) {
  if (input.request.method !== "POST" || new URL(input.request.url).search || !UUID.test(input.executor)) throw invalid();
  const parsed = ControllerJobResolveRequestSchema.safeParse(await cloudBody(input.request, 2_048));
  if (!parsed.success) throw invalid();
  const request: ControllerJobResolveRequest = parsed.data;
  const binding = await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas, input.issuer, binding);
  return controllerJobDefinition(await input.rpc("cloud_controller_agent_job_definition", {
    p_controller: input.controller,
    p_executor: input.executor,
    p_credential_digest: input.digest,
    p_input: request,
  }), binding.agentPrincipal);
}

export async function controllerJobReconcile(input: ControllerAuthorityInput & { request: Request }) {
  if (input.request.method !== "POST" || new URL(input.request.url).search || !UUID.test(input.executor)) throw invalid();
  const parsed = ControllerJobReconcileRequestSchema.safeParse(await cloudBody(input.request, 2_048));
  if (!parsed.success) throw invalid();
  const request: ControllerJobReconcileRequest = parsed.data;
  const binding = await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas, input.issuer, binding);
  return controllerJobsSnapshot(await input.rpc("cloud_controller_agent_job_reconcile", {
    p_controller: input.controller,
    p_executor: input.executor,
    p_credential_digest: input.digest,
    p_input: request,
  }), binding.agentPrincipal);
}

export async function controllerJobFire(input: ControllerAuthorityInput & { request: Request }) {
  if (input.request.method !== "POST" || new URL(input.request.url).search || !UUID.test(input.executor)) throw invalid();
  const parsed = ControllerJobFireRequestSchema.safeParse(await cloudBody(input.request, 2_048));
  if (!parsed.success) throw invalid();
  const request: ControllerJobFireRequest = parsed.data;
  const binding = await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas, input.issuer, binding);
  return controllerJobFireResponse(await input.rpc("cloud_controller_agent_job_fire", {
    p_controller: input.controller,
    p_executor: input.executor,
    p_credential_digest: input.digest,
    p_input: request,
  }), binding.agentPrincipal);
}
