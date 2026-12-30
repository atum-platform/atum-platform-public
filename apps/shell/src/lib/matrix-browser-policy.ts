import { isFirstPartyClientRoleMatch, type FirstPartyClientKind } from "./first-party-clients.ts";

export interface MatrixBrowserConfig {
  clientId: string;
  origins: readonly string[];
  /** Optional browser combined grant (`urn:atum:account`), admitted only on browser routes. */
  combinedClientId?: string;
}

type NativeMatrixClients = {
  nativeClientId: string;
  introspectionClientId: string;
  operatorClientId: string;
};

function browserConfigError(): never {
  throw new Error("invalid matrix browser configuration");
}

function clientId(value: string | undefined): string {
  if (!value || value.length > 1024 || value.trim() !== value || /[\r\n\0]/.test(value)) browserConfigError();
  return value;
}

export function matrixBrowserOrigins(value: string | undefined): readonly string[] {
  if (value === undefined || value === "") return [];
  if (value.length > 4096) browserConfigError();

  let parsed: unknown;
  try {
    parsed = JSON.parse(value);
  } catch {
    browserConfigError();
  }
  if (!Array.isArray(parsed) || parsed.length > 32) browserConfigError();

  const origins: string[] = [];
  const seen = new Set<string>();
  for (const origin of parsed) {
    if (typeof origin !== "string") browserConfigError();
    let url: URL;
    try {
      url = new URL(origin);
    } catch {
      browserConfigError();
    }
    if (url.protocol !== "https:" || !url.hostname || url.username || url.password || url.search || url.hash
      || url.pathname !== "/" || url.origin !== origin || origin.includes("*") || seen.has(origin)) browserConfigError();
    seen.add(origin);
    origins.push(origin);
  }
  if (origins.reduce((total, origin) => total + origin.length, 0) > 4096) browserConfigError();
  return Object.freeze(origins);
}

/**
 * Browser access is a separate, opt-in Matrix domain. It deliberately validates
 * IDs for clients that another provider will use too, so a later Drive enablement
 * cannot turn a credential mix-up into an accepted browser-domain token.
 */
export function matrixBrowserConfig(
  env: Record<string, string | undefined>,
  native: NativeMatrixClients,
): MatrixBrowserConfig | null {
  if (env.ATUM_MATRIX_DOMAIN_ENABLED !== "true") return null;

  const rawBrowserClientId = env.ATUM_MATRIX_BROWSER_CLIENT_ID;
  const origins = matrixBrowserOrigins(env.ATUM_MATRIX_BROWSER_ORIGINS);
  const browserIdIsEmpty = rawBrowserClientId === undefined || rawBrowserClientId === "";
  if (browserIdIsEmpty && origins.length === 0) return null;
  if (browserIdIsEmpty || origins.length === 0) browserConfigError();

  const browserClientId = clientId(rawBrowserClientId);
  const browserMatrixClientId = clientId(env.ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID);
  const driveCompanionClientId = clientId(env.ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID);
  const rawCombinedId = env.ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID;
  const browserCombinedClientId = rawCombinedId === undefined || rawCombinedId === ""
    ? undefined : clientId(rawCombinedId);
  if (browserCombinedClientId !== undefined && !/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(browserCombinedClientId)) {
    browserConfigError();
  }
  const roleAssignments: ReadonlyArray<readonly [string | undefined, FirstPartyClientKind | null]> = [
    [clientId(native.nativeClientId), "mac_domain"],
    [clientId(native.introspectionClientId), null],
    [clientId(native.operatorClientId), null],
    [browserClientId, "browser_domain"],
    [browserMatrixClientId, "browser_matrix"],
    [driveCompanionClientId, "drive_engine"],
    [browserCombinedClientId, "browser_combined"],
  ];
  if (roleAssignments.some(([id, kind]) => !isFirstPartyClientRoleMatch(id, kind))) browserConfigError();
  const allClientIds = roleAssignments.map(([id]) => id).filter((id): id is string => id !== undefined);
  if (new Set(allClientIds).size !== allClientIds.length) browserConfigError();

  return {
    clientId: browserClientId,
    origins,
    ...(browserCombinedClientId ? { combinedClientId: browserCombinedClientId } : {}),
  };
}

function baseHeaders(): Headers {
  return new Headers({
    "Cache-Control": "no-store",
    "Content-Type": "application/json",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
  });
}

function rejectedHeaders(): Headers {
  const headers = baseHeaders();
  headers.set("Vary", "Origin");
  return headers;
}

function allowedOrigin(request: Request, config: Pick<MatrixBrowserConfig, "origins">): string | null {
  const origin = request.headers.get("origin");
  return origin && config.origins.includes(origin) ? origin : null;
}

/** Headers for a non-preflight browser response. Missing and foreign origins get no CORS headers. */
export function matrixBrowserHeaders(request: Request, config: Pick<MatrixBrowserConfig, "origins">): Headers | null {
  const origin = allowedOrigin(request, config);
  if (!origin) return null;
  const headers = rejectedHeaders();
  headers.set("Access-Control-Allow-Origin", origin);
  return headers;
}

export function matrixBrowserPreflight(request: Request, config: MatrixBrowserConfig): Response {
  const origin = request.method === "OPTIONS" ? allowedOrigin(request, config) : null;
  if (!origin) return new Response('{"error":"matrix_403"}', { status: 403, headers: rejectedHeaders() });

  const headers = rejectedHeaders();
  headers.set("Access-Control-Allow-Origin", origin);
  headers.set("Access-Control-Allow-Methods", "GET, POST, DELETE");
  headers.set("Access-Control-Allow-Headers", "authorization, content-type");
  headers.set("Access-Control-Max-Age", "600");
  return new Response(null, { status: 204, headers });
}

export function matrixBrowserUnavailable(): Response {
  return new Response('{"error":"matrix_503"}', { status: 503, headers: rejectedHeaders() });
}

/** Browser owner actions share the native authority; execution is controller-only. */
export function matrixBrowserResourceAllowed(resource: unknown, method: string): boolean {
  // Friends cards and edits require the native human bearer boundary.
  if (typeof resource === "object" && resource !== null && (resource as {kind?: unknown}).kind === "audience") return false;
  return resource === "me" && method === "GET"
    || resource === "assistant" && method === "POST"
    || resource === "agents" && method === "GET"
    || resource === "wallet" && method === "GET"
    || resource === "wallet-history" && method === "GET"
    || ["cloud-status","cloud-disclosure"].includes(String(resource)) && method === "GET"
    || ["cloud-trial", "cloud-funding", "cloud-stop", "drive-account"].includes(String(resource)) && method === "POST"
    || resource === "cloud-enrollments" && ["GET", "POST"].includes(method)
    || !!resource && typeof resource === "object" && (resource as {kind?: unknown}).kind === "cloud-enrollment"
      && ((resource as {action?: unknown}).action === "revoke" && method === "DELETE"
        || (resource as {action?: unknown}).action === "handoff" && method === "POST");
}
