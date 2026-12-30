import { createHash } from "node:crypto";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";
import {
  isProviderConnectionId, OPENCODE_GO_MODEL_PATTERN, PROVIDER_CONNECTIONS_PROFILE,
  PROVIDER_KEY_MAX_BYTES, PROVIDER_KEY_MIN_BYTES, providerCustody, sealProviderKey,
  type ProviderConnectionId, type ProviderCustody,
} from "./provider-connection-custody.ts";
import { abortProviderCalls } from "./provider-connection-inflight.ts";
import {
  NO_STORE_MAX_AGE_HEADERS as noStore,
  UUID_RE as UUID,
  exactKeys as exact,
  isPlainObject as object,
} from "./http-guards.ts";

export type MatrixProviderConnectionsResource =
  | "provider-connections"
  | { kind: "provider-connections"; action: "connect" | "disconnect" };

const MAX_SAFE = Number.MAX_SAFE_INTEGER;

function integer(value: unknown, min = 0, max = MAX_SAFE): value is number {
  return Number.isSafeInteger(value) && Number(value) >= min && Number(value) <= max;
}

function text(value: unknown, min: number, max: number): value is string {
  return typeof value === "string" && [...value].length >= min && [...value].length <= max;
}

interface ModelOffer {
  id: string; displayName: string; efforts: Array<"low" | "medium" | "high">;
  defaultEffort: "low" | "medium" | "high"; contextBudget: number; outputBudget: number;
}
interface ConnectionStatus {
  provider: ProviderConnectionId; state: "disconnected" | "connected"; revision: number;
  models: ModelOffer[]; modelPolicy: "none" | "subscription"; connectedAt?: number; keyVersion?: number; keyHash?: string;
  eligibleAgents?: string[];
}
export interface ProviderConnectionsStatus {
  profile: typeof PROVIDER_CONNECTIONS_PROFILE; revision: number; connections: [ConnectionStatus];
}

const efforts = new Set(["low", "medium", "high"]);

function parseModel(value: unknown, provider: ProviderConnectionId): ModelOffer {
  if (!object(value) || !exact(value, ["id", "displayName", "efforts", "defaultEffort", "contextBudget", "outputBudget"])
    || typeof value.id !== "string" || !(provider === "openrouter_free"
      ? /^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}:free$/u.test(value.id)
      : OPENCODE_GO_MODEL_PATTERN.test(value.id))
    || !text(value.displayName, 1, 120) || !Array.isArray(value.efforts)
    || value.efforts.length > 3 || new Set(value.efforts).size !== value.efforts.length
    || !value.efforts.every(item => typeof item === "string" && efforts.has(item))
    || typeof value.defaultEffort !== "string" || !efforts.has(value.defaultEffort)
    || !integer(value.contextBudget, 1, 2_000_000) || !integer(value.outputBudget, 1, 2_000_000)) {
    throw new CloudAuthorityError(503, "unavailable");
  }
  return { id: value.id, displayName: value.displayName, efforts: value.efforts as ModelOffer["efforts"],
    defaultEffort: value.defaultEffort as ModelOffer["defaultEffort"],
    contextBudget: value.contextBudget, outputBudget: value.outputBudget };
}

