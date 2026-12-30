import { execFileSync, spawn } from "node:child_process";
import { createHmac, randomUUID } from "node:crypto";
import { createServer, request as httpRequest } from "node:http";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const repositoryRoot = fileURLToPath(new URL("..", import.meta.url));
const ciWorkdir = process.env.SUPABASE_TEST_WORKDIR;
const ciProjectId = process.env.CI_SUPABASE_PROJECT_ID;
if (Boolean(ciWorkdir) !== Boolean(ciProjectId)) throw new Error("ci_supabase_environment_incomplete");
const ci = Boolean(ciWorkdir && ciProjectId);
const projectId = ci ? ciProjectId : "atum-chat";
const databaseContainer = `supabase_db_${projectId}`;
const network = `supabase_network_${projectId}`;
const runId = randomUUID().replaceAll("-", "").slice(0, 16);
const database = `atum_appreg_${runId}`;
const authContainer = `atum-appreg-auth-${runId}`;
const restContainer = `atum-appreg-rest-${runId}`;
const captureAdvisory = process.argv.includes("--capture-advisory");
const writeWire = process.argv.includes("--write");
const migrations = [
  "0097_private_advisory_freeze_digest_fix.sql", "0098_private_advisory_artifact_resolution.sql",
  "0100_default_assistant_atum_identity.sql", "0101_default_assistant_generated_name_repair.sql", "0102_participant_references.sql",
  "0103_shared_group_types.sql", "0104_shared_group_execution.sql", "0105_assistant_portability.sql", "0106_proton_wallet.sql",
  "0107_managed_funding_entitlements.sql", "0108_shared_group_optional_avatar.sql", "0109_proton_metered_spending.sql",
  "0110_proton_creation_recovery.sql", "0111_group_room_v2_catalog.sql", "0112_explicit_app_connections.sql",
  "0113_shared_group_pairing.sql", "0114_openrouter_managed_inference.sql", "0115_proton_connection_rewards.sql",
  "0116_registered_app_memory.sql", "0117_private_group_app_version.sql",
];

function command(file, args, options = {}) {
  const stdio = options.input === undefined ? ["ignore", "pipe", "pipe"] : ["pipe", "pipe", "pipe"];
  return execFileSync(file, args, { encoding: "utf8", stdio, ...options });
}

function run(file, args, options) {
  return new Promise((resolve, reject) => {
    const child = spawn(file, args, options);
    child.once("error", reject);
    child.once("exit", (code, signal) => {
      if (code === 0) resolve();
      else reject(new Error(`fixture_test_failed:${code ?? signal ?? "unknown"}`));
    });
  });
}

function inspectEnv(container) {
  const entries = JSON.parse(command("docker", ["inspect", container, "--format", "{{json .Config.Env}}"]).trim());
  return Object.fromEntries(entries.map((entry) => {
    const index = entry.indexOf("=");
    return [entry.slice(0, index), entry.slice(index + 1)];
  }));
}

function supabaseStatus() {
  const raw = command("supabase", ["status", "-o", "env", ...(ci ? ["--workdir", ciWorkdir] : [])], {
    cwd: repositoryRoot,
  });
  return Object.fromEntries(raw.trim().split("\n").flatMap((line) => {
    const separator = line.indexOf("=");
    if (separator < 1) return [];
    let value = line.slice(separator + 1);
    if (value.startsWith('"') && value.endsWith('"')) value = JSON.parse(value);
    return [[line.slice(0, separator), value]];
  }));
}

function replaceDatabase(connection, name) {
  const url = new URL(connection);
  url.pathname = `/${name}`;
  return url.toString();
}

function jwt(secret, role) {
  const now = Math.floor(Date.now() / 1_000);
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const signingInput = `${encode({ alg: "HS256", typ: "JWT" })}.${encode({ role, iss: "supabase-demo", iat: now, exp: now + 3_600 })}`;
  return `${signingInput}.${createHmac("sha256", secret).update(signingInput).digest("base64url")}`;
}

async function availablePort() {
  return await new Promise((resolve, reject) => {
    const listener = createServer();
    listener.once("error", reject);
    listener.listen(0, "127.0.0.1", () => {
      const address = listener.address();
      if (!address || typeof address === "string") return reject(new Error("port_allocation_failed"));
      listener.close(() => resolve(address.port));
    });
  });
}

