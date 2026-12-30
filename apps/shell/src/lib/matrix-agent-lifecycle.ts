import { cloudOnlyStatus } from "./cloud-only.ts";
import { atumAssistantSoul } from "./atum-persona.ts";
import {
  CloudAuthorityError,
  cloudExecutionAuthority,
} from "./cloud-execution-authority.ts";
import { admitCloudStoreAgent } from "./cloud-store-admission.ts";
import {
  createMatrixAgent,
  MatrixAuthorityError,
  type DomainIdentity,
  type MasAuthority,
  type MatrixAgentLifecycleDomain,
  type MatrixRefusalReason,
  type Rpc,
} from "./matrix-authority.ts";
import type { StoreCloudOptions } from "./matrix-store.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const DEVICE = /^[!-~]{1,255}$/;
const STATES = new Set(["creating_identity", "creating_runtime", "creating_room", "starting", "ready"]);
const REASONS = new Set<MatrixRefusalReason>([
  "capacity_unavailable", "entitlement_required", "consent_required", "unavailable", "limit",
]);

function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function exact(value: Record<string, unknown>, keys: readonly string[]): boolean {
  return Object.keys(value).sort().join(",") === [...keys].sort().join(",");
}

interface LifecycleRecord {
  requestId: string;
  displayName: string;
  ownerDevice: string;
  disclosureVersion: number;
  disclosureBasis?: "presented" | "service_policy";
  agentPrincipal?: string;
  assistantId?: string;
  enrollmentId?: string;
}

function record(value: unknown): LifecycleRecord {
  if (!object(value) || !UUID.test(String(value.requestId))
    || typeof value.displayName !== "string" || value.displayName.length < 1 || value.displayName.length > 40
    || typeof value.ownerDevice !== "string" || !DEVICE.test(value.ownerDevice)
    || !Number.isSafeInteger(value.disclosureVersion) || Number(value.disclosureVersion) < 1
    || ![value.agentPrincipal, value.assistantId, value.enrollmentId]
      .every(item => item === null || item === undefined || typeof item === "string" && UUID.test(item))) {
    throw new MatrixAuthorityError(503);
  }
  if ((value.agentPrincipal == null) !== (value.assistantId == null)
    || value.enrollmentId != null && value.agentPrincipal == null) {
    throw new MatrixAuthorityError(503);
  }
  return {
    requestId: value.requestId as string,
    displayName: value.displayName as string,
    ownerDevice: value.ownerDevice as string,
    disclosureVersion: value.disclosureVersion as number,
    ...(value.disclosureBasis === "service_policy" ? { disclosureBasis: "service_policy" as const } : {}),
    ...(typeof value.agentPrincipal === "string" ? { agentPrincipal: value.agentPrincipal } : {}),
    ...(typeof value.assistantId === "string" ? { assistantId: value.assistantId } : {}),
    ...(typeof value.enrollmentId === "string" ? { enrollmentId: value.enrollmentId } : {}),
  };
}

function translateCloud(error: unknown): never {
  if (error instanceof CloudAuthorityError) {
    const reason = error.reason && REASONS.has(error.reason as MatrixRefusalReason)
      ? error.reason as MatrixRefusalReason : undefined;
    throw new MatrixAuthorityError(error.status, undefined, undefined, undefined, reason);
  }
  throw error;
}

function capability(value: unknown) {
  if (!object(value) || value.profile !== "atum.agent-lifecycle/1"
    || typeof value.available !== "boolean"
    || !(value.disclosureVersion === undefined || Number.isSafeInteger(value.disclosureVersion)
      && Number(value.disclosureVersion) >= 1)
    || !(value.reason === undefined || typeof value.reason === "string"
      && /^[a-z_]{1,64}$/.test(value.reason))
    || value.available === true && (value.disclosureVersion === undefined || value.reason !== undefined)) {
    throw new MatrixAuthorityError(503);
  }
  return value;
}

