import assert from "node:assert/strict";
import test from "node:test";

import {
  COMPANY_SPACE_EDITOR_ROLE,
  COMPANY_SPACE_VIEWER_ROLE,
  CompanySpaceError,
  companySpaceSession,
  type CompanySpaceConfig,
} from "../src/company-space.ts";

const COMPANY = "71000000-0000-4000-8000-000000000004";
const SPACE = "storage-users-1$71000000-0000-4000-8000-000000000099";
const USER = "71000000-0000-4000-8000-000000000005";
const CUSTODIAN = "71000000-0000-4000-8000-000000000006";
const ALIAS = `project/atum-company-${COMPANY}`;
const NAME = "Anka · Attachments";
const QUOTA = 32 * 1024 * 1024;

const config: CompanySpaceConfig = {
  graphOrigin: "https://drive.test/",
  gatewayUrl: "https://drive.test/cs3",
  serviceAccountId: "service",
  serviceAccountSecret: "secret",
  machineAuthKey: "machine",
  companySpaceQuotaBytes: QUOTA,
  companyCustodianUsername: "ATUMDRIVECUSTODIAN",
  graphApplicationId: "71000000-0000-4000-8000-00000000a001",
};

const space = () => ({ id: SPACE, name: NAME, driveAlias: ALIAS, driveType: "project", quota: { total: QUOTA } });
const permission = (id = "storage-users-1:space:permission-1", role = COMPANY_SPACE_VIEWER_ROLE, user = USER) => ({
  id,
  roles: [role],
  grantedToV2: { user: { id: user, displayName: "A" } },
});
const json = (value: unknown, status = 200) => new Response(JSON.stringify(value), {
  status,
  headers: { "content-type": "application/json" },
});

interface Expected {
  method: string;
  path: string;
  answer: Response | Error;
  token?: "service-token" | "custodian-token";
  inspect?: (body: unknown, headers: Headers) => void;
}

function fixture(expected: Expected[]) {
  const calls: Array<{ method: string; path: string }> = [];
  const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
    const url = new URL(String(input));
    const method = init?.method ?? "GET";
    const next = expected.shift();
    calls.push({ method, path: `${url.pathname}${url.search}` });
    assert.ok(next, `unexpected ${method} ${url}`);
    assert.equal(method, next.method);
    assert.equal(`${url.pathname}${url.search}`, next.path);
    assert.equal(new Headers(init?.headers).get("x-access-token"), next.token ?? "service-token");
    if (next.inspect) next.inspect(init?.body ? JSON.parse(String(init.body)) : undefined, new Headers(init?.headers));
    if (next.answer instanceof Error) throw next.answer;
    return next.answer;
  }) as typeof fetch;
  let guards = 0;
  const guard = async () => { guards += 1; };
  const session = () => companySpaceSession(config, guard, request, async () => "service-token",
    async () => ({ userId: "custodian-user", token: "custodian-token" }));
  return { calls, expected, guard, request, session, guards: () => guards };
}

const lookupUrl = new URL("https://drive.test/graph/v1.0/drives");
lookupUrl.searchParams.set("$filter", "driveType eq 'project'");
const lookup = `${lookupUrl.pathname}${lookupUrl.search}`;

test("reconciles one private Space Admin custodian before company Graph effects", async () => {
  const roles = `/graph/v1.0/users/${CUSTODIAN}/appRoleAssignments`;
  const f = fixture([
    { method: "GET", path: "/graph/v1.0/users/ATUMDRIVECUSTODIAN", answer: json({ error: "missing" }, 404) },
    {
      method: "POST", path: "/graph/v1.0/users", answer: json({
        id: CUSTODIAN, onPremisesSamAccountName: "ATUMDRIVECUSTODIAN",
      }, 201),
      inspect(body) {
        assert.ok(body && typeof body === "object");
        const value = body as Record<string, any>;
        assert.equal(value.displayName, "Atum Company Drive Custodian");
        assert.equal(value.onPremisesSamAccountName, "ATUMDRIVECUSTODIAN");
        assert.match(value.passwordProfile.password, /^[A-Za-z0-9_-]{40,}$/u);
      },
    },
    { method: "GET", path: roles, answer: json({ value: [{
      appRoleId: "d7beeea8-8ff4-406b-8fb6-ab2dd81e6b11", principalId: CUSTODIAN,
      resourceId: config.graphApplicationId,
    }] }) },
    {
      method: "POST", path: roles, answer: json({ id: "role-assignment" }, 201),
      inspect(body) {
        assert.deepEqual(body, {
          appRoleId: "2aadd357-682c-406b-8874-293091995fdd",
          principalId: CUSTODIAN,
          resourceId: config.graphApplicationId,
        });
      },
    },
    { method: "GET", path: roles, answer: json({ value: [{
      appRoleId: "2aadd357-682c-406b-8874-293091995fdd", principalId: CUSTODIAN,
      resourceId: config.graphApplicationId,
    }] }) },
    { method: "GET", path: lookup, answer: json({ value: [space()] }) },
  ]);
  const session = await companySpaceSession(config, f.guard, f.request, async () => "service-token", undefined,
    async userId => {
      assert.equal(userId, CUSTODIAN);
      return "custodian-token";
    });
  assert.equal(session.custodianId, CUSTODIAN);
  assert.equal((await session.reconcileSpace(COMPANY, "Anka")).id, SPACE);
  assert.equal(f.expected.length, 0);
});

