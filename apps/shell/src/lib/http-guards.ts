/** Case-insensitive 8-4-4-4-12 UUID regex. */
export const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu;
/** Lowercase-only 8-4-4-4-12 UUID regex. */
export const UUID_LOWER_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
/** Case-insensitive RFC 4122 v1–v5 UUID regex. */
export const UUID_V15_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;
/** Lowercase RFC 4122 v1–v5 UUID regex. */
export const UUID_V15_LOWER_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;
/** Case-insensitive RFC 9562 v1–v8 UUID regex. */
export const UUID_V18_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

export const isUuid = (value: unknown): value is string =>
  typeof value === "string" && UUID_RE.test(value);

export const isLowerUuid = (value: unknown): value is string =>
  typeof value === "string" && UUID_LOWER_RE.test(value);

export const NO_STORE_HEADERS = {
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
} as const;

export const NO_STORE_REFERRER_HEADERS = {
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
} as const;

export const NO_STORE_JSON_HEADERS = {
  "Cache-Control": "no-store",
  "Content-Type": "application/json",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
} as const;

export const NO_STORE_CONTENT_JSON_HEADERS = {
  "Cache-Control": "no-store",
  "Content-Type": "application/json",
} as const;

export const NO_STORE_MAX_AGE_HEADERS = {
  "cache-control": "no-store, max-age=0",
} as const;

export const PRIVATE_NO_STORE_HEADERS = {
  "cache-control": "private, no-store",
  "referrer-policy": "no-referrer",
  "x-content-type-options": "nosniff",
} as const;

export const REFUSED_DOMAIN_HEADERS = [
  "cookie",
  "origin",
  "x-atum-principal",
  "x-atum-controller",
  "x-atum-runtime-credential",
  "x-atum-executor",
] as const;

export const REFUSED_BOUNDARY_HEADERS = [
  "cookie",
  "origin",
  "x-atum-principal",
] as const;

export function findForbiddenHeader(
  headers: Headers,
  forbidden: readonly string[] = REFUSED_DOMAIN_HEADERS,
): string | null {
  for (const name of forbidden) {
    if (headers.has(name)) return name;
  }
  return null;
}

export function assertNoForbiddenHeaders(
  headers: Headers,
  onForbidden: (header: string) => never,
  forbidden: readonly string[] = REFUSED_DOMAIN_HEADERS,
): void {
  const found = findForbiddenHeader(headers, forbidden);
  if (found !== null) onForbidden(found);
}

export function isPlainObject(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export function asPlainObject(value: unknown): Record<string, unknown> | null {
  return isPlainObject(value) ? value : null;
}

export interface IntrospectedAccessToken extends Record<string, unknown> {
  active: true;
  token_type: "access_token";
  client_id: string;
  sub: string;
  exp: number;
  nbf: number;
  iss?: string;
}

export function validIntrospectedAccessToken(
  raw: unknown,
  issuer: string,
  nowSec: number,
): IntrospectedAccessToken | null {
  if (!isPlainObject(raw)) return null;
  if (
    raw.active !== true
    || raw.token_type !== "access_token"
    || typeof raw.client_id !== "string"
    || typeof raw.sub !== "string"
    || !raw.sub
    || raw.sub.length > 1024
    || typeof raw.exp !== "number"
    || !Number.isFinite(raw.exp)
    || raw.exp <= nowSec
    || typeof raw.nbf !== "number"
    || !Number.isFinite(raw.nbf)
    || raw.nbf > nowSec + 5
    || (raw.iss !== undefined && raw.iss !== issuer)
  ) {
    return null;
  }
  return raw as IntrospectedAccessToken;
}

export function exactKeys(
  value: Record<string, unknown>,
  required: readonly string[],
  optional: readonly string[] = [],
): boolean {
  for (const key of required) {
    if (!Object.hasOwn(value, key)) return false;
  }
  const allowed = optional.length === 0 ? required : [...required, ...optional];
  for (const key of Object.keys(value)) {
    if (!allowed.includes(key)) return false;
  }
  return true;
}

export function onlyAllowedKeys(
  value: Record<string, unknown>,
  allowed: readonly string[],
): boolean {
  for (const key of Object.keys(value)) {
    if (!allowed.includes(key)) return false;
  }
  return true;
}

export function bearerToken(request: Request, maxLength = 16_384): string | null {
  const token = /^Bearer ([^\s]+)$/u.exec(request.headers.get("authorization") ?? "")?.[1];
  return token && token.length <= maxLength ? token : null;
}

export function hasJsonContentType(request: Request): boolean {
  return (request.headers.get("content-type") ?? "").split(";", 1)[0]?.trim().toLowerCase() === "application/json";
}

export interface MatrixTransportClientConfig {
  nativeClientId: string;
  iosDomainClientId?: string;
  iosCombinedClientId?: string;
  macCombinedClientId?: string;
}

export function resolveMatrixTransport(
  config: MatrixTransportClientConfig,
  clientId: string,
): "desktop" | "ios" | null {
  if (
    (config.iosDomainClientId && clientId === config.iosDomainClientId)
    || (config.iosCombinedClientId && clientId === config.iosCombinedClientId)
  ) {
    return "ios";
  }
  if (
    clientId === config.nativeClientId
    || (config.macCombinedClientId && clientId === config.macCombinedClientId)
  ) {
    return "desktop";
  }
  return null;
}

export function noStoreJson(
  body: unknown,
  status = 200,
  headers: Record<string, string> = NO_STORE_HEADERS,
): Response {
  return Response.json(body, { status, headers });
}

// Only a lookup failure for this exact wrapper permits replay via the legacy RPCs.
// Adapters retain the confirmed wrapper name when redacting the database message.
export function isMissingPgWrapperRpcError(rpcName: string, error: unknown): boolean {
  if (!error || typeof error !== "object") return false;
  const { code, message } = error as { code?: unknown; message?: unknown };
  if (typeof message !== "string") return false;
  if (code === "PGRST202") {
    const prefix = `Could not find the function atum.${rpcName}`;
    return message === prefix || message.startsWith(prefix + "(") || message.startsWith(prefix + " ");
  }
  return code === "42883" && (
    message.startsWith(`function atum.${rpcName}(`) || message.startsWith(`function ${rpcName}(`)
  );
}

export function isMissingAdmittedRpcError(rpcName: string, error: unknown): boolean {
  if (!error || typeof error !== "object") return false;
  const { code, missingRpc } = error as { code?: unknown; missingRpc?: unknown };
  if (missingRpc !== undefined) return missingRpc === rpcName && (code === "PGRST202" || code === "42883");
  return isMissingPgWrapperRpcError(rpcName, error);
}
