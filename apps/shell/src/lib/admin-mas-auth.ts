import "server-only";

import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import * as oidc from "openid-client";
import { adminPrincipalIds } from "./admin";
import { decodeBindingKey, UUID_PATTERN } from "./claims";
import {
  matrixAuthorityConfig,
  type MatrixAuthorityConfig,
} from "./matrix-authority";
import { sharedMasAuthority } from "./shared-mas-authority";
import { DEFAULT_MAS_TIMINGS, masOperation, masTransport } from "./mas-transport";
import { createServiceRoleClient } from "./supabase/service";

export const ADMIN_CALLBACK_URL = "https://account.atumplatform.com/admin/auth/callback";
export const ADMIN_SESSION_COOKIE = "atum_admin_session";
export const ADMIN_OIDC_COOKIE = "atum_admin_oidc";
export const ADMIN_SESSION_MAX_AGE_SECONDS = 15 * 60;
export const ADMIN_OIDC_MAX_AGE_SECONDS = 10 * 60;

const OIDC_VALUE = /^[A-Za-z0-9_-]{32,256}$/u;
const MAS_SUBJECT = /^[0-9A-Za-z]{1,64}$/u;
const SESSION_AAD = Buffer.from("atum.admin-session/1", "utf8");
const OIDC_AAD = Buffer.from("atum.admin-oidc/1", "utf8");

export interface AdminMasConfiguration {
  readonly issuer: string;
  readonly clientId: string;
  readonly callbackUrl: string;
  readonly envelopeKey: Buffer;
  readonly matrix: MatrixAuthorityConfig;
}

export interface AdminPrincipalRecord {
  readonly issuer: string;
  readonly subject: string;
  readonly principal: string;
  readonly kind: string;
  readonly state: string;
}

export interface AdminActor {
  readonly kind: "mas";
  readonly issuer: string;
  readonly subject: string;
  readonly principal: string;
}

export interface AdminIdentityAdmission {
  readonly issuer: string;
  readonly allowlist: ReadonlySet<string> | null;
  readonly lookup: (issuer: string, subject: string) => Promise<AdminPrincipalRecord | null>;
  readonly userStatus: (binding: { issuer: string; masUser: string }) => Promise<"active" | "locked" | "deactivated">;
}

interface AdminOidcTransaction {
  readonly state: string;
  readonly nonce: string;
  readonly verifier: string;
  readonly issuedAt: number;
  readonly switchAccount: boolean;
}

interface AdminSessionEnvelope extends AdminActor {
  readonly issuedAt: number;
  readonly expiresAt: number;
}

interface AdminOidcTokens {
  claims(): { sub?: unknown; iss?: unknown } | undefined;
}

export interface AdminOidcClient {
  randomState(): string;
  randomNonce(): string;
  randomPKCECodeVerifier(): string;
  calculatePKCECodeChallenge(verifier: string): Promise<string>;
  configuration(config: AdminMasConfiguration): Promise<oidc.Configuration>;
  buildAuthorizationUrl(configuration: oidc.Configuration, parameters: Record<string, string>): URL;
  authorizationCodeGrant(
    configuration: oidc.Configuration,
    currentUrl: URL,
    checks: { expectedState: string; expectedNonce: string; pkceCodeVerifier: string; idTokenExpected: true },
  ): Promise<AdminOidcTokens>;
}

function cleanClientId(value: string | undefined): value is string {
  return !!value && value.length <= 1024 && value.trim() === value && !/[\r\n\0]/u.test(value);
}

/**
 * The admin client deliberately shares the pinned MAS issuer and transport
 * configuration with the Matrix authority, but is a distinct public client.
 */
export function adminMasConfiguration(
  env: Record<string, string | undefined> = process.env,
): AdminMasConfiguration | null {
  const clientId = env.ATUM_ADMIN_OAUTH_CLIENT_ID;
  const envelopeKey = decodeBindingKey(env.ATUM_CLAIM_BINDING_KEY);
  if (!cleanClientId(clientId) || !envelopeKey) return null;
  let matrix: MatrixAuthorityConfig | null;
  try { matrix = matrixAuthorityConfig(env); } catch { return null; }
  if (!matrix) return null;

  const configuredIds = [
    matrix.nativeClientId,
    matrix.introspectionClientId,
    matrix.operatorClientId,
    matrix.browser?.clientId,
    matrix.iosDomainClientId,
    env.ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID,
    env.ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID,
    env.ATUM_MATRIX_IOS_MATRIX_CLIENT_ID,
  ].filter((value): value is string => value !== undefined && value !== "");
  if (configuredIds.includes(clientId)) return null;
  return { issuer: matrix.issuer, clientId, callbackUrl: ADMIN_CALLBACK_URL, envelopeKey, matrix };
}