test("reuses the exact custodian user and Space Admin assignment without another mutation", async () => {
  const roles = `/graph/v1.0/users/${CUSTODIAN}/appRoleAssignments`;
  const f = fixture([
    { method: "GET", path: "/graph/v1.0/users/ATUMDRIVECUSTODIAN", answer: json({
      id: CUSTODIAN, onPremisesSamAccountName: "ATUMDRIVECUSTODIAN",
    }) },
    { method: "GET", path: roles, answer: json({ value: [{
      appRoleId: "2aadd357-682c-406b-8874-293091995fdd", principalId: CUSTODIAN,
      resourceId: config.graphApplicationId,
    }] }) },
    { method: "GET", path: lookup, answer: json({ value: [space()] }) },
  ]);
  const session = await companySpaceSession(config, f.guard, f.request, async () => "service-token", undefined,
    async () => "custodian-token");
  assert.equal(session.custodianId, CUSTODIAN);
  assert.equal((await session.reconcileSpace(COMPANY, "Anka")).id, SPACE);
  assert.equal(f.expected.length, 0);
});

test("reuses the one exact project Space before any create", async () => {
  const f = fixture([{ method: "GET", path: lookup, answer: json({ value: [space()] }) }]);
  const session = await f.session();
  assert.deepEqual(await session.reconcileSpace(COMPANY, "Anka"), {
    id: SPACE, name: NAME, alias: ALIAS, quotaBytes: QUOTA,
    rootResource: { storage: "storage-users-1", space: "71000000-0000-4000-8000-000000000099",
      opaque: "71000000-0000-4000-8000-000000000099" },
  });
  assert.equal(f.expected.length, 0);
  assert.equal(f.guards(), 2);
});

test("creates one bounded project Space and pins alias, quota and service metadata", async () => {
  const f = fixture([
    { method: "GET", path: lookup, answer: json({ value: [] }) },
    {
      method: "POST",
      path: "/graph/v1.0/drives",
      token: "custodian-token",
      answer: json(space(), 201),
      inspect(body, headers) {
        assert.equal(headers.get("content-type"), "application/json");
        assert.deepEqual(body, {
          name: NAME,
          driveAlias: ALIAS,
          description: "Atum Team Space company attachments",
          quota: { total: QUOTA },
        });
      },
    },
  ]);
  const session = await f.session();
  assert.equal((await session.reconcileSpace(COMPANY, "Anka")).id, SPACE);
  assert.equal(f.expected.length, 0);
  assert.equal(f.guards(), 3);
});

test("treats OpenCloud's null empty project-drive response as no match", async () => {
  const f = fixture([
    { method: "GET", path: lookup, answer: json(null) },
    { method: "POST", path: "/graph/v1.0/drives", token: "custodian-token", answer: json(space(), 201) },
  ]);
  const session = await f.session();
  assert.equal((await session.reconcileSpace(COMPANY, "Anka")).id, SPACE);
  assert.equal(f.expected.length, 0);
});

test("matches the immutable alias client-side and ignores unrelated drives", async () => {
  const f = fixture([{ method: "GET", path: lookup, answer: json({ value: [
    { id: "storage-users-1$personal", name: "Service", driveType: "personal", quota: { total: QUOTA } },
    { ...space(), id: "storage-users-1$other", driveAlias: "project/unrelated" },
    space(),
  ] }) }]);
  const session = await f.session();
  assert.equal((await session.reconcileSpace(COMPANY, "Anka")).id, SPACE);
  assert.equal(f.expected.length, 0);
});

test("recovers a raced or lost create through the immutable alias instead of creating twice", async () => {
  const f = fixture([
    { method: "GET", path: lookup, answer: json({ value: [] }) },
    { method: "POST", path: "/graph/v1.0/drives", token: "custodian-token", answer: json({ error: "conflict" }, 409) },
    { method: "GET", path: lookup, answer: json({ value: [space()] }) },
  ]);
  const session = await f.session();
  assert.equal((await session.reconcileSpace(COMPANY, "Anka")).id, SPACE);
  assert.equal(f.expected.length, 0);
});

test("refuses duplicate or mismatched provider projections", async () => {
  const duplicate = fixture([{ method: "GET", path: lookup, answer: json({ value: [space(), space()] }) }]);
  await assert.rejects((await duplicate.session()).reconcileSpace(COMPANY, "Anka"), (error: unknown) =>
    error instanceof CompanySpaceError && error.code === "company_space_graph_duplicate");

  const mismatch = fixture([{ method: "GET", path: lookup, answer: json({ value: [{ ...space(), quota: { total: 1 } }] }) }]);
  await assert.rejects((await mismatch.session()).reconcileSpace(COMPANY, "Anka"), (error: unknown) =>
    error instanceof CompanySpaceError && error.code === "company_space_graph_space_mismatch");
});

