import { readFileSync, statSync } from "node:fs";
import { createServer } from "node:https";
import {
  FixtureAuthority,
  ISSUER,
  MemoryVault,
  PostgresAuthority,
  PostgresVault,
  check,
  createAtumIdApp,
  type AtumIdOptions,
} from "./index.js";

interface FileConfig extends Omit<AtumIdOptions, "authority" | "vault" | "views"> {
  storageKey: string;
}
function privateFile(name: string) {
  const path = process.env[name];
  check(path && (statSync(path).mode & 0o077) === 0);
  return readFileSync(path);
}

async function main() {
  const config: FileConfig = JSON.parse(privateFile("ATUM_ID_CONFIG_FILE").toString());
  const issuer = config.issuer ?? ISSUER;
  // Storage configuration cannot enable a client. Never let a real issuer mint
  // tokens or let a synthetic authorization reach the hosted MAS.
  if (issuer === ISSUER) check(config.clients.every((d) => d.status === "disabled" || d.status === "dark"));
  else check(config.mas.issuer && /^https:\/\/(localhost|127\.0\.0\.1):\d+\/$/.test(config.mas.issuer));
  const port = Number(process.env.ATUM_ID_PORT ?? (new URL(issuer).port || 8443));
  check(Number.isInteger(port) && port > 0 && port <= 65535);
  const url = process.env.ATUM_ID_DATABASE_URL;
  const ca = url && process.env.ATUM_ID_DATABASE_SSL_CA_FILE
    ? readFileSync(process.env.ATUM_ID_DATABASE_SSL_CA_FILE, "utf8")
    : undefined;
  if (url) {
    check(issuer === ISSUER);
    check((process.env.ATUM_ID_DATABASE_ROLE ?? "atum_id_provider") === "atum_id_provider");
  }
  const storageKey = url && process.env.ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE
    ? privateFile("ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE").toString().trim()
    : config.storageKey;
  check(!config.cookieKeys.includes(storageKey));
  const key = Buffer.from(storageKey, "base64url");
  const vault = url ? new PostgresVault(url, key, ca) : new MemoryVault(key);
  const authority = url ? new PostgresAuthority(url, ca) : new FixtureAuthority(structuredClone(config.clients));
  const app = createAtumIdApp({ ...config, vault, authority });
  const server = createServer(
    {
      key: privateFile("ATUM_ID_TLS_KEY_FILE"),
      cert: privateFile("ATUM_ID_TLS_CERT_FILE"),
      minVersion: "TLSv1.2",
      requestTimeout: 10000,
      headersTimeout: 10000,
    },
    app,
  );
  async function closeStores() {
    await Promise.all([
      vault instanceof PostgresVault && vault.close(),
      authority instanceof PostgresAuthority && authority.close(),
    ]);
  }
  try {
    if (url) {
      const states = await authority.clientStates();
      for (const client of config.clients) {
        check(states.some((s) => s.client_id === client.client_id && s.app_id === client.app_id &&
          s.status === client.status && s.metadata_sha256 === client.metadata_sha256));
      }
      await vault.purge();
    }
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(port, "127.0.0.1", resolve);
    });
  } catch (e) {
    await closeStores();
    throw e;
  }
  const cleanup = setInterval(async () => {
    try {
      await vault.purge();
    } catch {
      console.error("Atum ID storage cleanup failed.");
    }
  }, 60000);
  cleanup.unref();
  server.once("close", () => {
    clearInterval(cleanup);
    void closeStores();
  });
  for (const signal of ["SIGTERM", "SIGINT"]) process.once(signal, () => server.close());
}
try {
  await main();
} catch {
  console.error("Atum ID startup refused. Check the private configuration, database and TLS files.");
  process.exitCode = 1;
}
