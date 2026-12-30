import { execFileSync, spawnSync } from "node:child_process";
import { resolve } from "node:path";

const root = resolve(import.meta.dirname, "..");
const workdir = process.env.SUPABASE_TEST_WORKDIR;
const args = ["status", "-o", "env", ...(workdir ? ["--workdir", workdir] : [])];
const raw = execFileSync("supabase", args, {
  cwd: root,
  encoding: "utf8",
  stdio: ["ignore", "pipe", "ignore"],
});
const local = Object.fromEntries(raw.trim().split("\n").flatMap((line) => {
  const separator = line.indexOf("=");
  if (separator < 1) return [];
  const key = line.slice(0, separator);
  let value = line.slice(separator + 1);
  if (value.startsWith('"') && value.endsWith('"')) value = JSON.parse(value);
  return [[key, value]];
}));

for (const key of ["API_URL", "ANON_KEY", "SERVICE_ROLE_KEY", "JWT_SECRET", "DB_URL"]) {
  if (!local[key]) throw new Error(`Local Supabase did not expose ${key}`);
}
if (!/^http:\/\/(127\.0\.0\.1|localhost):/u.test(local.API_URL)
  || !/^postgresql:\/\/postgres:postgres@(127\.0\.0\.1|localhost):/u.test(local.DB_URL)) {
  throw new Error("Account-membership seam is restricted to the local Supabase stack");
}

const result = spawnSync("pnpm", [
  "--filter", "shell", "exec", "vitest", "run",
  "--config", "vitest.account-membership-seam.config.ts", "--reporter=verbose",
], {
  cwd: root,
  env: {
    ...process.env,
    NEXT_PUBLIC_SUPABASE_URL: local.API_URL,
    NEXT_PUBLIC_SUPABASE_ANON_KEY: local.ANON_KEY,
    SUPABASE_SERVICE_ROLE_KEY: local.SERVICE_ROLE_KEY,
    ATUM_TEST_JWT_SECRET: local.JWT_SECRET,
    ATUM_TEST_DATABASE_URL: local.DB_URL,
  },
  stdio: "inherit",
});

if (result.status !== 0) process.exit(result.status ?? 1);
process.stdout.write("ACCOUNT_MEMBERSHIP_BYTE_SEAM_OK carriage=typescript_hmac->postgrest_rpc->postgres_bytea bytes=32 access=self_jwt->postgrest_rpc rls=active_row->inactive_empty\n");