function seal(value: unknown, key: Buffer, aad: Buffer): string {
  const nonce = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(aad);
  const encrypted = Buffer.concat([cipher.update(JSON.stringify(value), "utf8"), cipher.final()]);
  return Buffer.concat([nonce, cipher.getAuthTag(), encrypted]).toString("base64url");
}

function open(sealed: string | undefined, key: Buffer, aad: Buffer): unknown {
  if (!sealed || sealed.length > 4096 || !/^[A-Za-z0-9_-]+$/u.test(sealed)) return null;
  try {
    const raw = Buffer.from(sealed, "base64url");
    if (raw.length <= 28 || raw.toString("base64url") !== sealed) return null;
    const decipher = createDecipheriv("aes-256-gcm", key, raw.subarray(0, 12));
    decipher.setAuthTag(raw.subarray(12, 28));
    decipher.setAAD(aad);
    return JSON.parse(Buffer.concat([decipher.update(raw.subarray(28)), decipher.final()]).toString("utf8"));
  } catch {
    return null;
  }
}

function exactRecord(value: unknown, fields: readonly string[]): value is Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const keys = Object.keys(value);
  return keys.length === fields.length && keys.every((key) => fields.includes(key));
}

export function sealAdminOidcTransaction(
  transaction: AdminOidcTransaction,
  config: Pick<AdminMasConfiguration, "envelopeKey">,
) {
  return seal(transaction, config.envelopeKey, OIDC_AAD);
}

export function openAdminOidcTransaction(
  sealed: string | undefined,
  config: Pick<AdminMasConfiguration, "envelopeKey">,
  now = Date.now(),
): AdminOidcTransaction | null {
  const value = open(sealed, config.envelopeKey, OIDC_AAD);
  if (!exactRecord(value, ["state", "nonce", "verifier", "issuedAt", "switchAccount"])) return null;
  if (typeof value.state !== "string" || !OIDC_VALUE.test(value.state)
    || typeof value.nonce !== "string" || !OIDC_VALUE.test(value.nonce)
    || typeof value.verifier !== "string" || !OIDC_VALUE.test(value.verifier)
    || typeof value.issuedAt !== "number" || !Number.isFinite(value.issuedAt)
    || value.issuedAt > now + 60_000 || now - value.issuedAt > ADMIN_OIDC_MAX_AGE_SECONDS * 1000
    || typeof value.switchAccount !== "boolean") return null;
  return value as unknown as AdminOidcTransaction;
}

export function sealAdminSession(
  actor: AdminActor,
  config: Pick<AdminMasConfiguration, "envelopeKey">,
  now = Date.now(),
) {
  return seal({ ...actor, issuedAt: now, expiresAt: now + ADMIN_SESSION_MAX_AGE_SECONDS * 1000 },
    config.envelopeKey, SESSION_AAD);
}

export function openAdminSession(
  sealed: string | undefined,
  config: Pick<AdminMasConfiguration, "envelopeKey" | "issuer">,
  now = Date.now(),
): AdminSessionEnvelope | null {
  const value = open(sealed, config.envelopeKey, SESSION_AAD);
  if (!exactRecord(value, ["kind", "issuer", "subject", "principal", "issuedAt", "expiresAt"])) return null;
  if (value.kind !== "mas" || value.issuer !== config.issuer
    || typeof value.subject !== "string" || !MAS_SUBJECT.test(value.subject)
    || typeof value.principal !== "string" || !UUID_PATTERN.test(value.principal)
    || typeof value.issuedAt !== "number" || !Number.isFinite(value.issuedAt)
    || typeof value.expiresAt !== "number" || !Number.isFinite(value.expiresAt)
    || value.issuedAt > now + 60_000 || value.expiresAt <= now
    || value.expiresAt > value.issuedAt + ADMIN_SESSION_MAX_AGE_SECONDS * 1000) return null;
  return value as unknown as AdminSessionEnvelope;
}

/** Lookup only: two SELECTs, no resolver RPC and no principal creation path. */
export async function lookupCanonicalAdminPrincipal(
  service: SupabaseClient,
  issuer: string,
  subject: string,
): Promise<AdminPrincipalRecord | null> {
  try {
    const atum = service.schema("atum");
    const identity = await atum.from("principal_identities").select("principal")
      .eq("issuer", issuer).eq("subject", subject).maybeSingle();
    const principalId = identity.data?.principal;
    if (identity.error || typeof principalId !== "string" || !UUID_PATTERN.test(principalId)) return null;
    const principal = await atum.from("principals").select("id,kind,state")
      .eq("id", principalId).maybeSingle();
    if (principal.error || principal.data?.id !== principalId
      || typeof principal.data.kind !== "string" || typeof principal.data.state !== "string") return null;
    return { issuer, subject, principal: principalId, kind: principal.data.kind, state: principal.data.state };
  } catch {
    return null;
  }
}

