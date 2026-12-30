import { CloudAuthorityError } from "./cloud-execution-authority.ts";

function object(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}
function exact(value: Record<string, unknown>, keys: string[]) {
  return Object.keys(value).sort().join(",") === keys.sort().join(",");
}
const flow = (value: unknown): value is string => typeof value === "string" && /^[!-~]{1,255}$/.test(value);
const decimals = (value: unknown): value is [number,number,number] => Array.isArray(value) && value.length === 3
  && value.every(n => Number.isSafeInteger(n) && n >= 1000 && n <= 9191);

export function readerVerificationInput(input: Record<string, unknown>, owner: boolean) {
  if (!exact(input,owner ? ["flowId","ownerDevice","decimal"] : ["flowId","decimal"])
    || !flow(input.flowId) || !decimals(input.decimal) || owner && !flow(input.ownerDevice))
    throw new CloudAuthorityError(400,"invalid");
  return input;
}

/** Strict server projection. SAS never enters generic status or renderer views. */
export function readerVerificationResult(value: unknown, owner: boolean, expectedDevice?: string) {
  if (!object(value) || !exact(value,["verification"])) throw new CloudAuthorityError(503,"unavailable");
  if (value.verification === null) return value;
  const v=value.verification;
  if (!object(v) || !exact(v,owner ? ["flowId","ownerDevice","deviceId","decimal","expiresAt","state"] : ["flowId","expiresAt","state"])
    || !flow(v.flowId) || !Number.isSafeInteger(v.expiresAt) || (v.expiresAt as number) > Date.now()+120001
    || !["pending","confirmed","cancelled","expired"].includes(String(v.state))
    || v.state !== "expired" && (v.expiresAt as number)<=Date.now()
    || owner && (!flow(v.ownerDevice) || !flow(v.deviceId) || !decimals(v.decimal))
    || owner && expectedDevice !== undefined && v.ownerDevice !== expectedDevice)
    throw new CloudAuthorityError(503,"unavailable");
  return value;
}
