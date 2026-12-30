import assert from "node:assert/strict";
import test from "node:test";
import {
  ADMIN_REPORT_FUNCTIONS,
  adminToolLinks,
  loadAdminDashboard,
  resetAdminDashboardCache,
  type AdminRpcClient,
} from "./admin-dashboard.ts";

function client(handler: (fn: string, args: Record<string, unknown>) => { data: unknown; error: unknown } | Promise<never>) {
  const calls: { schema: string; fn: string; args: Record<string, unknown> }[] = [];
  const rpcClient: AdminRpcClient = {
    schema: (schema) => ({
      rpc: async (fn, args) => {
        calls.push({ schema, fn, args });
        return handler(fn, args);
      },
    }),
  };
  return { rpcClient, calls };
}

test("loads every section from the atum report functions", async () => {
  resetAdminDashboardCache();
  const { rpcClient, calls } = client((fn) => ({ data: { fn }, error: null }));
  const dashboard = await loadAdminDashboard(rpcClient, { now: () => 1_000 });
  assert.deepEqual(calls.map((call) => call.fn).sort(), Object.values(ADMIN_REPORT_FUNCTIONS).sort());
  assert.ok(calls.every((call) => call.schema === "atum"));
  assert.equal(calls.find((call) => call.fn === "admin_report_activity")?.args.p_limit, 50);
  assert.equal(calls.find((call) => call.fn === "admin_report_users")?.args.p_days, 14);
  assert.equal(dashboard.users.ok, true);
  assert.equal(dashboard.generatedAt, new Date(1_000).toISOString());
});

test("serves a complete result from cache for 60 s, then reloads", async () => {
  resetAdminDashboardCache();
  const { rpcClient, calls } = client(() => ({ data: {}, error: null }));
  let clock = 10_000;
  await loadAdminDashboard(rpcClient, { now: () => clock });
  clock += 59_000;
  await loadAdminDashboard(rpcClient, { now: () => clock });
  assert.equal(calls.length, 6);
  clock += 2_000;
  await loadAdminDashboard(rpcClient, { now: () => clock });
  assert.equal(calls.length, 12);
});

test("a failing section is unavailable, never leaks the error, and is not cached", async () => {
  resetAdminDashboardCache();
  let fail = true;
  const { rpcClient, calls } = client((fn) => {
    if (fail && fn === "admin_report_money") return { data: null, error: { message: "relation atum_private.secret does not exist" } };
    if (fail && fn === "admin_report_apps") return Promise.reject(new Error("boom"));
    return { data: {}, error: null };
  });
  const first = await loadAdminDashboard(rpcClient, { now: () => 5 });
  assert.deepEqual(first.money, { ok: false });
  assert.deepEqual(first.apps, { ok: false });
  assert.equal(first.users.ok, true);
  assert.doesNotMatch(JSON.stringify(first), /secret|boom/);
  fail = false;
  const second = await loadAdminDashboard(rpcClient, { now: () => 6 });
  assert.equal(second.money.ok, true);
  assert.equal(calls.length, 12);
});

test("tool links default to console landing pages and accept only https overrides", () => {
  const defaults = adminToolLinks({});
  assert.match(defaults.sentry, /^https:\/\/sentry\.io\//);
  assert.match(defaults.cloudwatch, /ap-southeast-1/);
  const custom = adminToolLinks({
    ATUM_ADMIN_SENTRY_URL: "https://sentry.io/organizations/atum/issues/",
    ATUM_ADMIN_POSTHOG_URL: "http://insecure.example/",
    ATUM_ADMIN_CLOUDWATCH_URL: "javascript:alert(1)",
  });
  assert.equal(custom.sentry, "https://sentry.io/organizations/atum/issues/");
  assert.equal(custom.posthog, defaults.posthog);
  assert.equal(custom.cloudwatch, defaults.cloudwatch);
});