function runContainer(name, image, port, hostPort, environment) {
  const args = ["-d", "--pull", "never", "--name", name, "--network", network,
    "--label", "atum.app-registration-seam=true", "-p", `127.0.0.1:${hostPort}:${port}`];
  for (const [key, value] of Object.entries(environment)) args.push("-e", `${key}=${value}`);
  args.push(image);
  command(ci ? "docker" : "dev-container-run", ci ? ["run", ...args] : args);
  const state = JSON.parse(command("docker", ["inspect", name, "--format", "{{json .State}}"]));
  if (!state.Running) {
    let logs = "";
    try {
      logs = command("docker", ["logs", "--tail", "20", name]);
    } catch (error) {
      logs = error instanceof Error && "stderr" in error ? String(error.stderr ?? "") : "";
    }
    logs = logs.replaceAll(/postgres(?:ql)?:\/\/[^@\s]+@/gu, "postgres://[redacted]@")
      .replaceAll(/(password|secret|token)=\S+/giu, "$1=[redacted]");
    throw new Error(`disposable_container_exited:${name}:exit_${state.ExitCode}:error_${state.Error ?? "none"}:${logs.slice(-2_000)}`);
  }
}

function startProxy(authPort, restPort) {
  const server = createServer((incoming, outgoing) => {
    const path = incoming.url ?? "/";
    const auth = path.startsWith("/auth/v1/");
    const rest = path.startsWith("/rest/v1/");
    if (!auth && !rest) {
      outgoing.writeHead(404).end();
      return;
    }
    const targetPath = auth ? path.slice("/auth/v1".length) : path.slice("/rest/v1".length);
    const upstream = httpRequest({
      host: "127.0.0.1", port: auth ? authPort : restPort, method: incoming.method,
      path: targetPath || "/", headers: incoming.headers,
    }, (response) => {
      outgoing.writeHead(response.statusCode ?? 502, response.headers);
      response.pipe(outgoing);
    });
    upstream.once("error", () => outgoing.writeHead(502).end());
    incoming.pipe(upstream);
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      if (!address || typeof address === "string") return reject(new Error("proxy_address_missing"));
      resolve({ server, url: `http://127.0.0.1:${address.port}` });
    });
  });
}

function containerLogs(name) {
  let logs = "";
  try { logs = command("docker", ["logs", "--tail", "20", name]); }
  catch (error) { logs = error instanceof Error && "stderr" in error ? String(error.stderr ?? "") : ""; }
  return logs.replaceAll(/postgres(?:ql)?:\/\/[^@\s]+@/gu, "postgres://[redacted]@")
    .replaceAll(/(password|secret|token)=\S+/giu, "$1=[redacted]").slice(-2_000);
}

async function waitFor(url, container) {
  for (let attempt = 0; attempt < 50; attempt += 1) {
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(1_000) });
      if (response.status < 500) return;
    } catch {
      // Container startup is expected to race the first probe.
    }
    if (container) {
      const state = JSON.parse(command("docker", ["inspect", container, "--format", "{{json .State}}"]));
      if (!state.Running) throw new Error(`disposable_service_unavailable:${container}:exit_${state.ExitCode}:error_${state.Error ?? "none"}:${containerLogs(container)}`);
    }
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error("disposable_supabase_not_ready");
}

function pinMobileNativeV15WireFixtures() {
  const packDir = join(repositoryRoot, "spec", "mobile-native-api", "v1.5");
  const contractPath = join(packDir, "contract.json");
  const contract = JSON.parse(readFileSync(contractPath, "utf8"));
  // Fixture inventory and message overlays live once in spec/mobile-native-api/v1.5/contract.json.
  // Never rebuild or mutate contract.json during capture; only pin the digest and verify.
  if (!Array.isArray(contract.fixtures) || contract.fixtures.length !== 20) {
    throw new Error(`mobile_native_v15_fixture_inventory_mismatch:${contract.fixtures?.length ?? 0}`);
  }
  const digest = command("node", ["spec/_tools/contract_pack.mjs", "--print-digest", "spec/mobile-native-api/v1.5"], {
    cwd: repositoryRoot,
  }).trim();
  writeFileSync(join(packDir, "PINNED-SHA256"), `${digest}\n`);
  command("python3", ["spec/_tools/contract_pack.py", "spec/mobile-native-api/v1.5"], { cwd: repositoryRoot });
  command("node", ["spec/_tools/contract_pack.mjs", "spec/mobile-native-api/v1.5"], { cwd: repositoryRoot });
}

