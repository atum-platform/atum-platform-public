import { lstatSync, readFileSync, realpathSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { PostgresVault } from "./adapter.js";
import { check } from "./config.js";

export interface PurgeCliOutput {
  ok: true;
  dryRun: boolean;
  deletedVaultRows: number;
  deletedIngressRows: number;
  expiredVaultRows?: number;
  expiredIngressRows?: number;
  executedAt: string;
}

function readPrivateFile(path: string): Buffer {
  const st = lstatSync(path);
  check(!st.isSymbolicLink() && st.isFile() && (st.mode & 0o077) === 0);
  return readFileSync(path);
}

export function parsePurgeArgs(argv: string[]) {
  try {
    const { values } = parseArgs({
      args: argv,
      options: { config: { type: "string", multiple: true }, "dry-run": { type: "boolean" } },
    });
    const configPath = values.config?.[0];
    if (values.config && (values.config.length !== 1 || !configPath || configPath.startsWith("-"))) {
      throw new Error("invalid_arguments");
    }
    return { configPath, dryRun: values["dry-run"] === true };
  } catch {
    throw new Error("invalid_arguments");
  }
}

export async function runPurgeCli(
  argv: string[] = process.argv.slice(2),
  env: NodeJS.ProcessEnv = process.env,
): Promise<PurgeCliOutput> {
  const { configPath, dryRun } = parsePurgeArgs(argv);
  const effectiveConfigPath = configPath ?? env.ATUM_ID_CONFIG_FILE;
  let configStorageKey: string | undefined;
  if (effectiveConfigPath) {
    const parsed = JSON.parse(readPrivateFile(effectiveConfigPath).toString("utf8")) as {
      storageKey?: unknown;
    };
    if (typeof parsed.storageKey === "string") configStorageKey = parsed.storageKey;
  }

  const url = env.ATUM_ID_DATABASE_URL;
  if (!url) throw new Error("missing_database_url");
  check((env.ATUM_ID_DATABASE_ROLE ?? "atum_id_provider") === "atum_id_provider");

  const storageKey = env.ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE
    ? readPrivateFile(env.ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE).toString("utf8").trim()
    : configStorageKey;
  check(typeof storageKey === "string" && storageKey.length > 0);

  const ca = env.ATUM_ID_DATABASE_SSL_CA_FILE
    ? readFileSync(env.ATUM_ID_DATABASE_SSL_CA_FILE, "utf8")
    : undefined;

  const vault = new PostgresVault(url, Buffer.from(storageKey, "base64url"), ca);
  try {
    const executedAt = new Date().toISOString();
    if (dryRun) {
      const counts = await vault.countExpired();
      return {
        ok: true,
        dryRun: true,
        expiredVaultRows: counts.expiredVaultRows,
        expiredIngressRows: counts.expiredIngressRows,
        deletedVaultRows: 0,
        deletedIngressRows: 0,
        executedAt,
      };
    }
    const deleted = await vault.purge();
    return {
      ok: true,
      dryRun: false,
      deletedVaultRows: deleted.deletedVaultRows,
      deletedIngressRows: deleted.deletedIngressRows,
      executedAt,
    };
  } finally {
    await vault.close();
  }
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
    const result = await runPurgeCli(process.argv.slice(2), process.env);
    process.stdout.write(JSON.stringify(result) + "\n");
  } catch (err) {
    const code =
      err instanceof Error && ["invalid_arguments", "missing_database_url"].includes(err.message)
        ? err.message
        : "purge_failed";
    process.stderr.write(JSON.stringify({ ok: false, error: code }) + "\n");
    process.exitCode = 1;
  }
}
