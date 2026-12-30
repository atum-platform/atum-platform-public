import "server-only";

import { cachedMatrixAuthorityConfig, sharedMasAuthority } from "../shared-mas-authority";

export type RoomVerifierCanaryCode = "ok" | "not_configured" | "credential_refused"
  | "room_not_found" | "expires_soon" | "expired" | "unavailable";

export interface RoomVerifierCanaryResult {
  code: RoomVerifierCanaryCode;
}

interface RoomVerifierCanaryOptions {
  env?: Record<string, string | undefined>;
  now?: () => number;
  read?: (roomId: string) => Promise<"ok" | "room_not_found" | "credential_refused">;
  report?: (event: "atum_room_verifier_canary", fields: Readonly<{ code: RoomVerifierCanaryCode }>) => void;
}

const alertWindowMs = 7 * 24 * 60 * 60 * 1_000;
const localRoomId = /^![!-.0-9;-~]+:atumplatform\.com$/u;
const canonicalUtc = /^(\d{4})-(\d{2})-(\d{2})T([01]\d|2[0-3]):([0-5]\d):([0-5]\d)(?:\.(\d{1,9}))?Z$/u;

function parseCanonicalUtc(value: string): number {
  const match = canonicalUtc.exec(value);
  if (!match) return Number.NaN;
  const [, yearText, monthText, dayText, hourText, minuteText, secondText, fraction = ""] = match;
  const year = Number(yearText);
  const month = Number(monthText);
  const day = Number(dayText);
  if (month < 1 || month > 12 || day < 1 || day > 31) return Number.NaN;
  const date = new Date(0);
  date.setUTCFullYear(year, month - 1, day);
  date.setUTCHours(
    Number(hourText),
    Number(minuteText),
    Number(secondText),
    Number(fraction.slice(0, 3).padEnd(3, "0")),
  );
  if (date.getUTCFullYear() !== year || date.getUTCMonth() !== month - 1 || date.getUTCDate() !== day)
    return Number.NaN;
  return date.getTime();
}

/** One secret-free, read-only check on the existing app-launch cron. The
 * result is deliberately a small closed code: logs never receive the room,
 * token, expiry timestamp, upstream body, or request URL. */
export async function roomVerifierCanary(options: RoomVerifierCanaryOptions = {}): Promise<RoomVerifierCanaryResult> {
  const env = options.env ?? process.env;
  const roomId = env.ATUM_MATRIX_ROOM_VERIFIER_CANARY_ROOM_ID;
  const expiresAt = env.ATUM_MATRIX_ROOM_VERIFIER_EXPIRES_AT;
  const token = env.ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN;
  const report = options.report ?? ((event, fields) => fields.code === "ok"
    ? console.info(event, fields)
    : console.warn(event, fields));
  const finish = (code: RoomVerifierCanaryCode): RoomVerifierCanaryResult => {
    try { report("atum_room_verifier_canary", { code }); } catch { /* diagnostics never change maintenance */ }
    return { code };
  };

  if (env.ATUM_MATRIX_DOMAIN_ENABLED !== "true" || !token || !roomId || !expiresAt)
    return finish("not_configured");
  const expiry = parseCanonicalUtc(expiresAt);
  if (roomId.length > 1_024 || !localRoomId.test(roomId) || !Number.isFinite(expiry))
    return finish("not_configured");

  let probe: "ok" | "room_not_found" | "credential_refused";
  try {
    if (options.read) probe = await options.read(roomId);
    else {
      const config = cachedMatrixAuthorityConfig(env);
      if (!config?.roomVerifierAccessToken) return finish("not_configured");
      const read = sharedMasAuthority(config).synapseRoomCanary;
      if (!read) return finish("not_configured");
      probe = await read(roomId);
    }
  } catch {
    return finish("unavailable");
  }
  if (probe === "credential_refused") return finish("credential_refused");

  const remaining = expiry - (options.now ?? Date.now)();
  if (remaining <= 0) return finish("expired");
  if (remaining <= alertWindowMs) return finish("expires_soon");
  if (probe === "room_not_found") return finish("room_not_found");
  return finish("ok");
}
