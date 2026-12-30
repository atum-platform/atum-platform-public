import assert from "node:assert/strict";
import test from "node:test";

import { COMPANY_SPACE_MANAGER_ROLE, COMPANY_SPACE_VIEWER_ROLE } from "../src/company-space.ts";
import { driveProvisionConfig, runOneCompanySpaceProvisioning } from "../src/provision.ts";

const COMPANY = "71000000-0000-4000-8000-000000000004";
const EVENT = "71000000-0000-4000-8000-000000000008";
const LEASE = "71000000-0000-4000-8000-000000000009";
const ADMIN = "71000000-0000-4000-8000-000000000005";
const MEMBER = "71000000-0000-4000-8000-000000000006";
const work = {
  schemaVersion: 1, id: EVENT, leaseToken: LEASE, action: "provision", companyId: COMPANY,
  companyGeneration: 4, spaceGeneration: 1, displayName: "Anka", spaceAlias: `project/atum-company-${COMPANY}`,
  members: [
    { principal: ADMIN, opencloudUserId: "manager-user" },
    { principal: MEMBER, opencloudUserId: "member-user" },
  ],
};
const space = { id: "storage-users-1$space", name: "Anka · Attachments", alias: work.spaceAlias,
  quotaBytes: 1_073_741_824, rootResource: { storage: "storage-users-1", space: "space", opaque: "space" } };

function config(enabled = true) {
  return driveProvisionConfig({
    ATUM_DRIVE_MAS_ISSUER: "https://issuer.test/", ATUM_DRIVE_GRAPH_ORIGIN: "http://127.0.0.1:9120/",
    ATUM_DRIVE_CS3_GATEWAY_URL: "http://127.0.0.1:9142/", ATUM_DRIVE_SERVICE_ACCOUNT_ID: "service-user",
    ATUM_DRIVE_SERVICE_ACCOUNT_SECRET: "secret", ATUM_DRIVE_MACHINE_AUTH_KEY: "machine",
    ATUM_DRIVE_SUPABASE_URL: "http://platform.test/", ATUM_DRIVE_SUPABASE_SERVICE_ROLE_KEY: "service-key",
    ...(enabled ? { ATUM_DRIVE_COMPANY_SPACE_QUOTA_BYTES: String(space.quotaBytes),
      ATUM_DRIVE_COMPANY_FILES_PORT: "21891", ATUM_DRIVE_OPENCLOUD_TRANSFER_ORIGIN: "http://127.0.0.1:9140/",
      ATUM_DRIVE_COMPANY_CUSTODIAN_USERNAME: "ATUMDRIVECUSTODIAN",
      ATUM_DRIVE_GRAPH_APPLICATION_ID: "71000000-0000-4000-8000-00000000a001" } : {}),
  }, { allowInsecureTransport: true });
}

function fixture(options: {
  guard?: unknown;
  binding?: "matching-reordered" | "mismatch";
} = {}) {
  const rpcCalls: Array<{ name: string; body: any }> = [];
  const memberCalls: unknown[][] = [];
  const spaceCalls: unknown[][] = [];
  let claim = true;
  const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
    const name = new URL(String(input)).pathname.split("/").at(-1)!;
    const body = JSON.parse(String(init?.body ?? "{}"));
    rpcCalls.push({ name, body });
    const claimed = options.binding ? { ...work, action: "reconcile", spaceId: space.id,
      rootResource: options.binding === "matching-reordered"
        ? { opaque: space.rootResource.opaque, storage: space.rootResource.storage, space: space.rootResource.space }
        : space.rootResource,
      quotaBytes: space.quotaBytes } : work;
    const value = name === "company_drive_space_claim" ? (claim ? (claim = false, claimed) : null)
      : name === "company_drive_space_guard" ? (options.guard === undefined ? work : options.guard)
        : name === "company_drive_space_settle" ? true : null;
    return new Response(JSON.stringify(value), { status: 200, headers: { "content-type": "application/json" } });
  }) as typeof fetch;
  const sessionFactory = async (_config: unknown, guard: () => Promise<void>) => ({
    reconcileSpace: async (...args: unknown[]) => {
      await guard();
      spaceCalls.push(args);
      return options.binding === "mismatch" ? { ...space, id: "storage-users-1$other" } : space;
    },
    permissions: async () => {
      await guard();
      return [
        { id: "manager", roles: [COMPANY_SPACE_MANAGER_ROLE], userIds: ["custodian-user"] },
        { id: "stale", roles: [COMPANY_SPACE_VIEWER_ROLE], userIds: ["departed-user"] },
      ];
    },
    custodianId: "custodian-user",
    reconcileMember: async (...args: unknown[]) => { await guard(); memberCalls.push(args); },
  });
  return { request, rpcCalls, memberCalls, spaceCalls, sessionFactory };
}

test("company Space worker is dormant until its independent host switch provides a quota", async () => {
  const f = fixture();
  assert.equal(await runOneCompanySpaceProvisioning(config(false), f.request, f.sessionFactory as any), "idle");
  assert.deepEqual(f.rpcCalls, []);
});

test("one fenced work item reconciles stale and current viewers before exact settle", async () => {
  const f = fixture();
  assert.equal(await runOneCompanySpaceProvisioning(config(), f.request, f.sessionFactory as any), "complete");
  assert.deepEqual(f.memberCalls, [
    [space.id, "departed-user", null],
    [space.id, "manager-user", COMPANY_SPACE_VIEWER_ROLE],
    [space.id, "member-user", COMPANY_SPACE_VIEWER_ROLE],
  ]);
  assert.deepEqual(f.spaceCalls, [[COMPANY, "Anka"]]);
  assert.equal(f.rpcCalls[0]!.name, "company_drive_space_claim");
  assert.equal(f.rpcCalls.filter(call => call.name === "company_drive_space_guard").length, 6);
  assert.equal(f.rpcCalls.at(-1)!.name, "company_drive_space_settle");
  assert.deepEqual(f.rpcCalls.at(-1)!.body, {
    p_id: EVENT, p_lease_token: LEASE, p_result: "complete", p_error_code: null,
    p_space_id: space.id, p_root_resource: space.rootResource, p_quota_bytes: space.quotaBytes,
    p_member_principals: [ADMIN, MEMBER],
  });
});

test("provider binding mismatch blocks without mutating membership", async () => {
  const f = fixture({ binding: "mismatch" });
  assert.equal(await runOneCompanySpaceProvisioning(config(), f.request, f.sessionFactory as any), "blocked");
  assert.deepEqual(f.memberCalls, []);
  assert.equal(f.rpcCalls.at(-1)!.body.p_result, "blocked");
  assert.equal(f.rpcCalls.at(-1)!.body.p_error_code, "company_space_binding_mismatch");
});

test("an existing jsonb binding matches by value when its object keys arrive reordered", async () => {
  const f = fixture({ binding: "matching-reordered" });
  assert.equal(await runOneCompanySpaceProvisioning(config(), f.request, f.sessionFactory as any), "complete");
  assert.equal(f.rpcCalls.at(-1)!.body.p_result, "complete");
});

test("authority loss retries and never settles provider success", async () => {
  const f = fixture({ guard: null });
  assert.equal(await runOneCompanySpaceProvisioning(config(), f.request, f.sessionFactory as any), "retry");
  assert.equal(f.rpcCalls.at(-1)!.body.p_result, "retry");
  assert.equal(f.rpcCalls.at(-1)!.body.p_error_code, "company_space_authority_changed");
});
