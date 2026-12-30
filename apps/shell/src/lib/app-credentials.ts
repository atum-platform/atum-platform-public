import { createHash, createHmac, timingSafeEqual } from "node:crypto";

export type AppCredentialDirection = "platform_to_app" | "app_to_platform";
export type CredentialSource = "directional" | "legacy";
export type LifecycleCredentialSource = "env_individual" | "env_bundle" | "ssm";
export type CredentialEnv = Record<string, string | undefined>;

export type LifecycleSsmReader = (parameterName: string) => Promise<string | null>;

export type LifecycleCredentialCache = {
  has(key: string): boolean;
  get(key: string): string | null | undefined;
  set(key: string, value: string | null): void;
  clear(): void;
  readonly size: number;
};

export type AwsCredentials = {
  accessKeyId: string;
  secretAccessKey: string;
  sessionToken?: string;
};

export type AwsSsmParameterReaderOptions = {
  region?: string | undefined;
  roleArn?: string | undefined;
  oidcToken?: string | undefined;
  roleSessionName?: string | undefined;
  accessKeyId?: string | undefined;
  secretAccessKey?: string | undefined;
  sessionToken?: string | undefined;
  fetchImpl?: typeof fetch | undefined;
  now?: (() => Date) | undefined;
  timeoutMilliseconds?: number | undefined;
};

export type ResolveOutboundAppLifecycleCredentialOptions = {
  appId: string;
  credentialId: string;
  expectedSecretHash: string;
  env?: CredentialEnv | undefined;
  ssmReader?: LifecycleSsmReader | undefined;
  ssmEnvironment?: string | undefined;
  credentialCache?: LifecycleCredentialCache | undefined;
  oidcToken?: string | undefined;
  ssmFetchImpl?: typeof fetch | undefined;
};

type DirectionalCredentialConfig = Record<string, Partial<Record<AppCredentialDirection, string[]>>>;
type LifecycleCredentialConfig = Record<string, string[]>;

const LIFECYCLE_CREDENTIAL_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;
const LIFECYCLE_SSM_ENV_RE = /^[a-z][a-z0-9-]{0,31}$/u;
const SHA256_HEX_RE = /^[0-9a-f]{64}$/u;
const AWS_REGION_RE = /^[a-z]{2}(?:-[a-z]+)+-\d+$/u;
const AWS_ROLE_ARN_RE = /^arn:aws[a-z-]*:iam::\d{12}:role\/[A-Za-z0-9+=,.@/_-]{1,512}$/u;
const AWS_SESSION_NAME_RE = /^[A-Za-z0-9+=,.@_-]{2,64}$/u;
const DEFAULT_AWS_SSM_REGION = "ap-southeast-1";
const DEFAULT_ROLE_SESSION_NAME = "atum-shell-app-lifecycle";

function digest(value: string) {
  return createHash("sha256").update(value).digest();
}

export function sha256Hex(value: string) {
  return digest(value).toString("hex");
}

function secretEquals(actual: string, expected: string) {
  return timingSafeEqual(digest(actual), digest(expected));
}

export function secretMatchesSha256Hex(candidate: string, expectedSha256Hex: string): boolean {
  if (!candidate || !SHA256_HEX_RE.test(expectedSha256Hex)) return false;
  return timingSafeEqual(digest(candidate), Buffer.from(expectedSha256Hex, "hex"));
}

export function isValidLifecycleCredentialId(credentialId: string): boolean {
  return LIFECYCLE_CREDENTIAL_UUID_RE.test(credentialId);
}

export function isValidLifecycleSsmEnvironment(environment: string): boolean {
  return LIFECYCLE_SSM_ENV_RE.test(environment);
}

/**
 * Strictly validates both environment and credential ID before constructing
 * the AWS SSM Parameter Store path `/atum/<environment>/app-lifecycle/<credential_id>`.
 */
export function buildLifecycleSsmParameterName(environment: string, credentialId: string): string {
  if (!isValidLifecycleSsmEnvironment(environment)) {
    throw new Error("lifecycle_ssm_invalid_environment");
  }
  if (!isValidLifecycleCredentialId(credentialId)) {
    throw new Error("lifecycle_ssm_invalid_credential_id");
  }
  return `/atum/${environment}/app-lifecycle/${credentialId.toLowerCase()}`;
}

