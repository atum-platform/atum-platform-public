import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { BoundaryError, failure, reply } from "./connection-device-flow.ts";
import { admitHostBackend, boundaryOf, reauthenticateHost, type HostBackendDeps } from "./host-backend.ts";

export const HOST_GOOGLE_INDEX_DENIAL_HEADER = "X-Atum-Google-Index-Denial";
export const HOST_GOOGLE_INDEX_DENIAL_REASON = "google_connection_refused";

function hostGoogleFailure(error: unknown, confirmedGoogleDenial = false): Response {
  const boundary = boundaryOf(error);
  const response = failure(boundary);
  if (confirmedGoogleDenial && boundary instanceof BoundaryError && boundary.status === 403) {
    response.headers.set(HOST_GOOGLE_INDEX_DENIAL_HEADER, HOST_GOOGLE_INDEX_DENIAL_REASON);
  }
  if (error instanceof CloudAuthorityError && error.retryAfterSeconds !== undefined) {
    response.headers.set("Retry-After", String(error.retryAfterSeconds));
  }
  return response;
}

interface HostGoogleDeps extends HostBackendDeps {
  /** googleConnectionAuthority(rpc).hostToken: SQL checks the bearer, the agent's eligibility,
   * the account's Google data policy, source gate and connection;
   * the sealed refresh token is opened here and never leaves this process. */
  hostToken(credential: string): Promise<Record<string, unknown>>;
}

interface HostGoogleDriveIndexTokenDeps extends HostBackendDeps {
  hostDriveIndexToken(credential: string): Promise<Record<string, unknown>>;
}

interface HostGoogleDriveIndexCheckDeps extends HostBackendDeps {
  hostDriveIndexCheck(credential: string, revision: number): Promise<Record<string, unknown>>;
}

const HOST_GOOGLE_KEYS = ["agent", "generation", "operationId", "owner", "processCredentialId"] as const;
const HOST_GOOGLE_CHECK_KEYS = ["agent", "connectionRevision", "generation", "operationId", "owner", "processCredentialId"] as const;

/** G14's Google broker mints one access token per operation. The body is exactly what the host
 * sends and names nothing the bearer does not already say. */
export function hostGoogle(deps: HostGoogleDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential } = await admitHostBackend(request, deps, HOST_GOOGLE_KEYS);
      const token = await deps.hostToken(credential);
      // Same enrolled host, same identity: a bearer revoked or replaced while Google answered never gets the token.
      await reauthenticateHost(request, deps, authority);
      if (typeof token.accessToken !== "string") throw new BoundaryError(503);
      return reply(token);
    } catch (error) { return hostGoogleFailure(error); }
  };
}

/** G2-B Google Drive index token broker: mints a short-lived Drive access token + connectionRevision
 * on the same enrolled host/process boundary and never releases a refresh token or to a revoked host. */
export function hostGoogleDriveIndexToken(deps: HostGoogleDriveIndexTokenDeps) {
  return async (request: Request): Promise<Response> => {
    let admittedAuthority: Awaited<ReturnType<typeof admitHostBackend>>["authority"] | null = null;
    let googleStage = false;
    try {
      const { authority, credential } = await admitHostBackend(request, deps, HOST_GOOGLE_KEYS);
      admittedAuthority = authority;
      googleStage = true;
      const token = await deps.hostDriveIndexToken(credential);
      googleStage = false;
      await reauthenticateHost(request, deps, authority);
      if (typeof token.accessToken !== "string"
        || !Number.isSafeInteger(token.connectionRevision) || Number(token.connectionRevision) < 1
        || !Array.isArray(token.scopes)
        || "refreshToken" in token || "refresh_token" in token || "refreshCiphertext" in token) {
        throw new BoundaryError(503);
      }
      return reply(token);
    } catch (error) {
      let confirmedGoogleDenial = false;
      const boundary = boundaryOf(error);
      if (googleStage && boundary instanceof BoundaryError && boundary.status === 403 && admittedAuthority) {
        try {
          await reauthenticateHost(request, deps, admittedAuthority);
          confirmedGoogleDenial = true;
        } catch {
          confirmedGoogleDenial = false;
        }
      }
      return hostGoogleFailure(error, confirmedGoogleDenial);
    }
  };
}

/** G2-B post-index revision confirmation broker: fails closed (403) when the connection was
 * disconnected, revoked, opted out, or rotated to a new revision. */
export function hostGoogleDriveIndexCheck(deps: HostGoogleDriveIndexCheckDeps) {
  return async (request: Request): Promise<Response> => {
    let admittedAuthority: Awaited<ReturnType<typeof admitHostBackend>>["authority"] | null = null;
    let googleStage = false;
    try {
      const { authority, credential, body } = await admitHostBackend(request, deps, HOST_GOOGLE_CHECK_KEYS);
      admittedAuthority = authority;
      if (!Number.isSafeInteger(body.connectionRevision) || Number(body.connectionRevision) < 1) {
        throw new BoundaryError(400);
      }
      googleStage = true;
      const checked = await deps.hostDriveIndexCheck(credential, Number(body.connectionRevision));
      googleStage = false;
      await reauthenticateHost(request, deps, authority);
      if (checked.state !== "active" || checked.connectionRevision !== body.connectionRevision) {
        throw new BoundaryError(503);
      }
      return reply(checked);
    } catch (error) {
      let confirmedGoogleDenial = false;
      const boundary = boundaryOf(error);
      if (googleStage && boundary instanceof BoundaryError && boundary.status === 403 && admittedAuthority) {
        try {
          await reauthenticateHost(request, deps, admittedAuthority);
          confirmedGoogleDenial = true;
        } catch {
          confirmedGoogleDenial = false;
        }
      }
      return hostGoogleFailure(error, confirmedGoogleDenial);
    }
  };
}