function snapshot(value: unknown, requestId: string) {
  if (!object(value) || value.profile !== "atum.agent-lifecycle/1" || value.requestId !== requestId
    || typeof value.state !== "string" || !STATES.has(value.state)
    || value.assistant !== undefined && value.assistant !== null && !object(value.assistant)
    || value.enrollment !== undefined && value.enrollment !== null && !object(value.enrollment)
    || value.roomId !== undefined && value.roomId !== null
      && (typeof value.roomId !== "string" || !/^![!-~]{1,1023}$/.test(value.roomId))) {
    throw new MatrixAuthorityError(503);
  }
  if (object(value.assistant) && value.assistant.answering !== undefined
    && !["local", "cloud"].includes(String(value.assistant.answering))) {
    throw new MatrixAuthorityError(503);
  }
  const assistant = object(value.assistant) ? value.assistant : undefined;
  const enrollment = object(value.enrollment) ? value.enrollment : undefined;
  const room = typeof value.roomId === "string" ? value.roomId : undefined;
  if ((assistant === undefined) !== (value.state === "creating_identity")
    || (enrollment === undefined) !== ["creating_identity", "creating_runtime"].includes(String(value.state))
    || room !== undefined && enrollment === undefined
    || value.state === "creating_room" && room !== undefined
    || ["starting", "ready"].includes(String(value.state)) && room === undefined
    || assistant && enrollment && enrollment.agentPrincipal !== assistant.principal
    || value.state === "ready" && (assistant?.answering !== "cloud"
      || enrollment?.state !== "active" || enrollment.trust !== "trusted"
      || enrollment.conversationReady !== true)) {
    throw new MatrixAuthorityError(503);
  }
  return value;
}

async function placeCloudAnswering(rpc: Rpc, owner: string, lifecycle: LifecycleRecord,
  current: Record<string, unknown>) {
  const enrollment = object(current.enrollment) ? current.enrollment : null;
  const assistant = object(current.assistant) ? current.assistant : null;
  if (!enrollment || !assistant || enrollment.state !== "active" || enrollment.trust !== "trusted"
    || assistant.answering === "cloud") return current;
  const placed = await rpc("matrix_agent_set_answering_mode", {
    p_owner: owner,
    p_agent: lifecycle.agentPrincipal,
    p_mode: "cloud",
    p_expected: "local",
  });
  if (!object(placed) || placed.agentPrincipal !== lifecycle.agentPrincipal || placed.mode !== "cloud") {
    throw new MatrixAuthorityError(503);
  }
  const refreshed = snapshot(await rpc("mobile_agent_lifecycle_snapshot", {
    p_owner: owner, p_request: lifecycle.requestId,
  }), lifecycle.requestId);
  if (!object(refreshed.assistant) || refreshed.assistant.answering !== "cloud") {
    throw new MatrixAuthorityError(503);
  }
  return refreshed;
}

/** The portable aliases a definition may name (assistant-portability.ts). */
const PORTABLE_ALIASES: ReadonlySet<string> = new Set(["binh-minh", "nguyet-thuc", "nhat-thuc"]);

/**
 * Writes an agent's first platform definition, and nothing else: when one already exists (written by the
 * owner's card, a Mac's seed or an earlier call) it is left byte for byte as it is. A concurrent writer
 * (`revision_conflict`) is resolved by a re-read: the definition is there, so the seed is done.
 *
 * `persona` seeds the primary assistant's own persona (atum-persona.ts, the desktop's exact bytes) under
 * the name the agent goes by, instead of an empty soul. Only a Mac-less default agent asks for it
 * (cloud-signup.ts); a Mac would have supplied the same persona itself and a non-default agent has none
 * (the desktop writes its fallback for the primary only), so both keep the empty seed.
 */
export async function seedAgentDefinition(rpc: Rpc, owner: string,
  seed: { assistantId: string; agentPrincipal: string; modelAlias: string; displayName?: string; persona?: boolean }) {
  const input = { p_owner: owner, p_assistant: seed.assistantId };
  const read = async () => {
    const current = await rpc("matrix_read_agent_definition", input);
    if (!object(current) || !object(current.assistant)
      || current.assistant.id !== seed.assistantId
      || current.assistant.principal !== seed.agentPrincipal
      || seed.displayName === undefined && typeof current.assistant.display_name !== "string"
      || !Number.isSafeInteger(current.definition_revision) || Number(current.definition_revision) < 0
      || !Number.isSafeInteger(current.identity_revision) || Number(current.identity_revision) < 1) {
      throw new MatrixAuthorityError(503);
    }
    return current as { assistant: Record<string, unknown>; definition: unknown; definition_revision: number; identity_revision: number };
  };
  const current = await read();
  if (current.definition !== null) return;
  try {
    const written = await rpc("matrix_write_agent_definition", {
      ...input,
      expected_definition_revision: current.definition_revision,
      expected_identity_revision: current.identity_revision,
      new_display_name: seed.displayName ?? current.assistant.display_name,
      new_avatar: typeof current.assistant.avatar === "string" ? current.assistant.avatar : "",
      new_definition: {
        schema_version: 1,
        soul: seed.persona ? atumAssistantSoul(typeof current.assistant.display_name === "string" ? current.assistant.display_name : undefined) : "",
        model_alias: seed.modelAlias,
        reasoning: null,
        skills: [],
      },
    });
    if (!object(written) || written.definition === null || Number(written.definition_revision) < 1) {
      throw new MatrixAuthorityError(503);
    }
  } catch (error) {
    if (!(error instanceof MatrixAuthorityError) || error.status !== 409) throw error;
    if ((await read()).definition === null) throw error;
  }
}

