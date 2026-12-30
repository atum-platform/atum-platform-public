import { spawnSync } from "node:child_process";
import { cpSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { homedir } from "node:os";

const repositoryRoot = resolve(import.meta.dirname, "..");
const sourceSupabase = join(repositoryRoot, "supabase");
// Docker Desktop can bind-mount the established per-user cache path. macOS's
// per-user temp directory is not necessarily shared and turns the pgsodium
// key file into a directory inside the database container.
const projectId = "atum-group-foundation";
const existing = spawnSync("docker", ["ps", "-a", "--filter", `label=com.supabase.cli.project=${projectId}`, "--format", "{{.Names}}"], { encoding: "utf8" });
if (existing.status !== 0) throw new Error("group_foundation_docker_unavailable");
if (existing.stdout.trim()) throw new Error("group_foundation_project_already_exists");
const cacheRoot = join(homedir(), ".cache");
mkdirSync(cacheRoot, { recursive: true });
const probeRoot = mkdtempSync(join(cacheRoot, "atum-group-revocation-"));
const supabaseCli = join(repositoryRoot, "node_modules", ".bin", "supabase");
const vitestCli = join(repositoryRoot, "apps", "shell", "node_modules", ".bin", "vitest");

console.error(`group_revocation_project=${probeRoot}`);

function redact(value) {
  return value
    .replaceAll(/postgres(?:ql)?:\/\/[^\s@/:]+(?::[^\s@/]*)?@/gi, "postgresql://[redacted]@")
    .replaceAll(/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/g, "[redacted-jwt]")
    .replaceAll(/(SERVICE_ROLE_KEY|ANON_KEY|SUPABASE_[A-Z_]+)=[^\s]+/g, "$1=[redacted]");
}

function run(command, args, options = {}) {
  const result = spawnSync(command, args, {
    cwd: repositoryRoot,
    encoding: "utf8",
    stdio: "pipe",
    ...options,
  });
  if (result.status !== 0) {
    const output = redact([result.stdout, result.stderr].filter(Boolean).join("\n").trim());
    throw new Error(`${command}_failed${output ? `:\n${output}` : ""}`);
  }
  return result.stdout ?? "";
}

function statusEnvironment() {
  const raw = run(supabaseCli, ["status", "--workdir", probeRoot, "-o", "env"]);
  return Object.fromEntries(raw.split("\n").flatMap((line) => {
    const separator = line.indexOf("=");
    if (separator < 1) return [];
    const key = line.slice(0, separator);
    let value = line.slice(separator + 1);
    if (value.startsWith('"') && value.endsWith('"')) value = JSON.parse(value);
    return [[key, value]];
  }));
}

function requireLoopback(name, value, port) {
  if (!value) throw new Error(`${name}_missing`);
  const endpoint = new URL(value);
  if (!["127.0.0.1", "localhost", "::1"].includes(endpoint.hostname) || endpoint.port !== port) {
    throw new Error(`${name}_not_isolated`);
  }
}

function cleanup() {
  try {
    spawnSync(supabaseCli, ["stop", "--workdir", probeRoot, "--no-backup"], {
      cwd: repositoryRoot,
      stdio: "ignore",
    });
  } finally {
    rmSync(probeRoot, { recursive: true, force: true });
  }
}

let succeeded = false;
const keepOnFailure = process.argv.includes("--keep-on-failure");
try {
  const probeSupabase = join(probeRoot, "supabase");
  mkdirSync(join(probeSupabase, "migrations"), { recursive: true });
  let config = readFileSync(join(sourceSupabase, "config.toml"), "utf8");
  // Keep this disposable stack below the usual Linux/macOS ephemeral range:
  // prior browser/Auth requests can temporarily occupy the old 573xx ports.
  config = config.replace('project_id = "atum-chat"', `project_id = "${projectId}"`)
    .replaceAll("port = 553", "port = 173");
  writeFileSync(join(probeSupabase, "config.toml"), config);
  cpSync(join(sourceSupabase, "migrations"), join(probeSupabase, "migrations"), { recursive: true });

  run(supabaseCli, ["start", "--workdir", probeRoot,
    "--exclude", "storage-api,imgproxy,mailpit,studio,edge-runtime,logflare,vector,supavisor,postgres-meta"]);
  const local = statusEnvironment();
  requireLoopback("API_URL", local.API_URL, "17321");
  requireLoopback("DB_URL", local.DB_URL, "17322");
  if (!local.ANON_KEY || !local.SERVICE_ROLE_KEY) throw new Error("isolated_group_foundation_credentials_missing");

  const tapOutput = run(supabaseCli, ["test", "db", "--workdir", probeRoot, "--local",
    join(repositoryRoot, "supabase", "tests", "0086_group_conversation_foundation.test.sql"),
    join(repositoryRoot, "supabase", "tests", "0090_human_group_client.test.sql"),
    join(repositoryRoot, "supabase", "tests", "0091_group_specialist_membership.test.sql"),
    join(repositoryRoot, "supabase", "tests", "0092_group_addressed_delivery.test.sql"),
    join(repositoryRoot, "supabase", "tests", "0093_group_history_rpc_privileges.test.sql"),
    join(repositoryRoot, "supabase", "tests", "0126_group_create_defaults.test.sql")]);
  console.log(tapOutput.trim());
  console.log(run(process.execPath, [join(repositoryRoot, "scripts", "test-group-policy-mutations.mjs")]).trim());
  const realtimePublications = run("psql", [local.DB_URL, "-X", "-tA", "-v", "ON_ERROR_STOP=1", "-c",
    "select tablename from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'atum' and tablename in ('messages','conversation_participants') order by tablename;"])
    .trim().split("\n").filter(Boolean);
  if (realtimePublications.join(",") !== "conversation_participants,messages") {
    throw new Error("group_realtime_publication_incomplete");
  }

  // Creation remains disabled in source. This fixture enables it only inside
  // the disposable project after its migrations have applied.
  run("psql", [local.DB_URL, "-X", "-v", "ON_ERROR_STOP=1", "-q", "-c",
    "update atum_private.group_runtime_settings set creation_enabled = true;"]);
  const concurrencyOutput = run(process.execPath, [join(repositoryRoot, "scripts", "test-group-concurrency.mjs")]);
  if (concurrencyOutput.trim()) console.log(concurrencyOutput.trim());
  const test = spawnSync(vitestCli, ["run",
    "--config", "test/integration/group-revocation.vitest.config.ts"], {
    cwd: join(repositoryRoot, "apps/shell"),
    env: {
      ...process.env,
      ATUM_GROUP_REVOCATION_API_URL: local.API_URL,
      ATUM_GROUP_REVOCATION_ANON_KEY: local.ANON_KEY,
      ATUM_GROUP_REVOCATION_SERVICE_ROLE_KEY: local.SERVICE_ROLE_KEY,
    },
    stdio: "inherit",
  });
  if (test.status !== 0) process.exitCode = test.status ?? 1;
  else { succeeded = true; console.log("GROUP_REVOCATION_SEAM_OK"); }
} finally {
  if (succeeded || !keepOnFailure) cleanup();
  else console.error(`retained_disposable_group_project=${probeRoot}; stop it explicitly after debugging`);
}