function parseConnection(value: unknown): ConnectionStatus {
  if (!object(value) || !isProviderConnectionId(value.provider)
    || (value.state !== "connected" && value.state !== "disconnected")
    || !integer(value.revision) || !Array.isArray(value.models) || value.models.length > 64
    || (value.modelPolicy !== "none" && value.modelPolicy !== "subscription")) {
    throw new CloudAuthorityError(503, "unavailable");
  }
  const provider = value.provider;
  const models = value.models.map(model => parseModel(model, provider));
  const keyHash = provider === "openrouter_free" && typeof value.keyHash === "string"
    && /^[a-f0-9]{64}$/u.test(value.keyHash) ? value.keyHash : undefined;
  const eligibleAgents = provider === "openrouter_free" && Array.isArray(value.eligibleAgents) &&
    value.eligibleAgents.every(id => typeof id === "string" && UUID.test(id)) ? value.eligibleAgents : undefined;
  const freeFields = [...(keyHash ? ["keyHash"] : []), ...(eligibleAgents ? ["eligibleAgents"] : [])];
  if (provider === "openrouter_free" && !eligibleAgents) throw new CloudAuthorityError(503, "unavailable");
  if (value.state === "connected") {
    if (!exact(value, ["provider", "state", "revision", "models", "modelPolicy", "connectedAt", "keyVersion", ...freeFields])
      || (provider === "openrouter_free" && !keyHash)
      || value.modelPolicy !== "subscription" || !integer(value.connectedAt) || !integer(value.keyVersion, 1, 2_147_483_647)) {
      throw new CloudAuthorityError(503, "unavailable");
    }
    return { provider: value.provider, state: "connected", revision: value.revision, models,
      modelPolicy: "subscription", connectedAt: value.connectedAt, keyVersion: value.keyVersion,
      ...(keyHash ? { keyHash } : {}), ...(eligibleAgents ? { eligibleAgents } : {}) };
  }
  if (!exact(value, ["provider", "state", "revision", "models", "modelPolicy", ...freeFields]) || value.modelPolicy !== "none") {
    throw new CloudAuthorityError(503, "unavailable");
  }
  return { provider: value.provider, state: "disconnected", revision: value.revision, models, modelPolicy: "none",
    ...(keyHash ? { keyHash } : {}), ...(eligibleAgents ? { eligibleAgents } : {}) };
}

/** Rebuild the status from known fields only, so an unexpected SQL column can never reach a client. */
export function providerConnectionsStatus(value: unknown, provider: ProviderConnectionId = "opencode_go"): ProviderConnectionsStatus {
  if (!object(value) || !exact(value, ["profile", "revision", "connections"])
    || value.profile !== PROVIDER_CONNECTIONS_PROFILE || !integer(value.revision)
    || !Array.isArray(value.connections) || value.connections.length !== 1) {
    throw new CloudAuthorityError(503, "unavailable");
  }
  const connection = parseConnection(value.connections[0]);
  if (connection.provider !== provider || connection.revision > value.revision) {
    throw new CloudAuthorityError(503, "unavailable");
  }
  return { profile: PROVIDER_CONNECTIONS_PROFILE, revision: value.revision,
    connections: [connection] as [ConnectionStatus] };
}

function providerFromBody(value: Record<string, unknown>): ProviderConnectionId {
  if (!isProviderConnectionId(value.provider)) throw new CloudAuthorityError(400, "invalid");
  return value.provider;
}

function connectBody(value: unknown): { requestId: string; provider: ProviderConnectionId; key: string } {
  if (!object(value) || !exact(value, ["profile", "requestId", "provider", "credential"])
    || value.profile !== PROVIDER_CONNECTIONS_PROFILE
    || typeof value.requestId !== "string" || !UUID.test(value.requestId)
    || !object(value.credential) || !exact(value.credential, ["kind", "value"])
    || value.credential.kind !== "api_key"
    || !text(value.credential.value, PROVIDER_KEY_MIN_BYTES, PROVIDER_KEY_MAX_BYTES)
    || /[\u0000-\u001f\u007f]/u.test(value.credential.value)
    || [...value.credential.value].length > PROVIDER_KEY_MAX_BYTES) {
    throw new CloudAuthorityError(400, "invalid");
  }
  const provider = providerFromBody(value);
  if (provider === "openrouter_free" && !/^sk-or-v1-[A-Za-z0-9_-]{32,128}$/u.test(value.credential.value)) {
    throw new CloudAuthorityError(400, "invalid");
  }
  return { requestId: value.requestId, provider, key: value.credential.value };
}

