import { createHash, randomBytes } from "node:crypto";
import { isIP } from "node:net";
import type { JWK } from "jose";
import type { AuthorityStore } from "./authority.js";
import type { Vault } from "./adapter.js";
import type { ViewRenderer } from "./ui-contracts.js";
import type { MasConfig } from "./upstream-mas.js";

export const ISSUER = "https://id.atumplatform.com/";
export const MAS_ISSUER = "https://auth.atumplatform.com/";
export const now = () => Math.floor(Date.now() / 1000);
export const random = () => randomBytes(32).toString("base64url");
export const sha256 = (value: string) => createHash("sha256").update(value).digest("hex");
export const b64 = /^[\w-]{43}$/;
export const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
export class Refusal extends Error {
  constructor(
    readonly status = 400,
    readonly code = "invalid_request",
  ) {
    super(code);
  }
}
export function check(value: unknown, status?: number, code?: string): asserts value {
  if (!value) throw new Refusal(status, code);
}

export type Status = "disabled" | "dark" | "cohort" | "live";
export interface ClientState {
  app_id: string;
  client_id: string;
  status: Status;
  metadata_sha256: string;
}
export interface Registration {
  client_id: string;
  app_id: string;
  version: string;
  redirect_uri: string;
  jwks: { keys: JWK[] };
}
export type StaticClient = Registration & ClientState;
export interface TrustedProxyConfig {
  enabled: boolean;
  header: "cf-connecting-ip";
  trustedPeerIps: string[];
}
export interface AtumIdOptions {
  issuer?: string;
  enabled?: boolean;
  trustedProxy?: TrustedProxyConfig;
  clients: StaticClient[];
  signingKeys: JWK[];
  cookieKeys: string[];
  vault: Vault;
  authority: AuthorityStore;
  mas: MasConfig;
  views?: ViewRenderer;
}
export type Runtime = AtumIdOptions & { issuer: string; views: ViewRenderer; enabled: boolean };

export function resolveAtumIdEnabled(
  configEnabled: boolean | undefined,
  envValue: string | undefined,
): boolean {
  if (configEnabled !== undefined && typeof configEnabled !== "boolean") return false;
  if (envValue !== undefined) {
    if (envValue === "false") return false;
    if (envValue === "true") return configEnabled !== false;
    return false;
  }
  return configEnabled === true;
}

export function verifyStartupClientParity(clients: StaticClient[], states: ClientState[]) {
  const configuredIds = new Set<string>();
  for (const client of clients) {
    check(metadataDigest(client) === client.metadata_sha256);
    const matching = states.filter((s) => s.client_id === client.client_id);
    check(
      matching.length === 1 &&
        matching[0]!.app_id === client.app_id &&
        matching[0]!.status === client.status &&
        matching[0]!.metadata_sha256 === client.metadata_sha256,
    );
    configuredIds.add(client.client_id);
  }
  for (const state of states) {
    if (state.status === "cohort" || state.status === "live") {
      check(configuredIds.has(state.client_id));
    }
  }
}

