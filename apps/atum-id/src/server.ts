import { lstatSync, readFileSync, realpathSync } from "node:fs";
import { createServer, type Server } from "node:https";
import { isIP } from "node:net";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { JWK } from "jose";
import {
  FixtureAuthority,
  ISSUER,
  MemoryVault,
  PostgresAuthority,
  PostgresVault,
  check,
  createAtumIdApp,
  resolveAtumIdEnabled,
  startVaultPurgeLoop,
  verifyStartupClientParity,
  type AtumIdOptions,
  type AuthorityStore,
  type MasConfig,
  type PurgeLoopHandle,
  type TrustedProxyConfig,
  type Vault,
} from "./index.js";

export interface FileConfig extends Omit<AtumIdOptions, "authority" | "vault" | "views" | "signingKeys" | "cookieKeys" | "mas"> {
  storageKey?: string;
  signingKeys?: JWK[];
  cookieKeys?: string[];
  mas: Omit<MasConfig, "secret"> & { secret?: string };
}

export interface ServerOverrides {
  vault?: Vault;
  authority?: AuthorityStore;
  verifyParity?: boolean;
}

export interface RunningAtumIdServer {
  server: Server;
  port: number;
  host: string;
  enabled: boolean;
  issuer: string;
  trustedProxy?: TrustedProxyConfig;
  purgeLoop: PurgeLoopHandle;
  close(): Promise<void>;
}

export function readPrivateFile(path: string | undefined): Buffer {
  check(path);
  const st = lstatSync(path);
  check(!st.isSymbolicLink() && st.isFile() && (st.mode & 0o077) === 0);
  return readFileSync(path);
}

function parseTrustedProxy(
  configProxy: TrustedProxyConfig | undefined,
  env: NodeJS.ProcessEnv,
): TrustedProxyConfig | undefined {
  const envEnabled = env.ATUM_ID_TRUSTED_PROXY_ENABLED;
  if (envEnabled === undefined || envEnabled === "") {
    return configProxy;
  }
  check(envEnabled === "true" || envEnabled === "false");
  const header = (env.ATUM_ID_TRUSTED_PROXY_HEADER ?? configProxy?.header ?? "cf-connecting-ip").trim();
  check(header === "cf-connecting-ip");
  if (envEnabled === "false") {
    return { enabled: false, header: "cf-connecting-ip", trustedPeerIps: [] };
  }
  const peerRaw = env.ATUM_ID_TRUSTED_PROXY_PEER_IPS;
  const trustedPeerIps =
    peerRaw !== undefined && peerRaw.trim() !== ""
      ? peerRaw
          .split(",")
          .map((s) => s.trim())
          .filter(Boolean)
      : (configProxy?.trustedPeerIps ?? []);
  check(trustedPeerIps.length > 0 && trustedPeerIps.every((ip) => !ip.includes("%") && isIP(ip) !== 0));
  return { enabled: true, header: "cf-connecting-ip", trustedPeerIps };
}

export function resolveServerConfig(env: NodeJS.ProcessEnv = process.env) {
  const config: FileConfig = JSON.parse(readPrivateFile(env.ATUM_ID_CONFIG_FILE).toString("utf8"));
  const issuer = config.issuer ?? ISSUER;
  const envEnabled = env.ATUM_ID_ENABLED;
  check(envEnabled === undefined || envEnabled === "" || envEnabled === "true" || envEnabled === "false");
  const enabled = resolveAtumIdEnabled(config.enabled, envEnabled);

  const url = env.ATUM_ID_DATABASE_URL || undefined;
  const hasActiveClient = config.clients.some((d) => d.status === "cohort" || d.status === "live");
  const allowProductionIssuer = env.ATUM_ID_ALLOW_PRODUCTION_ISSUER === "true";

  // Never let the real issuer activate cohort/live clients without an explicit
  // opt-in AND a real Postgres authority. Synthetic issuers may only talk to loopback MAS.
  if (issuer === ISSUER) {
    if (hasActiveClient) {
      check(allowProductionIssuer && Boolean(url));
    }
  } else {
    check(config.mas.issuer && /^https:\/\/(localhost|127\.0\.0\.1):\d+\/$/.test(config.mas.issuer));
  }

  const rawPort = env.ATUM_ID_PORT !== undefined && env.ATUM_ID_PORT !== ""
    ? Number(env.ATUM_ID_PORT)
    : Number(new URL(issuer).port || 8443);
  check(Number.isInteger(rawPort) && rawPort >= 0 && rawPort <= 65535);
  // Port 0 is only permitted for non-production ephemeral test binds.
  if (issuer === ISSUER) check(rawPort > 0);

  const bindHost = (env.ATUM_ID_BIND_HOST || "127.0.0.1").trim();
  check(isIP(bindHost) !== 0);

  const ca =
    url && env.ATUM_ID_DATABASE_SSL_CA_FILE
      ? readFileSync(env.ATUM_ID_DATABASE_SSL_CA_FILE, "utf8")
      : undefined;
  if (url) {
    check(issuer === ISSUER);
    check((env.ATUM_ID_DATABASE_ROLE ?? "atum_id_provider") === "atum_id_provider");
  }

  const signingKeysRaw = env.ATUM_ID_JWKS_PRIVATE_FILE
    ? JSON.parse(readPrivateFile(env.ATUM_ID_JWKS_PRIVATE_FILE).toString("utf8"))
    : undefined;
  const signingKeys: JWK[] | undefined = signingKeysRaw
    ? (Array.isArray(signingKeysRaw) ? signingKeysRaw : signingKeysRaw.keys)
    : config.signingKeys;
  check(Array.isArray(signingKeys) && signingKeys.length > 0);

  const cookieKeysRaw = env.ATUM_ID_COOKIE_KEYS_FILE
    ? JSON.parse(readPrivateFile(env.ATUM_ID_COOKIE_KEYS_FILE).toString("utf8"))
    : undefined;
  const cookieKeys: string[] | undefined = cookieKeysRaw
    ? (Array.isArray(cookieKeysRaw) ? cookieKeysRaw : cookieKeysRaw.keys)
    : config.cookieKeys;
  check(Array.isArray(cookieKeys) && cookieKeys.length > 0);

  const masSecret = env.ATUM_ID_MAS_CLIENT_SECRET_FILE
    ? readPrivateFile(env.ATUM_ID_MAS_CLIENT_SECRET_FILE).toString("utf8").trim()
    : config.mas.secret;
  check(typeof masSecret === "string" && masSecret.length > 0);

  const storageKey = env.ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE
    ? readPrivateFile(env.ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE).toString("utf8").trim()
    : config.storageKey;
  check(typeof storageKey === "string" && storageKey.length > 0 && !cookieKeys.includes(storageKey));

  const trustedProxy = parseTrustedProxy(config.trustedProxy, env);

  const purgeIntervalMs =
    env.ATUM_ID_PURGE_INTERVAL_MS !== undefined && env.ATUM_ID_PURGE_INTERVAL_MS !== ""
      ? Number(env.ATUM_ID_PURGE_INTERVAL_MS)
      : 60_000;
  check(Number.isInteger(purgeIntervalMs) && purgeIntervalMs >= 1000 && purgeIntervalMs <= 3_600_000);

  return {
    config,
    issuer,
    enabled,
    port: rawPort,
    bindHost,
    url,
    ca,
    signingKeys,
    cookieKeys,
    mas: { ...config.mas, secret: masSecret } as MasConfig,
    storageKey,
    trustedProxy,
    purgeIntervalMs,
  };
}