/**
 * The alias a new default agent's definition names: the model policy's own default for this agent (the
 * choice a cloud grant resolves to, 0226/0242), never a constant that could drift from it. The cloud broker
 * mints the grant from the policy, not from the definition, so this only keeps the card honest; a policy
 * read that fails or names something a definition cannot carry falls back to the policy's pinned default.
 */
export const POLICY_DEFAULT_ALIAS = "nguyet-thuc";
export async function policyDefaultAlias(rpc: Rpc, owner: string, agentPrincipal: string): Promise<string> {
  try {
    const snapshot = await rpc("matrix_model_choice_read", { p_owner: owner, p_agent: agentPrincipal });
    const model = object(snapshot) && object(snapshot.choice) ? snapshot.choice.model : undefined;
    if (typeof model === "string" && PORTABLE_ALIASES.has(model)) return model;
  } catch { /* the pinned default below */ }
  return POLICY_DEFAULT_ALIAS;
}

async function ensureDefaultDefinition(rpc: Rpc, owner: string, lifecycle: LifecycleRecord) {
  if (!lifecycle.assistantId || !lifecycle.agentPrincipal) throw new MatrixAuthorityError(503);
  await seedAgentDefinition(rpc, owner, { assistantId: lifecycle.assistantId, agentPrincipal: lifecycle.agentPrincipal,
    modelAlias: "binh-minh", displayName: lifecycle.displayName });
}

