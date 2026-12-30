import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import { cloudBody } from "./matrix-cloud-domain.ts";
import { matrixAgentAvatarInput, type MatrixAgentAvatar } from "./matrix-agent-avatar.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const SOUL_BYTES = 65_536;
const NAME_INPUT = 4_096;
// A 2 MiB canonical photo expands to about 2.8 MiB in base64 JSON.
const BODY_BYTES = 3 * 1024 * 1024;
const ERRORS = new Set(["conflict", "denied", "duplicate", "invalid", "locked", "missing", "offline", "reserved", "unavailable"]);

type AgentProfileInput =
  | { operation: "list" }
  | { operation: "read"; target?: string }
  | { operation: "avatar"; target?: string; avatar: ReturnType<typeof matrixAgentAvatarInput> }
  | { operation: "update"; target?: string; expectedDefinitionRevision: number; expectedIdentityRevision: number;
      displayName?: string; soul?: string };

function object(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function exact(value: Record<string, unknown>, keys: readonly string[]): boolean {
  return Object.keys(value).sort().join(",") === [...keys].sort().join(",");
}

function revision(value: unknown, minimum: number): value is number {
  return Number.isSafeInteger(value) && Number(value) >= minimum;
}

/** Closed input for the authenticated controller route. Identity and Main are never inputs. */
export function agentProfileInput(value: unknown): AgentProfileInput {
  if (!object(value) || typeof value.operation !== "string") throw new CloudAuthorityError(400, "invalid");
  const target = value.target;
  if (target !== undefined && (typeof target !== "string" || !UUID.test(target))) throw new CloudAuthorityError(400, "invalid");
  if (value.operation === "list") {
    if (!exact(value, ["operation"])) throw new CloudAuthorityError(400, "invalid");
    return { operation: "list" };
  }
  if (value.operation === "read") {
    if (!exact(value, target === undefined ? ["operation"] : ["operation", "target"]))
      throw new CloudAuthorityError(400, "invalid");
    return { operation: "read", ...(target === undefined ? {} : { target }) };
  }
  if (value.operation === "avatar") {
    if (!exact(value, target === undefined ? ["operation", "avatar"] : ["operation", "target", "avatar"]))
      throw new CloudAuthorityError(400, "invalid");
    try {
      return { operation: "avatar", ...(target === undefined ? {} : { target }),
        avatar: matrixAgentAvatarInput(value.avatar) };
    } catch (error) {
      if (error instanceof MatrixAuthorityError && error.status === 400)
        throw new CloudAuthorityError(400, "invalid");
      throw error;
    }
  }
  if (value.operation !== "update" || !exact(value, ["operation", "expectedDefinitionRevision", "expectedIdentityRevision",
    ...(target === undefined ? [] : ["target"]), ...(value.displayName === undefined ? [] : ["displayName"]),
    ...(value.soul === undefined ? [] : ["soul"])])
    || !revision(value.expectedDefinitionRevision, 0) || !revision(value.expectedIdentityRevision, 1)
    || value.displayName === undefined && value.soul === undefined
    || value.displayName !== undefined && (typeof value.displayName !== "string" || value.displayName.length > NAME_INPUT)
    || value.soul !== undefined && (typeof value.soul !== "string" || Buffer.byteLength(value.soul, "utf8") > SOUL_BYTES))
    throw new CloudAuthorityError(400, "invalid");
  return { operation: "update", ...(target === undefined ? {} : { target }),
    expectedDefinitionRevision: value.expectedDefinitionRevision, expectedIdentityRevision: value.expectedIdentityRevision,
    ...(value.displayName === undefined ? {} : { displayName: value.displayName }),
    ...(value.soul === undefined ? {} : { soul: value.soul }) };
}

function rosterEntry(value: unknown): Record<string, unknown> {
  if (!object(value) || !exact(value, ["principal", "displayName", "isMain", "definitionRevision", "identityRevision", "avatarUrl",
    ...(value.matrixUser === undefined ? [] : ["matrixUser"])])
    || typeof value.principal !== "string" || !UUID.test(value.principal)
    || typeof value.displayName !== "string" || value.displayName.length > NAME_INPUT
    || typeof value.isMain !== "boolean" || !revision(value.definitionRevision, 0) || !revision(value.identityRevision, 1)
    || value.matrixUser !== undefined && (typeof value.matrixUser !== "string"
      || !/^@[^:\s]+:[^\s]+$/.test(value.matrixUser) || value.matrixUser.length > 1_024)
    || !(value.avatarUrl === null || typeof value.avatarUrl === "string" && value.avatarUrl.length <= 2_048))
    throw new CloudAuthorityError(503, "store_unavailable");
  return value;
}

/** Validate the SQL boundary and bind successful output to this executor and origin. */
export function agentProfileResult(value: unknown, executor: string, origin: string): Record<string, unknown> {
  if (object(value) && exact(value, ["error"]) && ERRORS.has(String(value.error))) return value;
  if (!object(value) || value.executorId !== executor || value.originPrincipal !== origin || typeof value.originIsMain !== "boolean")
    throw new CloudAuthorityError(503, "store_unavailable");
  const base = ["executorId", "originPrincipal", "originIsMain"];
  if (exact(value, [...base, "agents"])) {
    if (!Array.isArray(value.agents) || value.agents.length > 100) throw new CloudAuthorityError(503, "store_unavailable");
    value.agents.forEach(rosterEntry);
    return value;
  }
  if (!exact(value, [...base, "profile"]) || !object(value.profile)) throw new CloudAuthorityError(503, "store_unavailable");
  if (!exact(value.profile, ["principal", "displayName", "isMain", "definitionRevision", "identityRevision", "avatarUrl", "soul"]))
    throw new CloudAuthorityError(503, "store_unavailable");
  const { soul, ...entry } = value.profile;
  rosterEntry(entry);
  if (typeof soul !== "string" || Buffer.byteLength(soul, "utf8") > SOUL_BYTES) throw new CloudAuthorityError(503, "store_unavailable");
  return value;
}

/**
 * POST `executors/{id}/profiles`. The controller credential establishes the origin;
 * SQL re-authenticates it and derives current owner/Main authority in the same transaction.
 */
export async function controllerAgentProfiles(input: ControllerAuthorityInput & { request: Request; avatar?: MatrixAgentAvatar }) {
  if (input.request.method !== "POST" || new URL(input.request.url).search || !UUID.test(input.executor))
    throw new CloudAuthorityError(400, "invalid");
  const body = agentProfileInput(await cloudBody(input.request, BODY_BYTES));
  const binding = await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas, input.issuer, binding);
  if (body.operation === "avatar") {
    if (!input.avatar) throw new CloudAuthorityError(503, "not_configured");
    const target = body.target ?? binding.agentPrincipal;
    try {
      await input.avatar(binding.ownerPrincipal,binding.agentPrincipal,target,body.avatar);
    } catch (error) {
      if (error instanceof MatrixAuthorityError) {
        const reason = error.status === 400 ? "invalid"
          : error.status === 403 ? "denied"
            : error.status === 404 ? "missing"
              : error.status === 409 ? "conflict" : "unavailable";
        return { error: reason };
      }
      throw error;
    }
    const result = await input.rpc("cloud_controller_agent_profiles", {
      p_controller: input.controller, p_executor: input.executor, p_credential_digest: input.digest,
      p_input: { operation: "read", ...(body.target === undefined ? {} : { target: body.target }) },
    });
    return agentProfileResult(result,input.executor,binding.agentPrincipal);
  }
  return agentProfileResult(await input.rpc("cloud_controller_agent_profiles", {
    p_controller: input.controller, p_executor: input.executor, p_credential_digest: input.digest, p_input: body,
  }), input.executor, binding.agentPrincipal);
}
