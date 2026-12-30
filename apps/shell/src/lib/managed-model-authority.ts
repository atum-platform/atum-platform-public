import {
  ModelChoiceProviderSnapshotSchema,
  MODEL_CHOICE_CATALOG_CONTRACT_17,
  MANAGED_OPENROUTER_CATALOG_17,
  ModelChoiceCatalogSnapshot17Schema,
  MODEL_CHOICE_CATALOG_CONTRACT_18,
  MANAGED_OPENROUTER_CATALOG_18,
  ModelChoiceCatalogSnapshot18Schema,
  ModelChoiceWriteSchema,
  ModelDailyCapWriteSchema,
  ModelDestinationChoiceWriteSchema,
  ModelDestinationSnapshotSchema,
  type ModelChoiceProviderSnapshot,
  type ModelDestinationSnapshot,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";
import { atumFreePilot } from "./provider-connections.ts";
import { presentManagedOffers } from "./managed-model-display.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iu;
const SHA256 = /^[a-f0-9]{64}$/u;

export type MatrixManagedModelResource =
  | { kind: "agent"; id: string; action: "models" }
  | { kind: "agent"; id: string; action: "model-choice" }
  | { kind: "agent"; id: string; action: "model-destinations" }
  | { kind: "agent"; id: string; action: "model-daily-cap" };

function object(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

type SnapshotParser<T extends { agentPrincipal: string }> = {
  safeParse(value: unknown): { success: true; data: T } | { success: false };
};

function providerResult<T extends { agentPrincipal: string }>(
  value: unknown, agentPrincipal: string, schema: SnapshotParser<T>,
): T {
  if (object(value) && Object.keys(value).length === 1 && object(value._modelChoiceError)) {
    const error = value._modelChoiceError;
    const reason = error.reason;
    if (reason === "request_conflict" && Object.keys(error).sort().join(",") === "reason") {
      throw new CloudAuthorityError(409, reason);
    }
    if (reason === "revision_conflict" && Object.keys(error).sort().join(",") === "reason,revision"
      && Number.isSafeInteger(error.revision) && Number(error.revision) >= 0) {
      throw new CloudAuthorityError(409, reason, Number(error.revision));
    }
    if (reason === "policy_changed" && Object.keys(error).sort().join(",") === "policyDigest,reason"
      && typeof error.policyDigest === "string" && SHA256.test(error.policyDigest)) {
      throw new CloudAuthorityError(409, reason, undefined, error.policyDigest);
    }
    if (["model_unavailable", "effort_unavailable", "cost_limit", "data_restricted"].includes(String(reason))
      && Object.keys(error).sort().join(",") === "reason") {
      throw new CloudAuthorityError(409, String(reason));
    }
    if (["entitlement_required", "consent_required", "not_connected"].includes(String(reason))
      && Object.keys(error).sort().join(",") === "reason") {
      throw new CloudAuthorityError(403, String(reason));
    }
    throw new CloudAuthorityError(503, "unavailable");
  }
  const parsed = schema.safeParse(value);
  if (!parsed.success || parsed.data.agentPrincipal !== agentPrincipal) {
    throw new CloudAuthorityError(503, "unavailable");
  }
  return parsed.data;
}

function providerInput<T>(value: unknown, schema: { safeParse(value: unknown): { success: true; data: T } | { success: false } }): T {
  const parsed = schema.safeParse(value);
  if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
  return parsed.data;
}

function modelSnapshot(value: unknown, agent: string): ModelChoiceProviderSnapshot {
  const snapshot = providerResult<ModelChoiceProviderSnapshot>(value, agent, ModelChoiceProviderSnapshotSchema);
  return { ...snapshot, models: presentManagedOffers(snapshot.models, snapshot.choice.model) };
}

export function matrixManagedModel(
  rpc: Rpc,
  configuration: { open(owner: DomainIdentity): boolean },
) {
  return async (
    owner: DomainIdentity,
    request: Request,
    agentPrincipal: string,
    action: MatrixManagedModelResource["action"],
  ): Promise<Response> => {
    try {
      if (!configuration.open(owner)) throw new CloudAuthorityError(503, "unavailable");
      const normalizedAgent = agentPrincipal.toLowerCase();
      if (new URL(request.url).search || !UUID.test(normalizedAgent)) {
        throw new CloudAuthorityError(400, "invalid");
      }
      if (action === "models" || (action === "model-destinations" && request.method === "GET")) {
        if (request.method !== "GET" || request.body !== null) throw new CloudAuthorityError(400, "invalid");
        const destinations = action === "model-destinations";
        const result = await rpc(destinations ? "matrix_model_destination_read" : "matrix_model_choice_read", {
          p_owner: owner.principal,
          p_agent: normalizedAgent,
        });
        if (!destinations && request.headers.get("x-atum-model-choice-profile") === MODEL_CHOICE_CATALOG_CONTRACT_17) {
          const snapshot = modelSnapshot(result, normalizedAgent);
          const envelope = ModelChoiceCatalogSnapshot17Schema.safeParse({
            profile: MODEL_CHOICE_CATALOG_CONTRACT_17, snapshot, catalog: MANAGED_OPENROUTER_CATALOG_17,
          });
          if (!envelope.success) throw new CloudAuthorityError(503, "unavailable");
          return cloudReply(envelope.data);
        }
        if (!destinations && request.headers.get("x-atum-model-choice-profile") === MODEL_CHOICE_CATALOG_CONTRACT_18) {
          const snapshot = modelSnapshot(result, normalizedAgent);
          const envelope = ModelChoiceCatalogSnapshot18Schema.safeParse({
            profile: MODEL_CHOICE_CATALOG_CONTRACT_18, snapshot, catalog: MANAGED_OPENROUTER_CATALOG_18,
          });
          if (!envelope.success) throw new CloudAuthorityError(503, "unavailable");
          return cloudReply(envelope.data);
        }
        return cloudReply(destinations
          ? providerResult<ModelDestinationSnapshot>(result, normalizedAgent, ModelDestinationSnapshotSchema)
          : modelSnapshot(result, normalizedAgent));
      }
      if (request.method !== "PUT") throw new CloudAuthorityError(400, "invalid");
      if (action === "model-destinations" || action === "model-daily-cap") {
        // Owner and agent are derived from authentication and the route; the body names neither.
        const cap = action === "model-daily-cap";
        const input = cap
          ? providerInput(await cloudBody(request, 4096), ModelDailyCapWriteSchema)
          : providerInput(await cloudBody(request, 4096), ModelDestinationChoiceWriteSchema);
        if ("choice" in input && input.choice.source === "openrouter_free" && !atumFreePilot(owner.principal)) {
          throw new CloudAuthorityError(403, "not_eligible");
        }
        const result = await rpc(cap ? "matrix_model_daily_cap_write" : "matrix_model_destination_write", {
          p_owner: owner.principal,
          p_agent: normalizedAgent,
          p_input: input,
        });
        return cloudReply(providerResult<ModelDestinationSnapshot>(result, normalizedAgent, ModelDestinationSnapshotSchema));
      }
      const input = providerInput(await cloudBody(request, 4096), ModelChoiceWriteSchema);
      const result = await rpc("matrix_model_choice_write", {
        p_owner: owner.principal,
        p_agent: normalizedAgent,
        p_input: input,
      });
      return cloudReply(modelSnapshot(result, normalizedAgent));
    } catch (error) {
      return cloudFailure(error);
    }
  };
}
