import { execFileSync, spawnSync } from "node:child_process";
import { randomInt } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { fileURLToPath } from "node:url";
import { createClient } from "@supabase/supabase-js";

const shellDir = fileURLToPath(new URL("../../", import.meta.url));
const repositoryRoot = fileURLToPath(new URL("../../../../", import.meta.url));
const nextEnvPath = fileURLToPath(new URL("../../next-env.d.ts", import.meta.url));
const nextEnvBeforeE2e = readFileSync(nextEnvPath, "utf8");
const supabaseWorkdir = process.env.SUPABASE_TEST_WORKDIR;
const withSupabaseWorkdir = (args) => [...args, ...(supabaseWorkdir ? ["--workdir", supabaseWorkdir] : [])];

function requestedPort(name) {
  const value = process.env[name];
  if (value === undefined || value === "") return undefined;
  if (!/^\d+$/.test(value)) {
    throw new Error(`${name} must contain only decimal digits`);
  }
  const port = Number(value);
  if (!Number.isInteger(port) || port < 1 || port > 65_535) {
    throw new Error(`${name} must be an integer from 1 through 65535`);
  }
  return port;
}

function openPortReservation(port) {
  return new Promise((resolve, reject) => {
    const server = createServer();
    server.unref();
    server.on("connection", (socket) => socket.destroy());
    server.once("error", reject);
    server.listen({ host: "127.0.0.1", port, exclusive: true }, () => {
      server.removeListener("error", reject);
      server.on("error", () => {});
      const address = server.address();
      if (!address || typeof address === "string") {
        server.close();
        reject(new Error(`Could not reserve loopback port ${port}`));
        return;
      }
      resolve({
        port: address.port,
        release: () => new Promise((releaseResolve, releaseReject) => {
          server.close((error) => error ? releaseReject(error) : releaseResolve());
          server.closeAllConnections?.();
        }),
      });
    });
  });
}

