import { CloudAuthorityError } from "./cloud-execution-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const REASONS = new Set([
  "trial_expired",
  "trial_not_accepted",
  "paid_lapsed",
  "no_offer",
  "entitlement_required",
]);

function object(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function exact(value: Record<string, unknown>, keys: readonly string[]) {
  return Object.keys(value).sort().join(",") === [...keys].sort().join(",");
}

export interface CloudAccessTick {
  readonly profile: "atum.agent-access/1";
  readonly operation: "tick";
  readonly executorId: string;
}

export function cloudAccessTickInput(value: unknown): CloudAccessTick {
  if (!object(value) || !exact(value, ["profile", "operation", "executorId"])
    || value.profile !== "atum.agent-access/1" || value.operation !== "tick"
    || typeof value.executorId !== "string" || !UUID.test(value.executorId)) {
    throw new CloudAuthorityError(400, "invalid");
  }
  return value as unknown as CloudAccessTick;
}

export function cloudAccessTickResult(value: unknown): Record<string, unknown> {
  if (!object(value) || value.profile !== "atum.agent-access/1"
    || !Number.isSafeInteger(value.asOf) || Number(value.asOf) < 0
    || typeof value.rotationAllowed !== "boolean") {
    throw new CloudAuthorityError(503, "unavailable");
  }
  if (value.state === "available") {
    if (!exact(value, ["profile", "state", "effective", "rotationAllowed", "asOf"])
      || !["trial", "paid"].includes(String(value.effective)) || value.rotationAllowed !== true) {
      throw new CloudAuthorityError(503, "unavailable");
    }
    return value;
  }
  const allowed = ["profile", "state", "effective", "reason", "episodeId", "startedAt",
    "stuckAt", "finalAt", "rotationAllowed", "asOf", ...(value.statusCode === undefined ? [] : ["statusCode"])];
  const expectedStatus = Number(value.asOf) >= Number(value.finalAt) ? "access_final"
    : Number(value.asOf) >= Number(value.stuckAt) ? "stuck" : undefined;
  if (value.state !== "refused" || value.effective !== "none" || !exact(value, allowed)
    || !REASONS.has(String(value.reason)) || typeof value.episodeId !== "string" || !UUID.test(value.episodeId)
    || ![value.startedAt, value.stuckAt, value.finalAt].every(item => Number.isSafeInteger(item) && Number(item) >= 0)
    || Number(value.stuckAt) !== Number(value.startedAt) + 5 * 60_000
    || Number(value.finalAt) !== Number(value.startedAt) + 30 * 24 * 60 * 60_000
    || value.statusCode !== expectedStatus
    || (expectedStatus === "access_final") !== (value.rotationAllowed === false)) {
    throw new CloudAuthorityError(503, "unavailable");
  }
  return value;
}