/** One closed reason per refused admission: never a subject, principal or token. */
function denied(reason: string): null {
  console.warn("atum_admin_denied", { reason });
  return null;
}

export async function admitAdminIdentity(
  identity: { issuer: string; subject: string },
  admission: AdminIdentityAdmission,
): Promise<AdminActor | null> {
  if (!admission.allowlist) return denied("allowlist_unset");
  if (identity.issuer !== admission.issuer || !MAS_SUBJECT.test(identity.subject)) return denied("identity_invalid");
  try {
    const record = await admission.lookup(identity.issuer, identity.subject);
    if (!record || record.issuer !== identity.issuer || record.subject !== identity.subject) return denied("unknown_principal");
    if (record.kind !== "human" || record.state !== "active") return denied("principal_inactive");
    if (!admission.allowlist.has(record.principal.toLowerCase())) return denied("not_allowlisted");
    if (await admission.userStatus({ issuer: identity.issuer, masUser: identity.subject }) !== "active")
      return denied("mas_user_inactive");
    return { kind: "mas", issuer: identity.issuer, subject: identity.subject, principal: record.principal.toLowerCase() };
  } catch {
    return denied("unavailable");
  }
}

let oidcCache: { key: string; pending: Promise<oidc.Configuration> } | undefined;
const defaultOidc: AdminOidcClient = {
  randomState: oidc.randomState,
  randomNonce: oidc.randomNonce,
  randomPKCECodeVerifier: oidc.randomPKCECodeVerifier,
  calculatePKCECodeChallenge: oidc.calculatePKCECodeChallenge,
  async configuration(config) {
    const key = `${config.issuer}\0${config.clientId}`;
    if (oidcCache?.key === key) return oidcCache.pending;
    const transport = masTransport({ timings: DEFAULT_MAS_TIMINGS });
    const pending = oidc.discovery(new URL(config.issuer), config.clientId, undefined, oidc.None(), {
      timeout: DEFAULT_MAS_TIMINGS.operationBudgetMs / 1000,
      [oidc.customFetch]: transport("discovery") as unknown as oidc.CustomFetch,
    }).then((configuration) => {
      configuration[oidc.customFetch] = transport("token") as unknown as oidc.CustomFetch;
      return configuration;
    });
    oidcCache = { key, pending };
    pending.catch(() => { if (oidcCache?.pending === pending) oidcCache = undefined; });
    return pending;
  },
  buildAuthorizationUrl: oidc.buildAuthorizationUrl,
  authorizationCodeGrant: oidc.authorizationCodeGrant,
};

export async function createAdminAuthorization(
  config: AdminMasConfiguration,
  switchAccount = false,
  client: AdminOidcClient = defaultOidc,
  now = Date.now(),
) {
  const verifier = client.randomPKCECodeVerifier();
  const state = client.randomState();
  const nonce = client.randomNonce();
  if (![verifier, state, nonce].every((value) => OIDC_VALUE.test(value))) throw new Error("admin sign-in unavailable");
  const codeChallenge = await client.calculatePKCECodeChallenge(verifier);
  if (!OIDC_VALUE.test(codeChallenge)) throw new Error("admin sign-in unavailable");
  const configuration = await masOperation(DEFAULT_MAS_TIMINGS.operationBudgetMs, () => client.configuration(config));
  const url = client.buildAuthorizationUrl(configuration, {
    redirect_uri: config.callbackUrl,
    scope: "openid",
    code_challenge: codeChallenge,
    code_challenge_method: "S256",
    state,
    nonce,
    ...(switchAccount ? { prompt: "select_account" } : {}),
  });
  if (url.protocol !== "https:" || url.username || url.password) throw new Error("admin sign-in unavailable");
  return {
    url,
    transaction: sealAdminOidcTransaction({ state, nonce, verifier, issuedAt: now, switchAccount }, config),
  };
}

