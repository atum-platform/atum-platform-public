#!/usr/bin/env node
/**
 * Disposable local-Supabase runner for the Slice 2 catalog About + app_manage
 * wire capture and verification seam (lane L2). Kept separate from
 * scripts/run-app-registration-seam.mjs (owned by L1).
 *
 * Usage (on a host with running local Supabase / Docker, e.g. Mac mini or CI):
 *   node scripts/run-app-manage-wire-seam.mjs --write   # capture raw wire fixtures + re-pin packs
 *   node scripts/run-app-manage-wire-seam.mjs           # verify live bytes & pack digests (fail-closed)
 */
import { execFileSync, spawn } from "node:child_process";
import { createHmac, randomUUID } from "node:crypto";
import { writeFileSync } from "node:fs";
import { createServer, request as httpRequest } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repositoryRoot = fileURLToPath(new URL("..", import.meta.url));
const PACK_DIRS = ["spec/app-catalog/v1.2", "spec/app-manage/v1"];

function command(file, args, options = {}) {
  return execFileSync(file, args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], ...options });
}

function run(file, args, options) {
  return new Promise((resolvePromise, reject) => {
    const child = spawn(file, args, options);
    child.once("error", reject);
    child.once("exit", (code, signal) => {
      if (code === 0) resolvePromise();
      else reject(new Error(`app_manage_wire_seam_failed:${code ?? signal ?? "unknown"}`));
    });
  });
}

export function parseSupabaseStatusEnv(raw) {
  return Object.fromEntries(raw.trim().split("\n").flatMap((line) => {
    const separator = line.indexOf("=");
    if (separator < 1) return [];
    let value = line.slice(separator + 1);
    if (value.startsWith('"') && value.endsWith('"')) value = JSON.parse(value);
    return [[line.slice(0, separator), value]];
  }));
}

export function resolveSeamSupabaseTarget(
  env = process.env,
  readStatus = (workdir) => parseSupabaseStatusEnv(
    command("supabase", ["status", "-o", "env", "--workdir", workdir], { cwd: repositoryRoot }),
  ),
) {
  const ciWorkdir = env.SUPABASE_TEST_WORKDIR;
  const ciProjectId = env.CI_SUPABASE_PROJECT_ID;
  if (Boolean(ciWorkdir) !== Boolean(ciProjectId)) {
    throw new Error("ci_supabase_environment_incomplete");
  }
  const ci = Boolean(ciWorkdir && ciProjectId);
  const projectId = ci ? ciProjectId : "atum-chat";
  const status = ci ? readStatus(ciWorkdir) : null;
  const sourceDatabasePort = ci ? new URL(status?.DB_URL ?? "").port : "55322";
  if (!sourceDatabasePort) {
    throw new Error("source_database_port_unavailable");
  }
  return {
    ci,
    ciWorkdir: ci ? ciWorkdir : null,
    projectId,
    databaseContainer: `supabase_db_${projectId}`,
    network: `supabase_network_${projectId}`,
    sourceDatabasePort,
  };
}

function inspectEnv(container) {
  const entries = JSON.parse(command("docker", ["inspect", container, "--format", "{{json .Config.Env}}"]).trim());
  return Object.fromEntries(entries.map((entry) => {
    const index = entry.indexOf("=");
    return [entry.slice(0, index), entry.slice(index + 1)];
  }));
}

export function replaceDatabase(connection, name) {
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
  return await new Promise((resolvePort, reject) => {
    const listener = createServer();
    listener.once("error", reject);
    listener.listen(0, "127.0.0.1", () => {
      const address = listener.address();
      if (!address || typeof address === "string") return reject(new Error("port_allocation_failed"));
      listener.close(() => resolvePort(address.port));
    });
  });
}

function containerLogs(name) {
  let logs = "";
  try {
    logs = command("docker", ["logs", "--tail", "20", name]);
  } catch (error) {
    logs = error instanceof Error && "stderr" in error ? String(error.stderr ?? "") : "";
  }
  return logs
    .replaceAll(/postgres(?:ql)?:\/\/[^@\s]+@/gu, "postgres://[redacted]@")
    .replaceAll(/(password|secret|token)=\S+/giu, "$1=[redacted]")
    .slice(-2_000);
}

function startProxy(restPort) {
  const server = createServer((incoming, outgoing) => {
    const path = incoming.url ?? "/";
    if (!path.startsWith("/rest/v1/")) {
      outgoing.writeHead(404).end();
      return;
    }
    const targetPath = path.slice("/rest/v1".length) || "/";
    const upstream = httpRequest({
      host: "127.0.0.1",
      port: restPort,
      method: incoming.method,
      path: targetPath,
      headers: incoming.headers,
    }, (response) => {
      outgoing.writeHead(response.statusCode ?? 502, response.headers);
      response.pipe(outgoing);
    });
    upstream.once("error", () => outgoing.writeHead(502).end());
    incoming.pipe(upstream);
  });
  return new Promise((resolveProxy, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      if (!address || typeof address === "string") return reject(new Error("proxy_address_missing"));
      resolveProxy({ server, url: `http://127.0.0.1:${address.port}` });
    });
  });
}