/**
 * Per-invocation cache scoped to a single cron sweep or immediate-delivery run.
 * Callers must clear it in a `finally` block; nothing is cached across invocations.
 */
export function createLifecycleCredentialCache(): LifecycleCredentialCache {
  const entries = new Map<string, string | null>();
  return {
    has: (key) => entries.has(key),
    get: (key) => entries.get(key),
    set: (key, value) => {
      entries.set(key, value);
    },
    clear: () => {
      entries.clear();
    },
    get size() {
      return entries.size;
    },
  };
}

function isJsonObjectString(raw: string): boolean {
  try {
    const parsed: unknown = JSON.parse(raw);
    return Boolean(parsed && typeof parsed === "object" && !Array.isArray(parsed));
  } catch {
    return false;
  }
}

function hmacSha256(key: Buffer | string, value: string): Buffer {
  return createHmac("sha256", key).update(value).digest();
}

function signAwsV4Headers(input: {
  method: string;
  url: URL;
  body: string;
  region: string;
  service: "ssm";
  credentials: AwsCredentials;
  headers: Record<string, string>;
  now: Date;
}): Headers {
  const amzDate = input.now.toISOString().replace(/[:-]|\.\d{3}/gu, "");
  const date = amzDate.slice(0, 8);
  const bodyHash = sha256Hex(input.body);
  const headers: Record<string, string> = {
    host: input.url.host,
    "x-amz-content-sha256": bodyHash,
    "x-amz-date": amzDate,
    ...Object.fromEntries(Object.entries(input.headers).map(([k, v]) => [k.toLowerCase(), v])),
  };
  if (input.credentials.sessionToken) {
    headers["x-amz-security-token"] = input.credentials.sessionToken;
  }
  const signedHeaderNames = Object.keys(headers).sort();
  const canonicalHeaders = signedHeaderNames
    .map((name) => `${name}:${headers[name]!.trim().replace(/\s+/gu, " ")}\n`)
    .join("");
  // GetParameter always POSTs to the service root with an empty query.
  const canonicalRequest = [
    input.method,
    "/",
    "",
    canonicalHeaders,
    signedHeaderNames.join(";"),
    bodyHash,
  ].join("\n");
  const scope = `${date}/${input.region}/${input.service}/aws4_request`;
  const stringToSign = ["AWS4-HMAC-SHA256", amzDate, scope, sha256Hex(canonicalRequest)].join("\n");
  const signingKey = hmacSha256(
    hmacSha256(
      hmacSha256(hmacSha256(`AWS4${input.credentials.secretAccessKey}`, date), input.region),
      input.service,
    ),
    "aws4_request",
  );
  headers.authorization = `AWS4-HMAC-SHA256 Credential=${input.credentials.accessKeyId}/${scope},SignedHeaders=${signedHeaderNames.join(";")},Signature=${createHmac("sha256", signingKey).update(stringToSign).digest("hex")}`;
  const output = new Headers();
  for (const [key, value] of Object.entries(headers)) {
    if (key !== "host") output.set(key, value);
  }
  return output;
}