export function matrixAgentLifecycle(
  rpc: Rpc,
  mas: MasAuthority,
  options: {
    open(owner: DomainIdentity): boolean;
    store?: StoreCloudOptions;
    pending?(reason: "mas_user_unconfirmed"): void;
  },
): MatrixAgentLifecycleDomain {
  const execution = cloudExecutionAuthority(rpc);
  return {
    async capability(owner) {
      if (!options.open(owner)) return { profile: "atum.agent-lifecycle/1", available: false, reason: "unavailable" };
      return capability(await rpc("mobile_agent_lifecycle_capability", { p_owner: owner.principal }));
    },
    async operation(owner, input) {
      if (!options.open(owner) || !object(input) || typeof input.operation !== "string") {
        throw new MatrixAuthorityError(options.open(owner) ? 400 : 503, undefined, undefined, undefined,
          options.open(owner) ? undefined : "unavailable");
      }
      const servicePolicy = await cloudOnlyStatus(rpc);
      let lifecycle: LifecycleRecord;
      let reservedAgent: unknown;
      if (input.operation === "begin") {
        if (input.disclosureVersion === undefined) {
          const policy = servicePolicy;
          if (policy.enabled && Number.isSafeInteger(policy.disclosureVersion)) {
            Object.assign(input, { disclosureVersion: policy.disclosureVersion, disclosureBasis: "service_policy" });
          }
        }
        if ((!exact({ ...input, disclosureBasis: undefined }, ["disclosureBasis", "operation", "requestId", "displayName", "ownerDevice", "disclosureVersion"])
            && !exact({ ...input, disclosureBasis: undefined }, ["disclosureBasis", "operation", "requestId", "displayName", "ownerDevice", "disclosureVersion", "hireConfirmed"]))
          || typeof input.requestId !== "string" || !UUID.test(input.requestId)
          || typeof input.displayName !== "string" || typeof input.ownerDevice !== "string"
          || !DEVICE.test(input.ownerDevice) || !Number.isSafeInteger(input.disclosureVersion)
          || Number(input.disclosureVersion) < 1
          || (input.disclosureBasis !== undefined && !["presented", "service_policy"].includes(String(input.disclosureBasis)))
          || ("hireConfirmed" in input && typeof input.hireConfirmed !== "boolean")) throw new MatrixAuthorityError(400);
        const displayName = input.displayName.trim();
        const displayNameLength = Array.from(displayName).length;
        if (displayNameLength < 1 || displayNameLength > 40
          || /[\u0000-\u001f\u007f]/u.test(displayName)) throw new MatrixAuthorityError(400);
        const available = capability(await rpc("mobile_agent_lifecycle_capability", { p_owner: owner.principal }));
        if (available.available !== true && !(available.reason === "capacity_unavailable" && servicePolicy.enabled)) {
          const reason = typeof available.reason === "string" && REASONS.has(available.reason as MatrixRefusalReason)
            ? available.reason as MatrixRefusalReason : "unavailable";
          throw new MatrixAuthorityError(reason === "limit" ? 409 : reason === "capacity_unavailable" || reason === "unavailable" ? 503 : 403,
            undefined, undefined, undefined, reason);
        }
        // Validate/reserve the canonical name before the lifecycle row or any provider effect.
        reservedAgent = await rpc("matrix_agent_create_begin", {
          p_owner: owner.principal, p_request: input.requestId, p_name: displayName,
          p_hire_confirmed: input.hireConfirmed === true,
        });
        lifecycle = record(await rpc("mobile_agent_lifecycle_begin", {
          p_owner: owner.principal,
          p_input: {
            requestId: input.requestId,
            displayName,
            ownerDevice: input.ownerDevice,
            disclosureVersion: input.disclosureVersion,
            ...(input.disclosureBasis ? { disclosureBasis: input.disclosureBasis } : {}),
          },
        }));
      } else if (input.operation === "resume") {
        if (!exact({ ...input, disclosureBasis: undefined }, ["disclosureBasis", "operation", "requestId"]) || typeof input.requestId !== "string"
          || !UUID.test(input.requestId)) throw new MatrixAuthorityError(400);
        lifecycle = record(await rpc("mobile_agent_lifecycle_resume", {
          p_owner: owner.principal, p_request: input.requestId,
        }));
      } else throw new MatrixAuthorityError(400);

      if (!lifecycle.agentPrincipal) {
        const agent = await createMatrixAgent(owner, lifecycle.requestId, lifecycle.displayName, {
          rpc, mas, ...(reservedAgent === undefined ? {} : { reservation: reservedAgent }),
          ...(options.pending ? { pending: options.pending } : {}),
        });
        lifecycle = record(await rpc("mobile_agent_lifecycle_bind_agent", {
          p_owner: owner.principal, p_request: lifecycle.requestId, p_agent: agent.principal,
        }));
      }
      await ensureDefaultDefinition(rpc, owner.principal, lifecycle);
      if (servicePolicy.enabled) {
        await rpc("agent_home_owner_snapshot", { p_owner: owner.principal, p_agent: lifecycle.agentPrincipal });
      }

      if (!lifecycle.enrollmentId) {
        try {
          await admitCloudStoreAgent(owner, lifecycle.agentPrincipal!, rpc, options.store);
          const value = await execution.enroll(owner.principal, owner.issuer, {
            requestId: lifecycle.requestId,
            kind: "cloud",
            agentPrincipal: lifecycle.agentPrincipal,
            ownerDevice: lifecycle.ownerDevice,
            disclosureVersion: lifecycle.disclosureVersion,
            ...(lifecycle.disclosureBasis ? { disclosureBasis: lifecycle.disclosureBasis } : {}),
          });
          const enrollment = object(value) && object(value.enrollment) ? value.enrollment : null;
          if (!enrollment || typeof enrollment.enrollmentId !== "string" || !UUID.test(enrollment.enrollmentId)
            || enrollment.kind !== "cloud" || enrollment.agentPrincipal !== lifecycle.agentPrincipal) {
            throw new MatrixAuthorityError(503);
          }
          lifecycle = record(await rpc("mobile_agent_lifecycle_bind_enrollment", {
            p_owner: owner.principal, p_request: lifecycle.requestId,
            p_enrollment: enrollment.enrollmentId,
          }));
        } catch (error) { translateCloud(error); }
      }
      const current = snapshot(await rpc("mobile_agent_lifecycle_snapshot", {
        p_owner: owner.principal, p_request: lifecycle.requestId,
      }), lifecycle.requestId);
      return placeCloudAnswering(rpc, owner.principal, lifecycle, current);
    },
  };
}