function disconnectBody(value: unknown): { requestId: string; provider: ProviderConnectionId; expectedRevision: number } {
  if (!object(value) || !exact(value, ["profile", "requestId", "provider", "expectedRevision"])
    || value.profile !== PROVIDER_CONNECTIONS_PROFILE
    || typeof value.requestId !== "string" || !UUID.test(value.requestId)
    || !integer(value.expectedRevision)) {
    throw new CloudAuthorityError(400, "invalid");
  }
  return { requestId: value.requestId, provider: providerFromBody(value), expectedRevision: value.expectedRevision };
}

export function atumFreePilot(owner: string, env: Record<string, string | undefined> = process.env): boolean {
  return (env.ATUM_FREE_PILOT_OWNERS ?? "").split(",").some(id => id.trim() === owner);
}

/**
 * atum.provider-connections/1 owner routes. The owner is always the authenticated Matrix
 * principal; no request body may name it. The key is sealed before SQL sees anything, and the
 * status they read back never contains it.
 */
export function providerConnections(
  rpc: Rpc,
  configuration: { env?: () => Record<string, string | undefined> } = {},
) {
  const custody = (): ProviderCustody => {
    const value = providerCustody(configuration.env?.() ?? process.env);
    if (!value) throw new CloudAuthorityError(503, "unavailable");
    return value;
  };

  function requirePilot(owner: DomainIdentity, provider: ProviderConnectionId): void {
    if (provider === "openrouter_free" && !atumFreePilot(owner.principal, configuration.env?.() ?? process.env)) {
      throw new CloudAuthorityError(403, "not_eligible");
    }
  }

  return async (owner: DomainIdentity, request: Request, resource: MatrixProviderConnectionsResource): Promise<Response> => {
    try {
      const action = typeof resource === "string" ? "status" : resource.action;
      if (action === "status") {
        const query = new URL(request.url).search;
        if (request.method !== "GET" || (query && query !== "?provider=openrouter_free") || request.body !== null) {
          throw new CloudAuthorityError(400, "invalid");
        }
        const provider = query ? "openrouter_free" : "opencode_go";
        requirePilot(owner, provider);
        return cloudReply(providerConnectionsStatus(await rpc("provider_connection_status", {
          p_owner: owner.principal, ...(query ? { p_provider: provider } : {}),
        }), provider));
      }
      if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
      if (action === "connect") {
        const input = connectBody(await cloudBody(request, 4096));
        requirePilot(owner, input.provider);
        const active = custody();
        const sealed = sealProviderKey(input.key, active, input.provider, owner.principal);
        const result = await rpc("provider_connection_connect", {
          p_owner: owner.principal,
          p_input: { profile: PROVIDER_CONNECTIONS_PROFILE, requestId: input.requestId,
            provider: input.provider, secretCiphertext: sealed, keyVersion: active.keyVersion,
            ...(input.provider === "openrouter_free" ? { keyHash: createHash("sha256").update(input.key).digest("hex") } : {}) },
        });
        return cloudReply(providerConnectionsStatus(result, input.provider));
      }
      const input = disconnectBody(await cloudBody(request, 4096));
      try {
        const result = await rpc("provider_connection_revoke", {
          p_owner: owner.principal,
          p_input: { profile: PROVIDER_CONNECTIONS_PROFILE, requestId: input.requestId,
            provider: input.provider, expectedRevision: input.expectedRevision },
        });
        if (object(result) && Object.keys(result).length === 1 && object(result._providerConnectionError)) {
          const error = result._providerConnectionError;
          if (error.reason === "revision_conflict" && Number.isSafeInteger(error.revision) && Number(error.revision) >= 0) {
            throw new CloudAuthorityError(409, "revision_conflict", Number(error.revision));
          }
          throw new CloudAuthorityError(503, "unavailable");
        }
        return cloudReply(providerConnectionsStatus(result, input.provider));
      } finally {
        // A revoked key must stop every call this process already admitted, even when the answer
        // could not be parsed: parsing is diagnostics, the abort is the security effect.
        abortProviderCalls(owner.principal, input.provider);
      }
    } catch (error) {
      return cloudFailure(error);
    }
  };
}