function xmlUnescape(value: string): string {
  return value.replace(/&#(x[0-9a-f]+|\d+);|&(amp|lt|gt|quot|apos);/giu, (_all, numeric, named) => {
    if (numeric) {
      const text = String(numeric);
      return String.fromCodePoint(text.toLowerCase().startsWith("x")
        ? Number.parseInt(text.slice(1), 16)
        : Number(text));
    }
    return ({ amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" } as Record<string, string>)[String(named)] ?? "";
  });
}

function xmlTag(xml: string, name: string): string | undefined {
  return new RegExp(`<${name}>([\\s\\S]*?)<\\/${name}>`, "u").exec(xml)?.[1];
}

async function assumeRoleWithWebIdentity(input: {
  region: string;
  roleArn: string;
  oidcToken: string;
  roleSessionName: string;
  fetchImpl: typeof fetch;
  timeoutMilliseconds: number;
}): Promise<AwsCredentials> {
  const url = new URL(`https://sts.${input.region}.amazonaws.com/`);
  const body = new URLSearchParams([
    ["Action", "AssumeRoleWithWebIdentity"],
    ["DurationSeconds", "900"],
    ["RoleArn", input.roleArn],
    ["RoleSessionName", input.roleSessionName],
    ["Version", "2011-06-15"],
    ["WebIdentityToken", input.oidcToken],
  ]).toString();
  const response = await input.fetchImpl(url, {
    method: "POST",
    headers: {
      "content-type": "application/x-www-form-urlencoded; charset=utf-8",
      accept: "application/xml",
    },
    body,
    cache: "no-store",
    redirect: "error",
    signal: AbortSignal.timeout(input.timeoutMilliseconds),
  });
  if (!response.ok) {
    throw new Error("lifecycle_ssm_sts_failed");
  }
  const result = xmlTag(await response.text(), "AssumeRoleWithWebIdentityResult");
  const xml = result && xmlTag(result, "Credentials");
  if (!xml) throw new Error("lifecycle_ssm_sts_invalid");
  const accessKeyId = xmlTag(xml, "AccessKeyId");
  const secretAccessKey = xmlTag(xml, "SecretAccessKey");
  const sessionToken = xmlTag(xml, "SessionToken");
  if (!accessKeyId || !secretAccessKey || !sessionToken) {
    throw new Error("lifecycle_ssm_sts_invalid");
  }
  return {
    accessKeyId: xmlUnescape(accessKeyId),
    secretAccessKey: xmlUnescape(secretAccessKey),
    sessionToken: xmlUnescape(sessionToken),
  };
}

/**
 * Creates a zero-dependency AWS SSM Parameter Store (`GetParameter`, `WithDecryption: true`)
 * reader using Vercel OIDC federation (`STS AssumeRoleWithWebIdentity`) with static IAM
 * credential fallback. Any assumed STS session is scoped strictly to this reader instance
 * (one invocation) and never persisted globally.
 */
export function createAwsSsmParameterReader(options: AwsSsmParameterReaderOptions): LifecycleSsmReader {
  const region = (options.region ?? DEFAULT_AWS_SSM_REGION).trim();
  if (!AWS_REGION_RE.test(region)) {
    throw new Error("lifecycle_ssm_invalid_region");
  }
  const roleArn = options.roleArn?.trim() || undefined;
  if (roleArn !== undefined && !AWS_ROLE_ARN_RE.test(roleArn)) {
    throw new Error("lifecycle_ssm_invalid_role_arn");
  }
  const oidcToken = options.oidcToken?.trim() || undefined;
  const roleSessionName = (options.roleSessionName ?? DEFAULT_ROLE_SESSION_NAME).trim();
  if (!AWS_SESSION_NAME_RE.test(roleSessionName)) {
    throw new Error("lifecycle_ssm_invalid_session_name");
  }
  const staticAccessKeyId = options.accessKeyId?.trim() || undefined;
  const staticSecretAccessKey = options.secretAccessKey?.trim() || undefined;
  const staticSessionToken = options.sessionToken?.trim() || undefined;
  const fetchImpl = options.fetchImpl ?? fetch;
  const now = options.now ?? (() => new Date());
  const timeoutMilliseconds = options.timeoutMilliseconds ?? 5_000;

  let invocationCredentials: Promise<AwsCredentials> | null = null;

  async function resolveAwsCredentials(): Promise<AwsCredentials> {
    if (roleArn && oidcToken) {
      if (!invocationCredentials) {
        invocationCredentials = assumeRoleWithWebIdentity({
          region,
          roleArn,
          oidcToken,
          roleSessionName,
          fetchImpl,
          timeoutMilliseconds,
        }).catch((error) => {
          invocationCredentials = null;
          throw error;
        });
      }
      return invocationCredentials;
    }
    if (staticAccessKeyId && staticSecretAccessKey) {
      return {
        accessKeyId: staticAccessKeyId,
        secretAccessKey: staticSecretAccessKey,
        ...(staticSessionToken ? { sessionToken: staticSessionToken } : {}),
      };
    }
    throw new Error("lifecycle_ssm_credentials_unavailable");
  }

  return async (parameterName: string): Promise<string | null> => {
    if (!/^\/atum\/[a-z][a-z0-9-]{0,31}\/app-lifecycle\/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u.test(parameterName)) {
      throw new Error("lifecycle_ssm_invalid_parameter_name");
    }
    const credentials = await resolveAwsCredentials();
    const url = new URL(`https://ssm.${region}.amazonaws.com/`);
    const body = JSON.stringify({ Name: parameterName, WithDecryption: true });
    const headers = signAwsV4Headers({
      method: "POST",
      url,
      body,
      region,
      service: "ssm",
      credentials,
      headers: {
        "content-type": "application/x-amz-json-1.1",
        "x-amz-target": "AmazonSSM.GetParameter",
      },
      now: now(),
    });
    const response = await fetchImpl(url, {
      method: "POST",
      headers,
      body,
      cache: "no-store",
      redirect: "error",
      signal: AbortSignal.timeout(timeoutMilliseconds),
    });
    const text = await response.text();
    if (!response.ok) {
      let parsedError: Record<string, unknown> | null = null;
      try {
        const raw: unknown = JSON.parse(text);
        if (raw && typeof raw === "object" && !Array.isArray(raw)) {
          parsedError = raw as Record<string, unknown>;
        }
      } catch {
        // Ignore non-JSON error bodies.
      }
      const errorType = typeof parsedError?.__type === "string"
        ? parsedError.__type.split("#").at(-1)
        : undefined;
      if (response.status === 400 && errorType === "ParameterNotFound") {
        return null;
      }
      throw new Error("lifecycle_ssm_request_failed");
    }
    let parsed: Record<string, unknown> | null = null;
    try {
      const raw: unknown = JSON.parse(text);
      if (raw && typeof raw === "object" && !Array.isArray(raw)) {
        parsed = raw as Record<string, unknown>;
      }
    } catch {
      throw new Error("lifecycle_ssm_invalid_response");
    }
    const parameter = parsed?.Parameter;
    if (!parameter || typeof parameter !== "object" || Array.isArray(parameter)) {
      throw new Error("lifecycle_ssm_invalid_response");
    }
    const record = parameter as Record<string, unknown>;
    if (record.Type !== "SecureString") {
      throw new Error("lifecycle_ssm_not_secure_string");
    }
    if (record.Name !== parameterName || typeof record.Value !== "string") {
      throw new Error("lifecycle_ssm_invalid_response");
    }
    return record.Value || null;
  };
}

export function createAwsSsmParameterReaderFromEnv(
  env: CredentialEnv = process.env,
  overrides: {
    oidcToken?: string | undefined;
    fetchImpl?: typeof fetch | undefined;
    now?: (() => Date) | undefined;
  } = {},
): LifecycleSsmReader | null {
  const region = (env.ATUM_LIFECYCLE_SSM_REGION ?? env.AWS_REGION ?? env.AWS_DEFAULT_REGION ?? DEFAULT_AWS_SSM_REGION).trim();
  const roleArn = (env.ATUM_LIFECYCLE_SSM_ROLE_ARN ?? env.AWS_ROLE_ARN)?.trim() || undefined;
  const oidcToken = (overrides.oidcToken ?? env.VERCEL_OIDC_TOKEN)?.trim() || undefined;
  // Select a complete key pair from one source. An ambient session token
  // cannot be combined with the dedicated fallback user's static key.
  const dedicated = env.ATUM_LIFECYCLE_SSM_ACCESS_KEY_ID !== undefined
    || env.ATUM_LIFECYCLE_SSM_SECRET_ACCESS_KEY !== undefined
    || env.ATUM_LIFECYCLE_SSM_SESSION_TOKEN !== undefined;
  const accessKeyId = (dedicated ? env.ATUM_LIFECYCLE_SSM_ACCESS_KEY_ID : env.AWS_ACCESS_KEY_ID)?.trim();
  const secretAccessKey = (dedicated ? env.ATUM_LIFECYCLE_SSM_SECRET_ACCESS_KEY : env.AWS_SECRET_ACCESS_KEY)?.trim();
  const sessionToken = (dedicated ? env.ATUM_LIFECYCLE_SSM_SESSION_TOKEN : env.AWS_SESSION_TOKEN)?.trim();

  const hasOidc = Boolean(roleArn && oidcToken);
  const hasStatic = Boolean(accessKeyId && secretAccessKey);
  if (!hasOidc && !hasStatic) {
    return null;
  }
  return createAwsSsmParameterReader({
    region,
    roleArn,
    oidcToken,
    roleSessionName: env.ATUM_LIFECYCLE_SSM_ROLE_SESSION_NAME?.trim() || DEFAULT_ROLE_SESSION_NAME,
    accessKeyId,
    secretAccessKey,
    sessionToken,
    fetchImpl: overrides.fetchImpl,
    now: overrides.now,
  });
}

/** Create once per sweep. A bad AWS configuration must leave legacy env delivery available. */
export function createLifecycleDeliveryCredentials(oidcToken?: string) {
  const credentialCache = createLifecycleCredentialCache();
  let ssmReader: LifecycleSsmReader | undefined;
  if (process.env.ATUM_LIFECYCLE_SSM_ENV) {
    try {
      ssmReader = createAwsSsmParameterReaderFromEnv(process.env, { oidcToken }) ?? undefined;
    } catch {
      // Resolution handles an unavailable reader as a non-consuming retry.
    }
  }
  return { credentialCache, ssmReader, oidcToken };
}

function parseJsonObject(raw: string | undefined): Record<string, unknown> {
  if (!raw) return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? parsed as Record<string, unknown>
      : {};
  } catch {
    return {};
  }
}