export function clientMetadata(c: Registration) {
  return {
    client_id: c.client_id,
    application_type: "web" as const,
    redirect_uris: [c.redirect_uri],
    jwks: c.jwks,
    subject_type: "pairwise" as const,
    response_types: ["code"] as const,
    grant_types: ["authorization_code"] as const,
    scope: "openid",
    token_endpoint_auth_method: "private_key_jwt" as const,
    token_endpoint_auth_signing_alg: "ES256" as const,
    id_token_signed_response_alg: "ES256" as const,
  };
}
export function metadataDigest(c: Registration) {
  const keys = [...c.jwks.keys].sort((a, b) => (a.kid! < b.kid! ? -1 : a.kid === b.kid ? 0 : 1));
  return sha256(
    JSON.stringify({ ...clientMetadata(c), jwks: { keys } }, (_, v) =>
      v && typeof v === "object" && !Array.isArray(v)
        ? Object.fromEntries(
            Object.keys(v)
              .sort()
              .map((k) => [k, v[k]]),
          )
        : v,
    ),
  );
}
export function validateConfig(c: Runtime) {
  const local = c.issuer !== ISSUER;
  if (local) check(/^https:\/\/(localhost|127\.0\.0\.1):\d+\/$/.test(c.issuer));
  check(typeof c.enabled === "boolean");
  if (c.trustedProxy !== undefined) {
    check(
      typeof c.trustedProxy === "object" &&
        c.trustedProxy !== null &&
        typeof c.trustedProxy.enabled === "boolean" &&
        c.trustedProxy.header === "cf-connecting-ip" &&
        Array.isArray(c.trustedProxy.trustedPeerIps) &&
        c.trustedProxy.trustedPeerIps.every(
          (ip) => typeof ip === "string" && !ip.includes("%") && isIP(ip.trim()) !== 0,
        ),
    );
    if (c.trustedProxy.enabled) {
      check(c.trustedProxy.trustedPeerIps.length > 0);
    }
  }
  check(c.cookieKeys.length && c.cookieKeys.every((k) => k.length >= 32));
  const clients = new Set<string>(),
    apps = new Set<string>(),
    keys = new Set<string>();
  function validateKeys(list: JWK[], privateKey: boolean) {
    const kids = new Set<string>();
    check(list.length && list.length <= (privateKey ? 3 : 2));
    for (const key of list) {
      check(
        key.kid &&
          /^[A-Za-z0-9._-]{1,64}$/.test(key.kid) &&
          Object.keys(key).every((k) =>
            ["kty", "crv", "kid", "use", "x", "y", "alg", ...(privateKey ? ["d"] : [])].includes(k),
          ) &&
          !kids.has(key.kid) &&
          key.kty === "EC" &&
          key.crv === "P-256" &&
          key.use === "sig" &&
          key.alg === "ES256" &&
          key.x &&
          key.y &&
          b64.test(key.x) &&
          b64.test(key.y) &&
          (privateKey ? key.d && b64.test(key.d) : !("d" in key)),
      );
      check(!keys.has(key.x));
      keys.add(key.x);
      kids.add(key.kid);
    }
  }
  validateKeys(c.signingKeys, true);
  for (const d of c.clients) {
    const u = new URL(d.redirect_uri);
    check(
      u.protocol === "https:" &&
        u.href === d.redirect_uri &&
        !u.port &&
        /^https:\/\/[a-z0-9.-]{1,253}\/[A-Za-z0-9._~/-]{0,200}$/.test(d.redirect_uri) &&
        !u.username &&
        !u.password &&
        !/[?#%*\\]/.test(d.redirect_uri) &&
        (local || !/^(localhost|127\.|\[)|\.localhost\.?$/.test(u.hostname)),
    );
    check(
      /^[a-z][a-z0-9-]{2,62}$/.test(d.client_id) &&
        uuid.test(d.app_id) &&
        d.version &&
        !clients.has(d.client_id) &&
        !apps.has(d.app_id) &&
        d.metadata_sha256 === metadataDigest(d),
    );
    clients.add(d.client_id);
    apps.add(d.app_id);
    validateKeys(d.jwks.keys, false);
  }
}

export async function active(c: Runtime, id: unknown) {
  const d = c.clients.find((a) => a.client_id === id);
  check(d && (d.status === "live" || d.status === "cohort"), 401, "invalid_client");
  const states = (await c.authority.clientStates()).filter((a) => a.client_id === id);
  check(
    states.length === 1 &&
      states[0]?.status === d.status &&
      states[0].app_id === d.app_id &&
      states[0].metadata_sha256 === d.metadata_sha256 &&
      metadataDigest(d) === d.metadata_sha256,
    401,
    "invalid_client",
  );
  return d;
}