export async function completeAdminAuthorization(
  config: AdminMasConfiguration,
  currentUrl: URL,
  sealedTransaction: string | undefined,
  admission: AdminIdentityAdmission,
  client: AdminOidcClient = defaultOidc,
  now = Date.now(),
): Promise<{ actor: AdminActor; session: string } | null> {
  const transaction = openAdminOidcTransaction(sealedTransaction, config, now);
  if (!transaction) return null;
  const callback = new URL(ADMIN_CALLBACK_URL);
  if (currentUrl.protocol !== callback.protocol || currentUrl.host !== callback.host
    || currentUrl.pathname !== callback.pathname || currentUrl.hash
    || currentUrl.username || currentUrl.password) return null;
  const states = currentUrl.searchParams.getAll("state");
  if (states.length !== 1 || states[0] !== transaction.state) return null;
  try {
    const canonicalUrl = new URL(ADMIN_CALLBACK_URL);
    canonicalUrl.search = currentUrl.search;
    const tokens = await masOperation(DEFAULT_MAS_TIMINGS.operationBudgetMs, async () =>
      client.authorizationCodeGrant(await client.configuration(config), canonicalUrl, {
        expectedState: transaction.state,
        expectedNonce: transaction.nonce,
        pkceCodeVerifier: transaction.verifier,
        idTokenExpected: true,
      }));
    const claims = tokens.claims();
    if (claims?.iss !== config.issuer || typeof claims.sub !== "string") return null;
    const actor = await admitAdminIdentity({ issuer: config.issuer, subject: claims.sub }, admission);
    return actor ? { actor, session: sealAdminSession(actor, config, now) } : null;
  } catch {
    return null;
  }
}

function sharedMas(matrix: MatrixAuthorityConfig) {
  return sharedMasAuthority(matrix);
}
function sharedAdminMas(config: AdminMasConfiguration) {
  return sharedMas(config.matrix);
}

export interface AdminMasReader {
  readonly issuer: string;
  readonly read: (route: string) => Promise<unknown>;
  /** Display names for Atum's own OAuth clients, for the sessions list. */
  readonly clientLabels: Readonly<Record<string, string>>;
}

/**
 * The owner console's MAS read seam (/admin/people): the shared operator client's bounded
 * GET-only admin reads. Callers sit behind the admin gate. Null when the Matrix authority is not
 * configured, so the people pages still render everything the database knows.
 */
export function adminMasReader(env: Record<string, string | undefined> = process.env): AdminMasReader | null {
  let matrix: MatrixAuthorityConfig | null;
  try { matrix = matrixAuthorityConfig(env); } catch { return null; }
  if (!matrix) return null;
  const read = sharedMas(matrix).adminRead;
  if (!read) return null;
  const labels: Record<string, string> = {};
  const label = (id: string | undefined, name: string) => { if (id) labels[id] = name; };
  label(matrix.nativeClientId, "Atum for Mac");
  label(matrix.iosDomainClientId, "Atum for iPhone");
  label(env.ATUM_MATRIX_IOS_MATRIX_CLIENT_ID, "Atum for iPhone (chat)");
  label(matrix.browser?.clientId, "Atum on the web");
  label(env.ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID, "Atum on the web (chat)");
  label(env.ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID, "Atum Drive");
  label(env.ATUM_ADMIN_OAUTH_CLIENT_ID, "Owner console");
  return { issuer: matrix.issuer, read: (route) => read(route), clientLabels: labels };
}

function runtimeAdmission(config: AdminMasConfiguration): AdminIdentityAdmission | null {
  const service = createServiceRoleClient();
  if (!service) return null;
  const mas = sharedAdminMas(config);
  return {
    issuer: config.issuer,
    allowlist: adminPrincipalIds(),
    lookup: (issuer, subject) => lookupCanonicalAdminPrincipal(service, issuer, subject),
    userStatus: (binding) => mas.userStatus(binding),
  };
}

export async function beginAdminMasSignIn(switchAccount = false) {
  const config = adminMasConfiguration();
  if (!config || !adminPrincipalIds()) return null;
  try { return await createAdminAuthorization(config, switchAccount); } catch { return null; }
}

export async function finishAdminMasSignIn(currentUrl: URL, sealedTransaction: string | undefined) {
  const config = adminMasConfiguration();
  if (!config) return null;
  const admission = runtimeAdmission(config);
  return admission ? completeAdminAuthorization(config, currentUrl, sealedTransaction, admission) : null;
}

/** Re-authorizes the sealed identity, MAS user and current allow-list on every request. */
export async function validateAdminMasSessionCookie(sealedSession: string | undefined): Promise<AdminActor | null> {
  const config = adminMasConfiguration();
  if (!config) return null;
  const session = openAdminSession(sealedSession, config);
  if (!session) return null;
  const admission = runtimeAdmission(config);
  if (!admission) return null;
  const actor = await admitAdminIdentity(session, admission);
  return actor?.principal === session.principal ? actor : null;
}

export const adminSessionCookieOptions = Object.freeze({
  httpOnly: true,
  secure: true,
  sameSite: "strict" as const,
  path: "/admin",
  maxAge: ADMIN_SESSION_MAX_AGE_SECONDS,
});

export const adminOidcCookieOptions = Object.freeze({
  httpOnly: true,
  secure: true,
  sameSite: "lax" as const,
  path: "/admin/auth/callback",
  maxAge: ADMIN_OIDC_MAX_AGE_SECONDS,
});