function parseDirectionalConfig(raw: string | undefined): DirectionalCredentialConfig {
  const parsed = parseJsonObject(raw);
  const result: DirectionalCredentialConfig = {};
  for (const [rawAppId, value] of Object.entries(parsed)) {
    const appId = rawAppId.trim().toLowerCase();
    if (!appId || !value || typeof value !== "object" || Array.isArray(value)) continue;
    const directions = value as Record<string, unknown>;
    const entry: Partial<Record<AppCredentialDirection, string[]>> = {};
    for (const direction of ["platform_to_app", "app_to_platform"] as const) {
      const tokens = directions[direction];
      if (!Array.isArray(tokens)) continue;
      const normalized = tokens
        .filter((token): token is string => typeof token === "string")
        .map((token) => token.trim())
        .filter(Boolean);
      if (normalized.length > 0) entry[direction] = [...new Set(normalized)];
    }
    if (Object.keys(entry).length > 0) result[appId] = entry;
  }
  return result;
}

function parseLifecycleConfig(raw: string | undefined): LifecycleCredentialConfig {
  const parsed = parseJsonObject(raw);
  const result: LifecycleCredentialConfig = {};
  for (const [rawAppId, value] of Object.entries(parsed)) {
    const appId = rawAppId.trim().toLowerCase();
    if (!appId || !Array.isArray(value)) continue;
    const tokens = value
      .filter((token): token is string => typeof token === "string")
      .map((token) => token.trim())
      .filter(Boolean);
    if (tokens.length > 0) result[appId] = [...new Set(tokens)];
  }
  return result;
}

