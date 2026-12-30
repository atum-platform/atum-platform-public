/**
 * Disposable PostgreSQL 17 fixture for the assembled app-bot proof.
 *
 * This is deliberately a replay of the platform's native-cloud setup instead
 * of a schema sketch: app-bot callers use 0185; the onboarding provider seam
 * may extend that same fixture through reviewed migrations 0258 and 0260, or the assembled 0290 ceiling.
 */
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createServer } from "node:net";
import { Pool } from "pg";

const defaultPgBin = "/opt/homebrew/opt/postgresql@17/bin";

function command(bin, args, options = {}) {
  return execFileSync(bin, args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], ...options });
}

function migrationFiles(platform, maximum) {
  return readdirSync(join(platform, "supabase", "migrations"))
    .filter(name => /^\d{4}_.+\.sql$/u.test(name) && name.slice(0, 4) <= maximum)
    .sort((left, right) => left.localeCompare(right))
    .map(name => join(platform, "supabase", "migrations", name));
}

async function availableLoopbackPort() {
  const server = createServer();
  await new Promise((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve));
  const address = server.address();
  const port = typeof address === "object" && address ? address.port : 0;
  await new Promise(resolve => server.close(resolve));
  if (!Number.isInteger(port) || port < 1) throw new Error("native_app_bot_pg_port_unavailable");
  return port;
}

/**
 * Starts an isolated PG17 cluster with the complete platform migration chain.
 * The owner must call `close`; cleanup removes only the mkdtemp-owned folder.
 */
export async function startNativeAppBotsPostgres({
  platform = process.cwd(),
  pgBin = process.env.POSTGRES17_BIN ?? defaultPgBin,
  port,
  maximum = "0185",
} = {}) {
  for (const executable of ["initdb", "pg_ctl", "psql"]) {
    if (!existsSync(join(pgBin, executable))) throw new Error(`native_app_bot_pg17_missing:${executable}`);
  }
  if (!/^\d{4}$/u.test(maximum) || !["0185", "0258", "0260", "0290"].includes(maximum))
    throw new Error("native_app_bot_pg18_5_required");
  const root = mkdtempSync(join(tmpdir(), "atum-app-bots-native-"));
  const data = join(root, "data");
  const actualPort = Number.isInteger(port) && port > 0 ? port : await availableLoopbackPort();
  let started = false;
  try {
    command(join(pgBin, "initdb"), ["-D", data, "-A", "trust", "--no-locale", "-E", "UTF8", "-U", "postgres"], { env: { ...process.env, LC_ALL: "C" } });
    // `-l` keeps the daemon from inheriting execFileSync's captured pipes;
    // without it the synchronous pg_ctl caller waits forever for those pipes.
    command(join(pgBin, "pg_ctl"), ["-D", data, "-l", join(root, "postgres.log"), "-o", `-h 127.0.0.1 -p ${actualPort} -c timezone=UTC`, "-w", "start"], { env: { ...process.env, LC_ALL: "C" } });
    started = true;
    const configured = command(join(pgBin, "psql"), ["-X", "-q", "-At", "-h", "127.0.0.1", "-p", String(actualPort), "-U", "postgres", "-d", "postgres", "-c", "show port"], { env: { ...process.env, LC_ALL: "C" } }).trim();
    const resolvedPort = Number(configured);
    if (!Number.isInteger(resolvedPort) || resolvedPort < 1) throw new Error("native_app_bot_pg_port_unknown");
    const psql = ["-X", "-q", "-h", "127.0.0.1", "-p", String(resolvedPort), "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1"];
    command(join(pgBin, "psql"), [...psql, "-f", join(platform, "scripts", "cloud-native-bootstrap.sql")], { env: { ...process.env, LC_ALL: "C" } });
    let count = 0;
    for (const source of migrationFiles(platform, maximum)) {
      let migration = source;
      if (source.endsWith("/0013_specialist_turn_dispatch.sql")) {
        migration = join(root, "0013_specialist_turn_dispatch.sql");
        writeFileSync(migration, readFileSync(source, "utf8")
          .replace(/^create extension if not exists pg_net .*\n/gmu, "")
          .replace(/^create extension if not exists pg_cron;\n/gmu, ""));
      }
      command(join(pgBin, "psql"), [...psql, "-1", "-f", migration], { env: { ...process.env, LC_ALL: "C" } });
      count += 1;
    }
    const database = { host: "127.0.0.1", port: resolvedPort, user: "postgres", database: "postgres" };
    const pool = new Pool(database);
    await pool.query("select atum.app_bot_turns_unresolved()");
    let closed = false;
    return {
      root,
      data,
      port: resolvedPort,
      migrations: count,
      database,
      pool,
      async close() {
        if (closed) return;
        closed = true;
        await pool.end().catch(() => undefined);
        command(join(pgBin, "pg_ctl"), ["-D", data, "-m", "immediate", "stop"], { env: { ...process.env, LC_ALL: "C" } });
        rmSync(root, { recursive: true, force: true });
      },
    };
  } catch (error) {
    if (started) {
      try { command(join(pgBin, "pg_ctl"), ["-D", data, "-m", "immediate", "stop"], { env: { ...process.env, LC_ALL: "C" } }); } catch { /* best effort cleanup */ }
    }
    rmSync(root, { recursive: true, force: true });
    throw error;
  }
}
