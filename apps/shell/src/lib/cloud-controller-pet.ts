import { validAccountPreferencesSnapshot } from "./account-preferences.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding } from "./cloud-controller-definition.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";
import type { MatrixPetsDomain } from "./matrix-pets.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const FRESH_MS = 5_000;
const timestamp = (value: unknown): number => typeof value === "string" && /^\d{4}-\d{2}-\d{2}T/.test(value)
  ? Date.parse(value) : NaN;

/** A capability projection only: no sprite, preferences, owner token or write authority. */
export async function controllerPetBinding(input: {
  controller: string; digest: string; executor: string; issuer: string; request: Request;
  rpc: Rpc; mas: MasAuthority; ownerAllowed(principal: string): boolean; pets: MatrixPetsDomain;
}) {
  const { controller, digest, executor, issuer, request, rpc, mas, ownerAllowed, pets } = input;
  const readBinding = async () => {
    const binding = await controllerCloudBinding({ controller, digest, executor, issuer, rpc, ownerAllowed }) as any;
    // 0159's one-live-cloud-executor index binds this non-revoked enrollment to
    // the status row; that existing read also checks executor state and expiry.
    const status = await rpc("cloud_execution_status", { p_owner: binding.ownerPrincipal });
    if (!Array.isArray(status?.agents)) throw new CloudAuthorityError(503, "store_unavailable");
    const rows = status.agents.filter((row: any) => row?.agentPrincipal === binding.agentPrincipal);
    if (rows.length !== 1 || rows[0].executor !== "cloud" || !["ready", "busy"].includes(rows[0].readiness)
      || rows[0].enrollment?.state !== "active" || rows[0].enrollment?.trust !== "trusted") throw new CloudAuthorityError(403);
    return binding;
  };
  const binding = await readBinding();
  await activeCloudParticipants(mas, issuer, binding);
  const rows = await rpc("matrix_agents_projection", { p_owner: binding.ownerPrincipal });
  if (!Array.isArray(rows)) throw new CloudAuthorityError(503, "store_unavailable");
  const agents = rows.filter(row => row?.principal === binding.agentPrincipal);
  if (agents.length !== 1 || !UUID.test(agents[0]?.id ?? "")) throw new CloudAuthorityError(403);
  // Reuse the owner's authoritative Store-entitlement + SQL read with server-derived
  // identity. The controller never supplies an owner/agent or borrows a MAS token.
  const value = await pets({ principal: binding.ownerPrincipal, issuer, subject: binding.ownerMasUser }, request,
    { kind: "pets", action: "selection", assistantId: agents[0].id }) as any;
  const current = await readBinding();
  if (["ownerPrincipal", "agentPrincipal", "masUser", "ownerMasUser", "deviceId"].some(key => current[key] !== binding[key]))
    throw new CloudAuthorityError(403);
  const now = Date.now(), serverTime = timestamp(value?.serverTime);
  if (!value || value.owner !== binding.ownerPrincipal || value.agent !== binding.agentPrincipal
    || !Number.isSafeInteger(value.revision) || value.revision < 0 || !Number.isFinite(serverTime)
    || serverTime < now - FRESH_MS || serverTime > now + FRESH_MS
    || ![null, "default", "explicit"].includes(value.provenance) || (value.pet === null) !== (value.provenance === null)
    || ![null, "owned", "visiting", "available"].includes(value.access)
    || !(value.visitEndsAt === null || Number.isFinite(timestamp(value.visitEndsAt)))
    || value.pet !== null && !validAccountPreferencesSnapshot({ schema_version: 1,
      assistants: { [binding.agentPrincipal]: { pet: value.pet } } })) throw new CloudAuthorityError(503);
  let enabled = value.pet?.enabled === true && value.pet.ref !== null && value.access !== null;
  let validUntil = Math.min(now + FRESH_MS, serverTime + FRESH_MS);
  if (value.access === "visiting") {
    const endsAt = timestamp(value.visitEndsAt);
    if (!Number.isFinite(endsAt)) throw new CloudAuthorityError(503);
    if (endsAt <= now) enabled = false;
    else validUntil = Math.min(validUntil, endsAt);
  }
  if (validUntil <= now) throw new CloudAuthorityError(503);
  return { executorId: executor, agentPrincipal: binding.agentPrincipal, revision: value.revision, enabled, validUntil };
}