function parseLegacyInbound(raw: string | undefined) {
  const parsed = parseJsonObject(raw);
  return Object.fromEntries(Object.entries(parsed).flatMap(([rawAppId, token]) => {
    const appId = rawAppId.trim().toLowerCase();
    return appId && typeof token === "string" && token.trim() ? [[appId, token.trim()]] : [];
  }));
}

function identifyUniqueToken(token: string, candidates: Array<{ appId: string; token: string }>) {
  const matches = candidates.filter((candidate) => secretEquals(token, candidate.token));
  return matches.length === 1 ? matches[0]!.appId : null;
}

/**
 * Returns the first per-app directional credential as the active outbound
 * secret. Later entries remain accepted by the app during a rotation overlap.
 * A shared fallback is deliberately not accepted: one app's credential must
 * never authorize requests to another app.
 */
export function outboundAppCredential(appId: string, env: CredentialEnv = process.env): {
  token: string;
  source: "directional";
} | null {
  const token = outboundAppCredentials(appId, env)[0];
  return token ? { token, source: "directional" } : null;
}

/**
 * An app may have its own invoke secret, `ATUM_APP_INVOKE_CREDENTIAL_<SLUG>`, so onboarding
 * another app never needs a read-modify-write of the non-readable shared bundle. When present it
 * is authoritative for that app (an empty value means none); otherwise the bundle is used.
 */