let proxy;
try {
  const status = ci ? supabaseStatus() : null;
  const sourceDatabasePort = ci ? new URL(status?.DB_URL ?? "").port : "55322";
  if (!sourceDatabasePort) throw new Error("source_database_port_unavailable");
  const dbEnv = inspectEnv(databaseContainer);
  const authEnv = inspectEnv(`supabase_auth_${projectId}`);
  const restEnv = inspectEnv(`supabase_rest_${projectId}`);
  if (!dbEnv.POSTGRES_PASSWORD || !authEnv.GOTRUE_JWT_SECRET || !authEnv.GOTRUE_DB_DATABASE_URL || !restEnv.PGRST_DB_URI) {
    throw new Error("local_supabase_environment_incomplete");
  }

  command("docker", ["exec", databaseContainer, "createdb", "-U", "supabase_admin", database]);
  // pg_cron is bound to the source cluster's configured `postgres` database.
  // It is irrelevant to this request-path fixture and cannot be restored into
  // a side database. Excluding its schema avoids restoring extension-owned
  // privileges, while the two extension metadata statements are removed too.
  command("docker", ["exec", databaseContainer, "sh", "-lc", `set -o pipefail; pg_dump --no-owner --exclude-schema=cron -U supabase_admin postgres | sed -E '/CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;/d; /COMMENT ON EXTENSION pg_cron IS/d; /^(GRANT|REVOKE).* (cron\\.|SCHEMA cron|TABLE cron\\.)/d' | psql -v ON_ERROR_STOP=1 -U supabase_admin ${database}`]);
  command("docker", ["exec", databaseContainer, "psql", "-v", "ON_ERROR_STOP=1", "-U", "supabase_admin", "-d", database, "-c",
    "grant usage on schema auth to supabase_auth_admin; grant all privileges on all tables in schema auth to supabase_auth_admin; grant all privileges on all sequences in schema auth to supabase_auth_admin; grant execute on all functions in schema auth to supabase_auth_admin;"]);
  // Tables must transfer first: owned sequences inherit their parent's owner.
  // Catalog scan order is not stable when unrelated migrations add relations.
  command("docker", ["exec", databaseContainer, "psql", "-v", "ON_ERROR_STOP=1", "-U", "supabase_admin", "-d", database, "-c",
    "alter schema auth owner to supabase_auth_admin; do $$ declare item record; begin for item in select c.oid::regclass as name, c.relkind from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'auth' and c.relkind in ('r','S','v','m','f','p') order by case when c.relkind='S' then 1 else 0 end,c.oid loop execute format('alter %s %s owner to supabase_auth_admin', case item.relkind when 'S' then 'sequence' when 'v' then 'view' when 'm' then 'materialized view' when 'f' then 'foreign table' when 'p' then 'table' else 'table' end, item.name); end loop; for item in select p.oid::regprocedure as name from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'auth' loop execute format('alter function %s owner to supabase_auth_admin', item.name); end loop; end $$;"]);
  const migrationState = () => command("docker", ["exec", databaseContainer, "psql", "-X", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-U", "supabase_admin", "-d", database, "-c",
    "select (pg_get_constraintdef(c.oid) like '%atum.turn-room/2%')::text || '|' || exists(select 1 from information_schema.columns where table_schema='atum' and table_name='addressed_turn_jobs' and column_name='invocation_app_version_id')::text || '|' || exists(select 1 from information_schema.columns where table_schema='atum' and table_name='private_advisory_turn_jobs' and column_name='invocation_app_version_id')::text || '|' || exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='atum' and p.proname='load_app_memory_turn_context')::text from pg_constraint c join pg_class t on t.oid=c.conrelid join pg_namespace n on n.oid=t.relnamespace where n.nspname='atum' and t.relname='apps' and c.conname='apps_room_context_profile_check';"]).trim();
  if (migrationState() !== "true|true|true|true") {
    for (const migration of migrations) {
      command("docker", ["exec", "-i", databaseContainer, "psql", "-v", "ON_ERROR_STOP=1", "-U", "supabase_admin", "-d", database], {
        input: readFileSync(new URL(`../supabase/migrations/${migration}`, import.meta.url)),
      });
    }
  }
  if (migrationState() !== "true|true|true|true") throw new Error(`migration_state_invalid:${migrationState()}`);

  const authEnvironment = { ...authEnv, GOTRUE_DB_DATABASE_URL: replaceDatabase(authEnv.GOTRUE_DB_DATABASE_URL, database) };
  const restEnvironment = { ...restEnv, PGRST_DB_URI: replaceDatabase(restEnv.PGRST_DB_URI, database) };
  const authPort = await availablePort();
  const restPort = await availablePort();
  const authImage = command("docker", ["inspect", `supabase_auth_${projectId}`, "--format", "{{.Config.Image}}"] ).trim();
  const restImage = command("docker", ["inspect", `supabase_rest_${projectId}`, "--format", "{{.Config.Image}}"] ).trim();
  runContainer(authContainer, authImage, 9999, authPort, authEnvironment);
  runContainer(restContainer, restImage, 3000, restPort, restEnvironment);
  proxy = await startProxy(authPort, restPort);
  await waitFor(`${proxy.url}/auth/v1/health`, authContainer);
  await waitFor(`${proxy.url}/rest/v1/`, restContainer);

  const anonKey = jwt(authEnv.GOTRUE_JWT_SECRET, "anon");
  const serviceKey = jwt(authEnv.GOTRUE_JWT_SECRET, "service_role");
  const databaseUrl = `postgres://supabase_admin:${encodeURIComponent(dbEnv.POSTGRES_PASSWORD)}@127.0.0.1:${sourceDatabasePort}/${database}`;
  if (process.argv.includes("--shared-group")) {
    await run("node", ["tests/integration/shared-group-execution.mjs"], {
      cwd: repositoryRoot, stdio: "inherit",
      env: { ...process.env, CI_DATABASE_URL: databaseUrl, ATUM_APP_REGISTRATION_SEAM: "1" },
    });
  }
  await run("pnpm", ["--filter", "shell", "exec", "vitest", "run", "--config", "vitest.app-registration.config.ts"], {
    cwd: repositoryRoot,
    stdio: "inherit",
    env: {
      ...process.env,
      ATUM_APP_REGISTRATION_SEAM: "1",
      ATUM_APP_REGISTRATION_SEAM_API_URL: proxy.url,
      ATUM_APP_REGISTRATION_SEAM_ANON_KEY: anonKey,
      ATUM_APP_REGISTRATION_SEAM_SERVICE_ROLE_KEY: serviceKey,
      ATUM_APP_REGISTRATION_SEAM_DATABASE_URL: databaseUrl,
      ...(writeWire ? { ATUM_APP_REGISTRATION_SEAM_WRITE_WIRE: "1" } : {}),
    },
  });
  if (writeWire) {
    pinMobileNativeV15WireFixtures();
  }
  if (captureAdvisory) {
    await run("node", ["scripts/verify-private-advisory-sql-consumer.mjs", "--write"], {
      cwd: repositoryRoot,
      stdio: "inherit",
      env: { ...process.env, CI_DATABASE_URL: databaseUrl },
    });
  }
} finally {
  if (proxy) await new Promise((resolve) => proxy.server.close(resolve));
  for (const container of [authContainer, restContainer]) {
    try { command("docker", ["rm", "-f", container]); } catch { /* best-effort cleanup */ }
  }
  try {
    command("docker", ["exec", databaseContainer, "psql", "-U", "supabase_admin", "-d", "postgres", "-c",
      `select pg_terminate_backend(pid) from pg_stat_activity where datname = '${database}' and pid <> pg_backend_pid();`]);
    command("docker", ["exec", databaseContainer, "dropdb", "-U", "supabase_admin", database]);
  } catch { /* clone cleanup must not hide the test result */ }
}