async function waitFor(url, container) {
  for (let attempt = 0; attempt < 50; attempt += 1) {
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(1_000) });
      if (response.status < 500) return;
    } catch {
      // Container startup races the first probe.
    }
    if (container) {
      const state = JSON.parse(command("docker", ["inspect", container, "--format", "{{json .State}}"]));
      if (!state.Running) {
        throw new Error(`disposable_service_unavailable:${container}:exit_${state.ExitCode}:error_${state.Error ?? "none"}:${containerLogs(container)}`);
      }
    }
    await new Promise((resolveWait) => setTimeout(resolveWait, 100));
  }
  throw new Error("disposable_postgrest_not_ready");
}

function pinAndVerifyPacks() {
  for (const packDir of PACK_DIRS) {
    const digest = command("python3", ["spec/_tools/contract_pack.py", "--print-digest", packDir], {
      cwd: repositoryRoot,
    }).trim();
    if (!/^[0-9a-f]{64}$/u.test(digest)) {
      throw new Error(`unexpected_pack_digest:${packDir}:${digest}`);
    }
    writeFileSync(resolve(repositoryRoot, packDir, "PINNED-SHA256"), `${digest}\n`, "utf8");
  }
  command("python3", ["spec/_tools/contract_pack.py", ...PACK_DIRS], { cwd: repositoryRoot });
  command("node", ["spec/_tools/contract_pack.mjs", ...PACK_DIRS], { cwd: repositoryRoot });
}

async function main() {
  const writeMode = process.argv.includes("--write");
  const target = resolveSeamSupabaseTarget(process.env);
  const { projectId, databaseContainer, network, sourceDatabasePort } = target;
  const runId = randomUUID().replaceAll("-", "").slice(0, 16);
  const database = `atum_appmanage_${runId}`;
  const restContainer = `atum-appmanage-rest-${runId}`;

  let proxy;
  try {
    const dbEnv = inspectEnv(databaseContainer);
    const authEnv = inspectEnv(`supabase_auth_${projectId}`);
    const restEnv = inspectEnv(`supabase_rest_${projectId}`);
    if (!dbEnv.POSTGRES_PASSWORD || !authEnv.GOTRUE_JWT_SECRET || !restEnv.PGRST_DB_URI) {
      throw new Error("local_supabase_environment_incomplete");
    }

    command("docker", ["exec", databaseContainer, "createdb", "-U", "supabase_admin", database]);
    command("docker", ["exec", databaseContainer, "sh", "-lc",
      `set -o pipefail; pg_dump --no-owner --exclude-schema=cron -U supabase_admin postgres | sed -E '/CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;/d; /COMMENT ON EXTENSION pg_cron IS/d; /^(GRANT|REVOKE).* (cron\\.|SCHEMA cron|TABLE cron\\.)/d' | psql -v ON_ERROR_STOP=1 -U supabase_admin ${database}`]);

    const restPort = await availablePort();
    const restImage = command("docker", ["inspect", `supabase_rest_${projectId}`, "--format", "{{.Config.Image}}"]).trim();
    const restArgs = [
      "run", "-d", "--pull", "never", "--name", restContainer, "--network", network,
      "--label", "atum.app-manage-wire-seam=true", "-p", `127.0.0.1:${restPort}:3000`,
    ];
    for (const [key, value] of Object.entries({ ...restEnv, PGRST_DB_URI: replaceDatabase(restEnv.PGRST_DB_URI, database) })) {
      restArgs.push("-e", `${key}=${value}`);
    }
    restArgs.push(restImage);
    command("docker", restArgs);
    const restState = JSON.parse(command("docker", ["inspect", restContainer, "--format", "{{json .State}}"]));
    if (!restState.Running) {
      throw new Error(`disposable_container_exited:${restContainer}:exit_${restState.ExitCode}:error_${restState.Error ?? "none"}:${containerLogs(restContainer)}`);
    }
    proxy = await startProxy(restPort);
    await waitFor(`${proxy.url}/rest/v1/`, restContainer);

    const serviceKey = jwt(authEnv.GOTRUE_JWT_SECRET, "service_role");
    const databaseUrl = `postgres://supabase_admin:${encodeURIComponent(dbEnv.POSTGRES_PASSWORD)}@127.0.0.1:${sourceDatabasePort}/${database}`;
    await run("pnpm", ["--filter", "shell", "exec", "vitest", "run", "--config", "vitest.app-manage-wire.config.ts"], {
      cwd: repositoryRoot,
      stdio: "inherit",
      env: {
        ...process.env,
        ATUM_APP_MANAGE_WIRE_SEAM: "1",
        ...(writeMode ? { ATUM_APP_MANAGE_WIRE_WRITE: "1" } : {}),
        ATUM_APP_MANAGE_WIRE_API_URL: proxy.url,
        ATUM_APP_MANAGE_WIRE_SERVICE_ROLE_KEY: serviceKey,
        ATUM_APP_MANAGE_WIRE_DATABASE_URL: databaseUrl,
      },
    });
    if (writeMode) {
      pinAndVerifyPacks();
    }
  } finally {
    if (proxy) await new Promise((resolveClose) => proxy.server.close(resolveClose));
    try { command("docker", ["rm", "-f", restContainer]); } catch { /* best-effort cleanup */ }
    try {
      command("docker", ["exec", databaseContainer, "psql", "-U", "supabase_admin", "-d", "postgres", "-c",
        `select pg_terminate_backend(pid) from pg_stat_activity where datname = '${database}' and pid <> pg_backend_pid();`]);
      command("docker", ["exec", databaseContainer, "dropdb", "-U", "supabase_admin", database]);
    } catch { /* best-effort cleanup */ }
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  await main();
}