function individualInvokeCredential(normalizedAppId: string, env: CredentialEnv): string | undefined {
  if (!/^[a-z][a-z0-9_-]{0,63}$/u.test(normalizedAppId)) return undefined;
  return env[`ATUM_APP_INVOKE_CREDENTIAL_${normalizedAppId.replaceAll("-", "_").toUpperCase()}`]?.trim();
}

/** Returns every directional outbound token, newest first, for rotation overlap. */
export function outboundAppCredentials(appId: string, env: CredentialEnv = process.env): string[] {
  const normalizedAppId = appId.trim().toLowerCase();
  const individual = individualInvokeCredential(normalizedAppId, env);
  if (individual !== undefined) return individual ? [individual] : [];
  return parseDirectionalConfig(env.ATUM_APP_SERVICE_CREDENTIALS)[normalizedAppId]
    ?.platform_to_app ?? [];
}

/**
 * Lifecycle delivery has its own deploy-time secret inventory so adding or
 * rotating a delivery bearer never replaces the app's turn/invoke bearer.
 * An explicitly present but malformed lifecycle inventory fails closed. The
 * fallback preserves deployments provisioned before the dedicated variable.
 * A database credential may instead have its own secret-manager entry, so an
 * unreadable bundle never has to be replaced to onboard another app.
 * Missing entries and nonstandard credential IDs preserve the bundle lookup.
 */
export function outboundAppLifecycleCredentials(
  appId: string,
  env: CredentialEnv = process.env,
  credentialId?: string,
): string[] {
  if (credentialId !== undefined && isValidLifecycleCredentialId(credentialId)) {
    const individual = env[`ATUM_LIFECYCLE_CREDENTIAL_${credentialId.replaceAll("-", "_").toUpperCase()}`]?.trim();
    if (individual !== undefined) return individual ? [individual] : [];
  }
  const normalizedAppId = appId.trim().toLowerCase();
  if (env.ATUM_APP_LIFECYCLE_CREDENTIALS !== undefined) {
    return parseLifecycleConfig(env.ATUM_APP_LIFECYCLE_CREDENTIALS)[normalizedAppId] ?? [];
  }
  return outboundAppCredentials(normalizedAppId, env);
}

/**
 * Resolves the outbound lifecycle bearer matching `expectedSecretHash` in strict source order:
 *   1. `ATUM_LIFECYCLE_CREDENTIAL_<ID>` (authoritative per credential ID; fails closed if set & mismatched)
 *   2. `ATUM_APP_LIFECYCLE_CREDENTIALS` and shared bundle (fails closed if explicitly malformed JSON)
 *   3. AWS SSM Parameter Store `SecureString` `/atum/<environment>/app-lifecycle/<credential_id>`
 *
 * Every candidate is verified in constant time against `expectedSecretHash` before use.
 * Caching is strictly limited to the caller-supplied per-invocation `credentialCache`.
 */
