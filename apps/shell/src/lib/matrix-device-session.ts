import { MatrixSessionDeviceIdSchema } from "@atum/protocol";
import { MatrixAuthorityError } from "./matrix-authority.ts";

const devicePrefixes = ["urn:matrix:client:device:", "urn:matrix:org.matrix.msc2967.client:device:"];
const apiScopes = ["urn:matrix:client:api:*", "urn:matrix:org.matrix.msc2967.client:api:*"];
const atumAccountScope = "urn:atum:account";
const combinedDevice = /^[A-Za-z0-9._~!$&'()*+,;=:@/\-]{10,255}$/u;
const ulid = /^[0-7][0-9A-HJKMNP-TV-Z]{25}$/u;

/** Every Matrix device a stored scope names, under either alias. */
export const matrixScopeDevices = (scope: string) => [...new Set(scope.split(" ").flatMap(value =>
  devicePrefixes.flatMap(prefix => value.startsWith(prefix) ? [value.slice(prefix.length)] : [])))];

/** The domain bearer has only openid. Prove the calling Matrix device with its
 * own access token, introspected by the same trusted MAS connection. */
export function currentMatrixDevice(result: any, issuer: string, subject: string, now = Date.now()): string {
  if (result?.active !== true || result.sub !== subject || result.token_type !== "access_token"
    || (result.iss !== undefined && result.iss !== issuer)
    || (result.exp !== undefined && (!Number.isFinite(result.exp) || result.exp <= now / 1000))
    || !Number.isFinite(result.nbf) || result.nbf > now / 1000 + 5 || typeof result.scope !== "string")
    throw new MatrixAuthorityError(401);
  const scopes = result.scope.split(" ");
  if (!apiScopes.some(scope => scopes.includes(scope)))
    throw new MatrixAuthorityError(401);
  const devices = new Set<string>(scopes.flatMap((scope: string) => devicePrefixes.flatMap(prefix =>
    scope.startsWith(prefix) ? [scope.slice(prefix.length)] : [])));
  if (devices.size !== 1) throw new MatrixAuthorityError(401);
  const deviceId = [...devices][0];
  if (!MatrixSessionDeviceIdSchema.safeParse(deviceId).success) throw new MatrixAuthorityError(401);
  return deviceId!;
}

/** The pinned MAS introspection connection authenticates the issuer. MAS
 * personal sessions omit iss and report integer seconds. Check any returned
 * issuer, accept only the one-second rounding boundary and take the earlier
 * deadline. These two dedicated devices must have no non-Matrix scopes. */
export function personalSessionExpiry(
  result: unknown, issuer: string, subject: string, device: string, issuedExpiry: number,
): number {
  if (currentMatrixDevice(result, issuer, subject) !== device) throw new MatrixAuthorityError(401);
  const { exp, scope } = result as { exp: number; scope: string };
  const allowed = new Set([...apiScopes, ...devicePrefixes.map(prefix => prefix + device)]);
  if (!Number.isSafeInteger(exp) || !Number.isFinite(issuedExpiry) || issuedExpiry <= Date.now()
    || Math.abs(exp * 1000 - issuedExpiry) > 1000 || scope.split(" ").some(value => !allowed.has(value)))
    throw new MatrixAuthorityError(401);
  return Math.min(issuedExpiry, exp * 1000);
}

export function matrixBindingProof(result: unknown, { issuer, subject }: { issuer: string; subject: string }, clientId: string, combined = false, now = Date.now()) {
  if (result === null || typeof result !== "object" || Array.isArray(result)) throw new MatrixAuthorityError(401);
  const { client_id, exp, nbf, scope } = result as Record<string, unknown>;
  if (client_id !== clientId || typeof exp !== "number" || !Number.isSafeInteger(exp)
    || typeof nbf !== "number" || !Number.isSafeInteger(nbf) || nbf < 0 || nbf >= exp
    || typeof scope !== "string" || scope.length > 2048) throw new MatrixAuthorityError(401);
  const deviceId = currentMatrixDevice(result, issuer, subject, now);
  // MAS introspection supplies both aliases even when the grant requested only one.
  const devices = devicePrefixes.map(prefix => prefix + deviceId);
  const tokens = scope.split(" ");
  const scopes = new Set(tokens);
  const allowed = new Set(["openid", ...apiScopes, ...devices]);
  if (combined) {
    allowed.add(atumAccountScope);
    if (!scopes.has(atumAccountScope) || !scopes.has("openid") || scopes.size !== tokens.length
      || !combinedDevice.test(deviceId)) throw new MatrixAuthorityError(401);
  }
  if ([...scopes].some(value => !allowed.has(value))
    || !apiScopes.some((api, index) => scopes.has(api) && scopes.has(devices[index]!)))
    throw new MatrixAuthorityError(401);
  return { issuer, subject, clientId, deviceId, expiresAt: exp, notBefore: nbf, scopeFamily: "matrix" as const };
}

interface Session { id: string; type: string; attributes: Record<string, any> }
interface SessionTransport {
  request(path: string, method: "GET" | "POST"): Promise<Response>;
  json(response: Response, limit: number): Promise<any>;
}

/** MAS admin v1 owns invalidation and the subsequent homeserver device sync. */
export async function finishOwnDeviceSessions(transport: SessionTransport, binding: {
  masUser: string; deviceId: string; currentDeviceId: string;
}): Promise<void> {
  if (binding.deviceId === binding.currentDeviceId) throw new MatrixAuthorityError(409);
  await finishMasSessions(transport, binding.masUser, (item) => item.type === "compat-session"
    ? item.attributes.device_id === binding.deviceId
    : item.attributes.scope.split(" ").some((scope: string) =>
      devicePrefixes.some(prefix => scope === `${prefix}${binding.deviceId}`)));
}

/** Account deletion ends every OAuth2 and compatibility grant, including domain-only grants. */
export async function finishMasSessions(
  transport: SessionTransport, masUser: string, matches: (session: Session) => boolean = () => true,
): Promise<void> {
  if (!ulid.test(masUser)) throw new MatrixAuthorityError(503);
  const unavailable = () => new MatrixAuthorityError(503);
  const parseSession = (item: any, kind: string): Session => {
    if (item?.type !== kind || !ulid.test(item.id) || item.attributes?.user_id !== masUser
      || !(item.attributes.finished_at === null || (typeof item.attributes.finished_at === "string"
        && Number.isFinite(Date.parse(item.attributes.finished_at))))) throw unavailable();
    if (kind === "oauth2-session" ? typeof item.attributes.scope !== "string"
      : !(item.attributes.device_id === null || typeof item.attributes.device_id === "string")) throw unavailable();
    return item;
  };
  const read = async (path: string) => {
    const response = await transport.request(path, "GET");
    if (!response.ok) { await response.body?.cancel(); throw unavailable(); }
    return transport.json(response, 256 * 1024);
  };
  const targets: Array<{ path: string; item: Session }> = [];
  // Collect and validate both complete lists before any write. Never follow an
  // upstream next URL with the privileged bearer. Reconstruct a bounded cursor.
  for (const [collection, kind] of [["oauth2-sessions", "oauth2-session"], ["compat-sessions", "compat-session"]]) {
    let after: string | undefined;
    const seen = new Set<string>();
    for (let page = 0; ; page++) {
      if (page === 32) throw unavailable();
      const query = new URLSearchParams({ "filter[user]": masUser, "filter[status]": "active", "page[first]": "100" });
      if (after) query.set("page[after]", after);
      const body = await read(`/api/admin/v1/${collection}?${query}`);
      if (!Array.isArray(body?.data) || body.data.length > 100 || !body.links || typeof body.links !== "object" || Array.isArray(body.links)
        || !(body.links.next == null || typeof body.links.next === "string")) throw unavailable();
      for (const raw of body.data) {
        const item = parseSession(raw, kind!);
        if (seen.has(item.id)) throw unavailable();
        seen.add(item.id);
        if (matches(item) && item.attributes.finished_at === null)
          targets.push({ path: `/api/admin/v1/${collection}/${item.id}`, item });
      }
      if (body.links.next == null) break;
      if (!body.data.length) throw unavailable();
      after = body.data.at(-1).id;
    }
  }
  for (const { path, item } of targets) {
    const response = await transport.request(`${path}/finish`, "POST");
    // MAS returns 400 AlreadyFinished for a concurrent finish. Confirm the exact
    // resource's terminal state, never turn an arbitrary 400/404 into success.
    if (response.status === 400) {
      await response.body?.cancel();
      const current = parseSession((await read(path)).data, item.type);
      if (current.id !== item.id || !matches(current) || current.attributes.finished_at === null) throw unavailable();
    } else {
      if (!response.ok) { await response.body?.cancel(); throw unavailable(); }
      const current = parseSession((await transport.json(response, 16384)).data, item.type);
      if (current.id !== item.id || !matches(current) || current.attributes.finished_at === null) throw unavailable();
    }
  }
}