async function reservePort(name) {
  const requested = requestedPort(name);
  if (requested !== undefined) return openPortReservation(requested);

  for (let attempt = 1; attempt <= 100; attempt += 1) {
    const candidate = randomInt(20_000, 30_000);
    try {
      return await openPortReservation(candidate);
    } catch (error) {
      if (error?.code !== "EADDRINUSE") throw error;
    }
  }
  throw new Error(`Could not allocate ${name} from the non-ephemeral E2E port range`);
}
let started = false;
for (let attempt = 1; attempt <= 30; attempt += 1) {
  const start = spawnSync("supabase", withSupabaseWorkdir(["start"]), {
    cwd: repositoryRoot,
    env: process.env,
    stdio: attempt === 30 ? "inherit" : "ignore",
  });
  if (start.status === 0) {
    started = true;
    break;
  }
  await new Promise((resolve) => setTimeout(resolve, 1_000));
}
if (!started) process.exit(1);
let localStatus = "";
for (let attempt = 1; attempt <= 30; attempt += 1) {
  try {
    const output = execFileSync("supabase", withSupabaseWorkdir(["status", "-o", "env"]), {
      cwd: repositoryRoot,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
    if (/^API_URL=/m.test(output)) {
      localStatus = output;
      break;
    }
  } catch {
    if (attempt < 30) await new Promise((resolve) => setTimeout(resolve, 1_000));
  }
}
if (!localStatus) throw new Error("Local Supabase did not become ready for E2E");
const local = Object.fromEntries(localStatus.trim().split("\n").map((line) => {
  const separator = line.indexOf("=");
  const key = line.slice(0, separator);
  let value = line.slice(separator + 1);
  if (value.startsWith('"') && value.endsWith('"')) value = JSON.parse(value);
  return [key, value];
}));

for (const key of ["API_URL", "ANON_KEY", "SERVICE_ROLE_KEY", "DB_URL"]) {
  if (!local[key]) throw new Error(`Local Supabase did not expose ${key}`);
}

const realtime = createClient(local.API_URL, local.ANON_KEY, {
  auth: { autoRefreshToken: false, persistSession: false },
  realtime: { timeout: 10_000 },
});
const realtimeChannel = realtime.channel(`atum-e2e-preflight-${crypto.randomUUID()}`);
const realtimeReady = await new Promise((resolve) => {
  const timeout = setTimeout(() => resolve(false), 15_000);
  realtimeChannel.subscribe((status) => {
    if (status === "SUBSCRIBED") {
      clearTimeout(timeout);
      resolve(true);
    } else if (status === "CHANNEL_ERROR" || status === "TIMED_OUT" || status === "CLOSED") {
      clearTimeout(timeout);
      resolve(false);
    }
  });
});
await realtime.removeChannel(realtimeChannel).catch(() => undefined);
realtime.realtime.disconnect();
if (!realtimeReady) {
  throw new Error("Local Supabase Realtime is unavailable; start E2E with the realtime service enabled");
}

let seeded = false;
for (let attempt = 1; attempt <= 3; attempt += 1) {
  const seed = spawnSync("pnpm", ["seed:integration"], {
    cwd: repositoryRoot,
    env: process.env,
    stdio: "inherit",
  });
  if (seed.status === 0) {
    seeded = true;
    break;
  }
  if (attempt < 3) await new Promise((resolve) => setTimeout(resolve, attempt * 1_000));
}
if (!seeded) process.exit(1);

let authReady = false;
let workspaceOwnerId;
for (let attempt = 1; attempt <= 30; attempt += 1) {
  try {
    const response = await fetch(`${local.API_URL}/auth/v1/token?grant_type=password`, {
      method: "POST",
      headers: { apikey: local.ANON_KEY, "content-type": "application/json" },
      body: JSON.stringify({
        email: "atum-alice@example.test",
        password: "Atum-test-alice-2026!",
      }),
    });
    if (response.ok) {
      workspaceOwnerId = (await response.json()).user.id;
      authReady = true;
      break;
    }
  } catch {
    // Local GoTrue can briefly restart after a database reset; retry below.
  }
  await new Promise((resolve) => setTimeout(resolve, 1_000));
}
if (!authReady) throw new Error("Local Supabase Auth did not become ready for E2E");

const moonReservation = await reservePort("ATUM_E2E_MOON_PORT");
let shellReservation;
try {
  shellReservation = await reservePort("ATUM_E2E_SHELL_PORT");
} catch (error) {
  await moonReservation.release().catch(() => undefined);
  throw error;
}
const moonPort = moonReservation.port;
const shellPort = shellReservation.port;
await Promise.all([moonReservation.release(), shellReservation.release()]);
console.log(`E2E_PORTS moon=${moonPort} shell=${shellPort}`);

const environment = {
  ...process.env,
  NEXT_PUBLIC_SUPABASE_URL: local.API_URL,
  NEXT_PUBLIC_SUPABASE_ANON_KEY: local.ANON_KEY,
  SUPABASE_SERVICE_ROLE_KEY: local.SERVICE_ROLE_KEY,
  SUPABASE_DB_URL: local.DB_URL,
  ATUM_E2E_MOON_PORT: String(moonPort),
  ATUM_E2E_SHELL_PORT: String(shellPort),
  ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({
    moon: { platform_to_app: ["moon-action-workspace-e2e-token"] },
  }),
  ATUM_CLAIM_REDEMPTION_URL: "https://atum.example.test/link/claim",
  ATUM_CLAIM_BINDING_KEY: Buffer.alloc(32, 7).toString("base64url"),
  ATUM_ACCOUNT_MEMBERSHIP_ENABLED: "true",
  ATUM_IDENTIFIER_FINGERPRINT_KEY: Buffer.alloc(32, 8).toString("base64url"),
};
// The workspace stub uses the same approved registration/runtime authority as
// real providers. Retired per-app base-URL environment switches are not a test
// bypass. Both database and provider are confined to local integration fixtures.
const registrationRows = JSON.parse(readFileSync(new URL("../../src/lib/app-registrations.json", import.meta.url), "utf8"));
environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify(registrationRows);
const declaration = JSON.parse(execFileSync(process.execPath, [
  "--conditions=react-server", "--experimental-strip-types", "scripts/app-registration.mjs", "moon",
], { cwd: repositoryRoot, env: environment, encoding: "utf8" }).trim());
const { registerWorkspaceProvider } = await import("./register-provider.ts");
registerWorkspaceProvider({
  databaseUrl: local.DB_URL, ownerId: workspaceOwnerId,
  appId: declaration.app_id, manifestDigest: declaration.manifest_digest,
  baseUrl: `http://127.0.0.1:${moonPort}`, token: "moon-action-workspace-e2e-token",
});
const forwardedArguments = process.argv.slice(2);
if (forwardedArguments[0] === "--") forwardedArguments.shift();
const result = spawnSync("pnpm", ["exec", "playwright", "test", ...forwardedArguments], {
  cwd: shellDir,
  env: environment,
  stdio: "inherit",
});
// Next rewrites this generated reference to the isolated E2E dist directory.
// Restore the developer/build reference so tests do not dirty the worktree.
if (readFileSync(nextEnvPath, "utf8") !== nextEnvBeforeE2e) {
  writeFileSync(nextEnvPath, nextEnvBeforeE2e);
}
process.exit(result.status ?? 1);