export async function resolveOutboundAppLifecycleCredential(
  options: ResolveOutboundAppLifecycleCredentialOptions,
): Promise<{ token: string; source: LifecycleCredentialSource } | null> {
  const { appId, credentialId, expectedSecretHash } = options;
  if (!SHA256_HEX_RE.test(expectedSecretHash)) return null;

  const env = options.env ?? process.env;

  // Source 1: individual per-credential env variable (authoritative when defined).
  if (isValidLifecycleCredentialId(credentialId)) {
    const individualKey = `ATUM_LIFECYCLE_CREDENTIAL_${credentialId.replaceAll("-", "_").toUpperCase()}`;
    if (env[individualKey] !== undefined) {
      const individual = env[individualKey]!.trim();
      return individual && secretMatchesSha256Hex(individual, expectedSecretHash)
        ? { token: individual, source: "env_individual" }
        : null;
    }
  }

  // Source 2: ATUM_APP_LIFECYCLE_CREDENTIALS or pre-dedicated directional bundle.
  if (env.ATUM_APP_LIFECYCLE_CREDENTIALS !== undefined && !isJsonObjectString(env.ATUM_APP_LIFECYCLE_CREDENTIALS)) {
    return null;
  }
  const envBundleCandidates = outboundAppLifecycleCredentials(appId, env);
  const envBundleMatch = envBundleCandidates.find((candidate) =>
    secretMatchesSha256Hex(candidate, expectedSecretHash),
  );
  if (envBundleMatch) {
    return { token: envBundleMatch, source: "env_bundle" };
  }

  // Source 3: AWS SSM Parameter Store `/atum/<environment>/app-lifecycle/<credential_id>`.
  const rawEnvironment = options.ssmEnvironment !== undefined
    ? options.ssmEnvironment
    : env.ATUM_LIFECYCLE_SSM_ENV;
  let environment: string;
  if (rawEnvironment === undefined) {
    if (!options.ssmReader) return null;
    environment = "prod";
  } else {
    if (!isValidLifecycleSsmEnvironment(rawEnvironment)) return null;
    environment = rawEnvironment;
  }

  if (!isValidLifecycleCredentialId(credentialId)) {
    return null;
  }

  let parameterName: string;
  try {
    parameterName = buildLifecycleSsmParameterName(environment, credentialId);
  } catch {
    return null;
  }

  const cache = options.credentialCache;
  if (cache?.has(parameterName)) {
    const cached = cache.get(parameterName);
    return cached && secretMatchesSha256Hex(cached, expectedSecretHash)
      ? { token: cached, source: "ssm" }
      : null;
  }

  let reader: LifecycleSsmReader | null;
  try {
    reader = options.ssmReader ?? createAwsSsmParameterReaderFromEnv(env, {
      oidcToken: options.oidcToken,
      fetchImpl: options.ssmFetchImpl,
    });
  } catch {
    return null;
  }
  if (!reader) return null;

  let rawValue: string | null;
  try {
    rawValue = await reader(parameterName);
  } catch {
    return null;
  }

  if (!rawValue || !secretMatchesSha256Hex(rawValue, expectedSecretHash)) return null;
  cache?.set(parameterName, rawValue);
  return { token: rawValue, source: "ssm" };
}

/**
 * Resolves app identity from the credential itself. Duplicate secrets fail
 * closed, so a request body can never choose which app a bearer represents.
 */
export function identifyInboundAppCredential(
  token: string,
  env: CredentialEnv = process.env,
  requiredScope = "messages.write",
): { appId: string; source: CredentialSource } | null {
  // Deploy-time A3 credentials exist only for the v0 specialist-message path.
  // Any broader scope must use the hash-only database inventory, where scopes
  // are explicit per credential.
  if (!token || requiredScope !== "messages.write") return null;
  const directional = parseDirectionalConfig(env.ATUM_APP_SERVICE_CREDENTIALS);
  const directionalAppId = identifyUniqueToken(token, Object.entries(directional).flatMap(([appId, entry]) =>
    (entry.app_to_platform ?? []).map((candidate) => ({ appId, token: candidate })),
  ));
  if (directionalAppId) return { appId: directionalAppId, source: "directional" };

  const legacy = parseLegacyInbound(env.ATUM_SPECIALIST_TOKENS);
  const legacyAppId = identifyUniqueToken(token, Object.entries(legacy).map(([appId, candidate]) => ({ appId, token: candidate })));
  return legacyAppId ? { appId: legacyAppId, source: "legacy" } : null;
}
