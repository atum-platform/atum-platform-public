import { BoundaryError, boundedBody, checkRequest, type ConnectionServices, type SupervisorAuthority } from "./connection-device-flow.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { exactKeys, findForbiddenHeader, hasJsonContentType, isPlainObject } from "./http-guards.ts";

/** The enrolled host plus one runtime bearer, as host-chats.ts admits it. The four G14 backend
 * routes (google, files, profiles, discovery) share this entry; each one then lets SQL re-check the
 * bearer, because the owner, agent and generation are the bearer's, never the body's. */
export interface HostBackendDeps { authenticateSupervisor: ConnectionServices["authenticateSupervisor"] }
export interface HostAdmission { authority: SupervisorAuthority; credential: string; body: Record<string, unknown> }

export const hostIdentityFields = ["owner", "agent", "generation", "computer", "incarnation", "audience"] as const;
const PROCESS = /^[a-f0-9]{64}$/;
export const isId = (value: unknown): value is string => typeof value === "string" && value.length > 0 && value.length <= 512;
export const isRecord = isPlainObject;

/** `keys` is the exact key set of the body, or a function for a form with optional keys. */
export async function admitHostBackend(request: Request, deps: HostBackendDeps,
  keys: readonly string[] | ((body: Record<string, unknown>) => boolean), maxBytes = 8192,
  allowedAudiences: readonly string[] = ["owner"]): Promise<HostAdmission> {
  checkRequest(request);
  if (findForbiddenHeader(request.headers, ["origin", "cookie", "x-atum-principal", "x-atum-controller"])) throw new BoundaryError(403);
  const credential = request.headers.get("x-atum-runtime-credential");
  if (!credential || !/^[A-Za-z0-9_-]{1,8192}$/.test(credential)) throw new BoundaryError(401);
  if (!hasJsonContentType(request)) throw new BoundaryError(400);
  const authority = await deps.authenticateSupervisor(request);
  let body: unknown;
  try { body = JSON.parse(await boundedBody(request, maxBytes)); } catch (error) {
    throw error instanceof BoundaryError ? error : new BoundaryError(400);
  }
  if (!isRecord(body)) throw new BoundaryError(400);
  const valid = typeof keys === "function" ? keys(body) : exactKeys(body, keys);
  if (!valid || !isId(body.operationId) || typeof body.processCredentialId !== "string" || !PROCESS.test(body.processCredentialId))
    throw new BoundaryError(400);
  if (!allowedAudiences.includes(authority.audience) || !Number.isSafeInteger(authority.generation) || authority.generation < 1
    || body.owner !== authority.owner || body.agent !== authority.agent || body.generation !== authority.generation)
    throw new BoundaryError(403);
  return { authority, credential, body };
}

/** The same enrolled host and identity again, after I/O: a replaced or revoked process never releases an old result. */
export async function reauthenticateHost(request: Request, deps: HostBackendDeps, authority: SupervisorAuthority): Promise<void> {
  const host = await deps.authenticateSupervisor(request);
  if (hostIdentityFields.some(field => host[field] !== authority[field])) throw new BoundaryError(403);
}

/** Closed domain errors become the boundary's bare statuses; no text or reason leaves the host route. */
export function boundaryOf(error: unknown): unknown {
  return error instanceof MatrixAuthorityError || error instanceof CloudAuthorityError ? new BoundaryError(error.status) : error;
}