export async function startAtumIdServer(
  env: NodeJS.ProcessEnv = process.env,
  overrides: ServerOverrides = {},
): Promise<RunningAtumIdServer> {
  const resolved = resolveServerConfig(env);
  const key = Buffer.from(resolved.storageKey, "base64url");
  const ownsVault = !overrides.vault;
  const ownsAuthority = !overrides.authority;
  const vault =
    overrides.vault ?? (resolved.url ? new PostgresVault(resolved.url, key, resolved.ca) : new MemoryVault(key));
  const authority =
    overrides.authority ??
    (resolved.url
      ? new PostgresAuthority(resolved.url, resolved.ca)
      : new FixtureAuthority(structuredClone(resolved.config.clients)));

  const app = createAtumIdApp({
    ...resolved.config,
    issuer: resolved.issuer,
    enabled: resolved.enabled,
    trustedProxy: resolved.trustedProxy,
    signingKeys: resolved.signingKeys,
    cookieKeys: resolved.cookieKeys,
    mas: resolved.mas,
    vault,
    authority,
  });

  const server = createServer(
    {
      key: readPrivateFile(env.ATUM_ID_TLS_KEY_FILE),
      cert: readPrivateFile(env.ATUM_ID_TLS_CERT_FILE),
      minVersion: "TLSv1.2",
      requestTimeout: 10_000,
      headersTimeout: 10_000,
    },
    app,
  );

  async function closeStores() {
    await Promise.all([
      ownsVault && vault instanceof PostgresVault && vault.close(),
      ownsAuthority && authority instanceof PostgresAuthority && authority.close(),
    ]);
  }

  let purgeLoop: PurgeLoopHandle | undefined;
  try {
    const mustVerifyParity =
      Boolean(resolved.url) ||
      authority instanceof PostgresAuthority ||
      Boolean(overrides.verifyParity && resolved.enabled);
    if (mustVerifyParity) {
      const states = await authority.clientStates();
      verifyStartupClientParity(resolved.config.clients, states);
      await vault.purge();
    }
    await new Promise<void>((resolveListen, rejectListen) => {
      server.once("error", rejectListen);
      server.listen(resolved.port, resolved.bindHost, () => {
        server.off("error", rejectListen);
        resolveListen();
      });
    });
  } catch (e) {
    await closeStores();
    throw e;
  }

  purgeLoop = startVaultPurgeLoop(vault, {
    intervalMs: resolved.purgeIntervalMs,
    onError: () => console.error("Atum ID storage cleanup failed."),
  });

  let closed = false;
  async function close() {
    if (closed) return;
    closed = true;
    purgeLoop?.stop();
    await new Promise<void>((resolveClose) => {
      server.closeAllConnections?.();
      server.close(() => resolveClose());
    });
    await closeStores();
  }

  server.once("close", () => {
    purgeLoop?.stop();
    if (!closed) {
      closed = true;
      void closeStores();
    }
  });

  const addr = server.address();
  const actualPort = typeof addr === "object" && addr ? addr.port : resolved.port;

  return {
    server,
    port: actualPort,
    host: resolved.bindHost,
    enabled: resolved.enabled,
    issuer: resolved.issuer,
    trustedProxy: resolved.trustedProxy,
    purgeLoop,
    close,
  };
}

function isMainModule(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(resolve(entry));
  } catch {
    return fileURLToPath(import.meta.url) === resolve(entry);
  }
}

if (isMainModule()) {
  try {
    const running = await startAtumIdServer(process.env);
    for (const signal of ["SIGTERM", "SIGINT"]) {
      process.once(signal, () => {
        void running.close();
      });
    }
  } catch {
    console.error("Atum ID startup refused. Check the private configuration, database and TLS files.");
    process.exitCode = 1;
  }
}