test("adds one viewer, confirms it, and treats the same plan as idempotent", async () => {
  const permissions = `/graph/v1beta1/drives/${encodeURIComponent(SPACE)}/root/permissions`;
  const f = fixture([
    { method: "GET", path: permissions, answer: json({ value: [] }) },
    {
      method: "POST",
      path: `/graph/v1beta1/drives/${encodeURIComponent(SPACE)}/root/invite`,
      token: "custodian-token",
      answer: json({ value: [permission()] }),
      inspect(body) {
        assert.deepEqual(body, {
          recipients: [{ "@libre.graph.recipient.type": "user", objectId: USER }],
          roles: [COMPANY_SPACE_VIEWER_ROLE],
        });
      },
    },
    { method: "GET", path: permissions, answer: json({ value: [permission()] }) },
    { method: "GET", path: permissions, answer: json({ value: [permission()] }) },
  ]);
  const session = await f.session();
  await session.reconcileMember(SPACE, USER, COMPANY_SPACE_VIEWER_ROLE);
  await session.reconcileMember(SPACE, USER, COMPANY_SPACE_VIEWER_ROLE);
  assert.equal(f.expected.length, 0);
});

test("parses pinned v1beta1 single-identity permissions and keeps groups out of the human roster", async () => {
  const permissions = `/graph/v1beta1/drives/${encodeURIComponent(SPACE)}/root/permissions`;
  const f = fixture([{ method: "GET", path: permissions, answer: json({ value: [
    permission(),
    { id: "g:team", roles: [COMPANY_SPACE_VIEWER_ROLE], grantedToV2: { group: { id: "team" } } },
  ] }) }]);
  const session = await f.session();
  assert.deepEqual(await session.permissions(SPACE), [
    { id: "storage-users-1:space:permission-1", roles: [COMPANY_SPACE_VIEWER_ROLE], userIds: [USER] },
    { id: "g:team", roles: [COMPANY_SPACE_VIEWER_ROLE], userIds: [] },
  ]);
});

test("replaces an existing role through remove plus invite and confirms the exact permission", async () => {
  const permissions = `/graph/v1beta1/drives/${encodeURIComponent(SPACE)}/root/permissions`;
  const permissionPath = `${permissions}/${encodeURIComponent("storage-users-1:space:permission-1")}`;
  const f = fixture([
    { method: "GET", path: permissions, answer: json({ value: [permission()] }) },
    { method: "DELETE", path: permissionPath, token: "custodian-token", answer: new Response(null, { status: 204 }) },
    { method: "GET", path: permissions, answer: json({ value: [] }) },
    {
      method: "POST",
      path: `/graph/v1beta1/drives/${encodeURIComponent(SPACE)}/root/invite`,
      token: "custodian-token",
      answer: json({ value: [permission("storage-users-1:space:permission-2", COMPANY_SPACE_EDITOR_ROLE)] }),
      inspect(body) {
        assert.deepEqual(body, {
          recipients: [{ "@libre.graph.recipient.type": "user", objectId: USER }],
          roles: [COMPANY_SPACE_EDITOR_ROLE],
        });
      },
    },
    { method: "GET", path: permissions,
      answer: json({ value: [permission("storage-users-1:space:permission-2", COMPANY_SPACE_EDITOR_ROLE)] }) },
  ]);
  const session = await f.session();
  await session.reconcileMember(SPACE, USER, COMPANY_SPACE_EDITOR_ROLE);
  assert.equal(f.expected.length, 0);
});

test("removes every duplicate permission and verifies that access is gone", async () => {
  const permissions = `/graph/v1beta1/drives/${encodeURIComponent(SPACE)}/root/permissions`;
  const permissionPath = `${permissions}/${encodeURIComponent("storage-users-1:space:permission-1")}`;
  const f = fixture([
    { method: "GET", path: permissions, answer: json({ value: [permission(), permission()] }) },
    { method: "DELETE", path: permissionPath, token: "custodian-token", answer: new Response(null, { status: 204 }) },
    { method: "DELETE", path: permissionPath, token: "custodian-token", answer: new Response(null, { status: 404 }) },
    { method: "GET", path: permissions, answer: json({ value: [] }) },
  ]);
  const session = await f.session();
  await session.reconcileMember(SPACE, USER, null);
  assert.equal(f.expected.length, 0);
});

test("marks provider transport uncertainty retryable and never performs a blind second create", async () => {
  const f = fixture([
    { method: "GET", path: lookup, answer: json({ value: [] }) },
    { method: "POST", path: "/graph/v1.0/drives", token: "custodian-token", answer: new Error("lost reply") },
  ]);
  const session = await f.session();
  await assert.rejects(session.reconcileSpace(COMPANY, "Anka"), (error: unknown) =>
    error instanceof CompanySpaceError && error.code === "company_space_graph_transport" && error.retry);
  assert.deepEqual(f.calls.map(call => call.method), ["GET", "POST"]);
});
