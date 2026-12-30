import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { matrixCompanyWorkspace, type MatrixCompanyResource } from "./matrix-company-workspace.ts";

const actor = { issuer: "https://mas.example/", subject: "member", principal: "16100000-0000-4000-8000-0000000000a1" };
const companyId = "16100000-0000-4000-8000-0000000000b1";
const memberId = "16100000-0000-4000-8000-0000000000c1";
const otherId = "16100000-0000-4000-8000-0000000000d1";
const projectId = "16100000-0000-4000-8000-0000000000e1";
const invitationId = "16100000-0000-4000-8000-0000000000f1";
const requestId = "16100000-0000-4000-8000-0000000000f2";
const channelId = "16100000-0000-4000-8000-0000000000f3";
const fileId = "16100000-0000-4000-8000-0000000000f4";
const cardId = "16100000-0000-4000-8000-0000000000f5";
const companyAIAgentId = "16100000-0000-4000-8000-0000000000f6";
const companyAITaskId = "16100000-0000-4000-8000-0000000000f7";
const boardCardFixture = JSON.parse(readFileSync(new URL(
  "../../../../spec/company-board/v1/fixtures/card-human.response.json", import.meta.url), "utf8"));
const projectBoardCard = { ...boardCardFixture, companyId, projectId, cardId };

const company = { id: companyId, displayName: "Atum", role: "admin", authorityGeneration: 4 };
const snapshot = {
  schemaVersion: 1,
  company,
  members: [
    { principal: actor.principal, role: "admin", state: "active" },
    { principal: memberId, role: "member", state: "active" },
  ],
  projects: [{ id: projectId, displayName: "Launch", memberPrincipals: [actor.principal, memberId], collaboration: "not_provisioned" }],
};
const list = {
  schemaVersion: 1,
  companies: [company],
  invitations: [{ id: invitationId, companyId, displayName: "Another company", role: "member" }],
};
const channelSnapshot = {
  schemaVersion: 1,
  channel: { id: channelId, companyId, displayName: "Ra mắt Việt Nam", visibility: "company", state: "provisioning",
    projectId: null, authorityGeneration: 4, channelGeneration: 1 },
  memberPrincipals: [actor.principal, memberId],
  room: { state: "not_provisioned", roomId: null },
};

function fixture(result: unknown = snapshot, enabled: boolean | (() => boolean) = true) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const workspace = matrixCompanyWorkspace(async (name, args) => {
    calls.push({ name, args });
    return result;
  }, enabled);
  return { workspace, calls };
}

const get = (path: string, body?: string) => new Request(`https://api.example/api/matrix/v1${path}`, {
  headers: { authorization: "Bearer test", ...(body === undefined ? {} : { "content-type": "application/json" }) },
  ...(body === undefined ? {} : { body }),
});
const post = (path: string, body: unknown, contentType = "application/json") => new Request(`https://api.example/api/matrix/v1${path}`, {
  method: "POST", headers: { authorization: "Bearer test", "content-type": contentType }, body: JSON.stringify(body),
});
async function response(
  f: ReturnType<typeof fixture>,
  request: Request,
  resource: Parameters<typeof f.workspace>[2],
) {
  const value = await f.workspace(actor, request, resource);
  return { status: value.status, body: await value.json(), headers: value.headers };
}

test("list and read carry only the authenticated actor and their permitted company identifier", async () => {
  const listed = fixture(list);
  const listing = await response(listed, get("/companies"), { kind: "company", action: "list" });
  assert.equal(listing.status, 200);
  assert.deepEqual(listing.body, list);
  assert.deepEqual(listed.calls, [{ name: "company_workspace_command", args: {
    p_actor: actor.principal, p_operation: "list", p_company: null, p_input: {},
  } }]);

  const read = fixture(snapshot);
  const detail = await response(read, get(`/companies/${companyId}`), { kind: "company", action: "read", id: companyId });
  assert.equal(detail.status, 200);
  assert.deepEqual(detail.body, snapshot);
  assert.deepEqual(read.calls[0]!.args, {
    p_actor: actor.principal, p_operation: "read", p_company: companyId, p_input: {},
  });
  assert.equal(detail.headers.get("cache-control"), "no-store");
});

test("mounts the existing native Company AI read, configure, and Stop handlers", async () => {
  const view = {
    schemaVersion: 1,
    companyId,
    agent: { principal: companyAIAgentId, userId: "@chief:mas.example", displayName: "Chief of Staff" },
    enabled: true,
    revision: 2,
    state: "attention",
    canManage: true,
  };
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const workspace = matrixCompanyWorkspace(async (name, args) => {
    calls.push({ name, args });
    return name === "company_ai_stop"
      ? { schemaVersion: 1, taskId: companyAITaskId, state: "stopped" }
      : view;
  }, true, false, undefined, undefined, undefined, undefined, undefined, undefined, undefined, {
    enabled: () => true,
  });

  const read = await workspace(actor, get(`/companies/${companyId}/ai`),
    { kind: "company", action: "company-ai-view", id: companyId });
  assert.equal(read.status, 200);
  assert.deepEqual(await read.json(), view);

  const configureInput = { schemaVersion: 1, requestId, expectedRevision: 2, enabled: false };
  const configured = await workspace(actor, post(`/companies/${companyId}/ai`, configureInput),
    { kind: "company", action: "company-ai-configure", id: companyId });
  assert.equal(configured.status, 200);

  const stopInput = { schemaVersion: 1, requestId };
  const stopped = await workspace(actor, post(`/companies/${companyId}/ai/tasks/${companyAITaskId}/stop`, stopInput),
    { kind: "company", action: "company-ai-stop", id: companyId, taskId: companyAITaskId });
  assert.equal(stopped.status, 200);
  assert.deepEqual(await stopped.json(), { schemaVersion: 1, taskId: companyAITaskId, state: "stopped" });
  assert.deepEqual(calls, [
    { name: "company_ai_read", args: { p_actor: actor.principal, p_company: companyId } },
    { name: "company_ai_configure", args: {
      p_actor: actor.principal, p_company: companyId, p_input: configureInput,
    } },
    { name: "company_ai_stop", args: {
      p_actor: actor.principal, p_company: companyId, p_task: companyAITaskId, p_input: stopInput,
    } },
  ]);
});

test("each mutation sends the exact frozen operation, company and client payload", async () => {
  const cases: Array<{ resource: MatrixCompanyResource; body: Record<string, unknown>; company: string | null }> = [
    { resource: { kind: "company", action: "create" }, body: { requestId, displayName: "Atum" }, company: null },
    { resource: { kind: "company", action: "invite", id: companyId }, body: { requestId, memberPrincipal: memberId, role: "member" }, company: companyId },
    { resource: { kind: "company", action: "accept", id: companyId }, body: { requestId, invitationId }, company: companyId },
    { resource: { kind: "company", action: "create-project", id: companyId }, body: { requestId, displayName: "Launch" }, company: companyId },
    { resource: { kind: "company", action: "project-member", id: companyId }, body: { requestId, projectId, memberPrincipal: memberId, included: true }, company: companyId },
  ];
  for (const item of cases) {
    const f = fixture(snapshot);
    const result = await response(f, post("/companies", item.body), item.resource);
    assert.equal(result.status, 200, item.resource.action);
    assert.deepEqual(f.calls[0]!.args, {
      p_actor: actor.principal,
      p_operation: item.resource.action,
      p_company: item.company,
      p_input: item.body,
    });
  }
});

test("removal returns only its current revoking acknowledgement", async () => {
  const acknowledgement = { schemaVersion: 1, companyId, memberPrincipal: memberId, state: "revoking", authorityGeneration: 5 };
  const f = fixture(acknowledgement);
  const result = await response(f, post(`/companies/${companyId}/remove-member`, { requestId, memberPrincipal: memberId }),
    { kind: "company", action: "remove-member", id: companyId });
  assert.equal(result.status, 200);
  assert.deepEqual(result.body, acknowledgement);
  assert.deepEqual(f.calls[0]!.args, {
    p_actor: actor.principal, p_operation: "remove-member", p_company: companyId,
    p_input: { requestId, memberPrincipal: memberId },
  });
});

test("channel list and read expose only bounded public channel state", async () => {
  const listed = fixture({ schemaVersion: 1, channels: [channelSnapshot] });
  const listing = await response(listed, get(`/companies/${companyId}/channels`),
    { kind: "company", action: "list-channels", id: companyId });
  assert.equal(listing.status, 200);
  assert.deepEqual(listing.body, { schemaVersion: 1, channels: [channelSnapshot] });
  assert.deepEqual(listed.calls[0]!.args, {
    p_actor: actor.principal, p_operation: "list", p_company: companyId, p_channel: null, p_input: {},
  });

  const read = fixture(channelSnapshot);
  const detail = await response(read, get(`/companies/${companyId}/channels/${channelId}`),
    { kind: "company", action: "read-channel", id: companyId, channelId });
  assert.equal(detail.status, 200);
  assert.deepEqual(detail.body, channelSnapshot);
  assert.deepEqual(read.calls[0]!.args, {
    p_actor: actor.principal, p_operation: "read", p_company: companyId, p_channel: channelId, p_input: {},
  });
});

test("channel mutations carry no actor, manager, room, or generation authority", async () => {
  for (const item of [
    { action: "create-channel" as const, channelId: undefined, operation: "create", body: { requestId, displayName: "Ra mắt Việt Nam" } },
    { action: "archive-channel" as const, channelId, operation: "archive", body: { requestId } },
    { action: "restore-channel" as const, channelId, operation: "restore", body: { requestId } },
  ]) {
    const f = fixture(channelSnapshot);
    const result = await response(f, post(`/companies/${companyId}/channels`, item.body),
      { kind: "company", action: item.action, id: companyId, ...(item.channelId ? { channelId: item.channelId } : {}) });
    assert.equal(result.status, 200, item.action);
    assert.deepEqual(f.calls[0]!.args, {
      p_actor: actor.principal, p_operation: item.operation, p_company: companyId,
      p_channel: item.channelId ?? null, p_input: item.body,
    });
  }

  const astral = fixture({ ...channelSnapshot,
    channel: { ...channelSnapshot.channel, displayName: "🌙".repeat(80) } });
  const astralResult = await response(astral,
    post(`/companies/${companyId}/channels`, { requestId, displayName: "🌙".repeat(80) }),
    { kind: "company", action: "create-channel", id: companyId });
  assert.equal(astralResult.status, 200);
  assert.equal(astral.calls.length, 1);

  for (const body of [
    { requestId, displayName: "Launch", managerUserId: "@manager:test" },
    { requestId, displayName: " Launch" },
    { requestId, displayName: "🌙".repeat(81) },
    { requestId, displayName: "Launch", projectId: otherId },
  ]) {
    const f = fixture(channelSnapshot);
    const result = await response(f, post(`/companies/${companyId}/channels`, body),
      { kind: "company", action: "create-channel", id: companyId });
    assert.equal(result.status, body.projectId === otherId ? 200 : 400);
    if (!body.projectId) assert.deepEqual(f.calls, []);
  }
});

test("the adapter rejects untrusted routing, query, body, and authoritative fields before RPC", async () => {
  const bad: Array<[Request, any]> = [
    [get("/companies?companyId=" + companyId), { kind: "company", action: "list" }],
    [post("/companies", {}), { kind: "company", action: "list" }],
    [get("/companies", undefined), { kind: "company", action: "read", id: undefined }],
    [post("/companies", { requestId, displayName: "Atum", actor: otherId }), { kind: "company", action: "create" }],
    [post("/companies", { requestId, displayName: " Atum" }), { kind: "company", action: "create" }],
    [post("/companies", { requestId, memberPrincipal: memberId, role: "owner" }), { kind: "company", action: "invite", id: companyId }],
    [post("/companies", { requestId, projectId, memberPrincipal: memberId, included: "true" }), { kind: "company", action: "project-member", id: companyId }],
    [post("/companies", { requestId, displayName: "Atum" }, "application/json; charset=utf-8"), { kind: "company", action: "create" }],
    [post("/companies", { requestId, displayName: "Atum" }), { kind: "company", action: "invalid" }],
    [post("/companies", { requestId, displayName: "x".repeat(4097) }), { kind: "company", action: "create" }],
    [get(`/companies/${companyId}/channels?query=x`), { kind: "company", action: "list-channels", id: companyId }],
    [post(`/companies/${companyId}/channels`, {}), { kind: "company", action: "list-channels", id: companyId }],
    [get(`/companies/${companyId}/channels`), { kind: "company", action: "read-channel", id: companyId }],
    [get(`/companies/${companyId}/channels/${channelId}`), {
      kind: "company", action: "list-channels", id: companyId, channelId,
    }],
    [post(`/companies/${companyId}/channels/${channelId}/archive`, { requestId, displayName: "extra" }), {
      kind: "company", action: "archive-channel", id: companyId, channelId,
    }],
  ];
  for (const [request, resource] of bad) {
    const f = fixture();
    const result = await response(f, request, resource);
    assert.equal(result.status, 400, `${resource.action} is refused`);
    assert.deepEqual(f.calls, []);
  }
});

test("invalid projections and unavailable dependencies become redacted 503s, never empty success", async () => {
  for (const value of [null, {}, { ...list, companies: [{ ...company, authorityGeneration: 0 }] },
    { ...snapshot, company: { ...company, id: otherId } },
    { ...snapshot, members: [{ principal: actor.principal, role: "admin", state: "active" }, { principal: actor.principal, role: "member", state: "active" }] },
    { ...snapshot, projects: [{ ...snapshot.projects[0], memberPrincipals: [otherId] }] }]) {
    const f = fixture(value);
    const resource: MatrixCompanyResource = value && "companies" in (value as any)
      ? { kind: "company", action: "list" }
      : { kind: "company", action: "read", id: companyId };
    const result = await response(f, get("/companies"), resource);
    assert.deepEqual(result.body, { error: "matrix_503" });
    assert.equal(result.status, 503);
  }
  const disabled = fixture(snapshot, false);
  const unavailable = await response(disabled, get("/companies"), { kind: "company", action: "list" });
  assert.equal(unavailable.status, 503);
  assert.deepEqual(disabled.calls, []);
});

test("channel projections require a current member and exact room identifiers", async () => {
  for (const value of [
    { ...channelSnapshot, memberPrincipals: [] },
    { ...channelSnapshot, room: { state: "ready", roomId: "!room:server\u007f" } },
  ]) {
    const f = fixture(value);
    const result = await response(f, get(`/companies/${companyId}/channels/${channelId}`),
      { kind: "company", action: "read-channel", id: companyId, channelId });
    assert.equal(result.status, 503);
    assert.deepEqual(f.calls.length, 1);
  }
});

test("company limits retain the authority's Retry-After response", async () => {
  const workspace = matrixCompanyWorkspace(async () => { throw new MatrixAuthorityError(429, undefined, 42); }, true);
  const result = await workspace(actor, get("/companies"), { kind: "company", action: "list" });
  assert.equal(result.status, 429);
  assert.equal(result.headers.get("retry-after"), "42");
});

const fileRef = {
  v: 1, company_id: companyId, channel_id: channelId, file_id: fileId, revision: 1,
  name: "brief.pdf", content_type: "application/pdf", size: 12, sha256: "a".repeat(64),
};
const reserveBody = { requestId, name: "brief.pdf", contentType: "application/pdf", size: 12, sha256: "a".repeat(64) };
const sourceId = "16100000-0000-4000-8000-0000000000f5";
const sourceDocument = {
  schemaVersion: 1,
  companyId,
  projectId,
  authorityGeneration: 4,
  sourceGeneration: 1,
  eligibleChannels: [{ channelId, displayName: "Launch", state: "ready" }],
  eligibleFiles: [{ file: fileRef, channelId, eventId: "$company-file", publishedAt: "2026-10-15T09:00:00+00:00" }],
  sources: [{ id: sourceId, kind: "channel", state: "active", channelId,
    enrolledAt: "2026-10-15T10:00:00+00:00", withdrawnAt: null }],
  coverage: { state: "pending" },
};

function projectSourcesFixture(results: unknown[], enabled = true) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const workspace = matrixCompanyWorkspace(async (name, args) => {
    calls.push({ name, args });
    if (!results.length) throw new Error("unexpected RPC");
    return results.shift();
  }, true, false, { enabled: () => false }, { enabled: () => enabled });
  return { workspace, calls };
}

test("project source read and mutations carry only the derived actor and frozen source identities", async () => {
  const bodies = [
    null,
    { requestId, operation: "include_channel", channelId, expectedSourceGeneration: 0 },
    { requestId, operation: "include_file", fileId, revision: 1, expectedSourceGeneration: 1 },
    { requestId, operation: "withdraw", sourceId, expectedSourceGeneration: 2 },
  ] as const;
  const f = projectSourcesFixture(bodies.map(() => structuredClone(sourceDocument)));
  for (const body of bodies) {
    const request = body === null
      ? get(`/companies/${companyId}/projects/${projectId}/sources`)
      : post(`/companies/${companyId}/projects/${projectId}/sources`, body);
    const result = await response(f, request,
      { kind: "company", action: "project-sources", id: companyId, projectId });
    assert.equal(result.status, 200);
    assert.deepEqual(result.body, sourceDocument);
  }
  assert.deepEqual(f.calls, bodies.map(body => ({
    name: body === null ? "company_project_sources_read" : "company_project_sources_command",
    args: {
      p_actor: actor.principal, p_company: companyId, p_project: projectId,
      ...(body === null ? {} : { p_input: body }),
    },
  })));
});

test("project source route rejects client authority, stale shapes, disabled gates and provider drift", async () => {
  for (const body of [
    { requestId, operation: "include_channel", channelId, expectedSourceGeneration: 0, actor: actor.principal },
    { requestId, operation: "include_file", fileId, revision: 2, expectedSourceGeneration: 0 },
    { requestId, operation: "withdraw", sourceId, expectedSourceGeneration: -1 },
    { requestId, operation: "include_channel", channelId, expectedSourceGeneration: 0.5 },
  ]) {
    const f = projectSourcesFixture([]);
    const result = await response(f, post(`/companies/${companyId}/projects/${projectId}/sources`, body),
      { kind: "company", action: "project-sources", id: companyId, projectId });
    assert.equal(result.status, 400);
    assert.deepEqual(f.calls, []);
  }
  const disabled = projectSourcesFixture([], false);
  assert.equal((await response(disabled, get(`/companies/${companyId}/projects/${projectId}/sources`),
    { kind: "company", action: "project-sources", id: companyId, projectId })).status, 503);
  assert.deepEqual(disabled.calls, []);

  for (const drift of [
    { ...sourceDocument, companyId: otherId },
    { ...sourceDocument, coverage: { state: "empty" } },
    { ...sourceDocument, sourceGeneration: 0 },
    { ...sourceDocument, sources: [{ ...sourceDocument.sources[0], file: fileRef }] },
  ]) {
    const f = projectSourcesFixture([drift]);
    const result = await response(f, get(`/companies/${companyId}/projects/${projectId}/sources`),
      { kind: "company", action: "project-sources", id: companyId, projectId });
    assert.equal(result.status, 503);
    assert.deepEqual(result.body, { error: "matrix_503" });
  }
});

const readerDocument = {
  schemaVersion: 2,
  companyId,
  projectId,
  authorityGeneration: 4,
  sourceGeneration: 1,
  coverage: { state: "live", lastIngestedAt: "2026-10-15T10:05:00+00:00" },
  sources: [{ sourceId, kind: "channel", state: "active", channelId, receiptState: "live",
    lastIngestedAt: "2026-10-15T10:05:00+00:00" }],
};

function projectReaderFixture(results: unknown[], enabled = true) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const workspace = matrixCompanyWorkspace(async (name, args) => {
    calls.push({ name, args });
    if (!results.length) throw new Error("unexpected RPC");
    return results.shift();
  }, true, false, { enabled: () => false }, { enabled: () => false }, { enabled: () => enabled });
  return { workspace, calls };
}

test("project reader status derives the actor and returns only receipt-bound safe coverage", async () => {
  const f = projectReaderFixture([structuredClone(readerDocument)]);
  const result = await response(f, get(`/companies/${companyId}/projects/${projectId}/reader`),
    { kind: "company", action: "project-reader", id: companyId, projectId });
  assert.equal(result.status, 200);
  assert.deepEqual(result.body, readerDocument);
  assert.deepEqual(f.calls, [{ name: "company_project_reader_status_read", args: {
    p_actor: actor.principal, p_company: companyId, p_project: projectId,
  } }]);
  assert.equal(JSON.stringify(result.body).includes("readerPrincipal"), false);
  assert.equal(JSON.stringify(result.body).includes("roomId"), false);
});

test("project reader status rejects mutations, disabled gates and coverage/provider drift", async () => {
  const mutation = projectReaderFixture([]);
  assert.equal((await response(mutation, post(`/companies/${companyId}/projects/${projectId}/reader`, {}),
    { kind: "company", action: "project-reader", id: companyId, projectId })).status, 400);
  assert.deepEqual(mutation.calls, []);
  const disabled = projectReaderFixture([], false);
  assert.equal((await response(disabled, get(`/companies/${companyId}/projects/${projectId}/reader`),
    { kind: "company", action: "project-reader", id: companyId, projectId })).status, 503);

  for (const drift of [
    { ...readerDocument, companyId: otherId },
    { ...readerDocument, coverage: { state: "live" } },
    { ...readerDocument, coverage: { state: "empty" } },
    { ...readerDocument, sourceGeneration: 0 },
    { ...readerDocument, sources: [{ ...readerDocument.sources[0], kind: "company_file" }] },
    { ...readerDocument, sources: [{ ...readerDocument.sources[0], receiptState: "live", gapCode: "raw_provider_error" }] },
  ]) {
    const f = projectReaderFixture([drift]);
    const result = await response(f, get(`/companies/${companyId}/projects/${projectId}/reader`),
      { kind: "company", action: "project-reader", id: companyId, projectId });
    assert.equal(result.status, 503);
    assert.deepEqual(result.body, { error: "matrix_503" });
  }
});

const briefItem = { itemId: "b".repeat(64), section: "decision", excerpt: "Ship Friday.", citation: {
  kind: "channel", sourceId, channelId, eventId: "$decision:matrix.example", at: "2026-10-15T10:00:00+00:00",
} };
const briefDocument = {
  schemaVersion: 3, companyId, projectId, authorityGeneration: 4, sourceGeneration: 1, briefVersion: 1,
  asOf: "2026-10-15T10:05:00+00:00", coverage: "live", goal: { displayName: "Launch" },
  owners: { activeCount: 2 }, sections: { recentUpdates: [], decisions: [briefItem], commitments: [],
    blockers: [], fileNotes: [] }, corrections: [], gaps: [],
};
const correction = { requestId, expectedBriefVersion: 1, expectedSourceGeneration: 1,
  targetItemId: briefItem.itemId, text: "Friday means 17:00 ICT." };

function projectBriefFixture(results: unknown[], enabled = true) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const workspace = matrixCompanyWorkspace(async (name, args) => {
    calls.push({ name, args });
    if (!results.length) throw new Error("unexpected RPC");
    const result = results.shift();
    if (result instanceof Error) throw result;
    return result;
  }, true, false, { enabled: () => false }, { enabled: () => false }, { enabled: () => false },
  { enabled: () => enabled });
  return { workspace, calls };
}

test("project brief read and correction derive the human actor and preserve the closed cited document", async () => {
  const corrected = { ...structuredClone(briefDocument), briefVersion: 2, corrections: [{
    correctionId: otherId, createdVersion: 2, targetItemId: briefItem.itemId, text: correction.text,
    createdAt: "2026-10-15T10:06:00+00:00", carried: false, authoredByMe: true,
  }] };
  const f = projectBriefFixture([structuredClone(briefDocument), corrected]);
  const read = await response(f, get(`/companies/${companyId}/projects/${projectId}/brief`),
    { kind: "company", action: "project-brief", id: companyId, projectId });
  assert.equal(read.status, 200);assert.deepEqual(read.body, briefDocument);
  const changed = await response(f, post(`/companies/${companyId}/projects/${projectId}/brief/corrections`, correction),
    { kind: "company", action: "project-brief-correction", id: companyId, projectId });
  assert.equal(changed.status, 200);assert.deepEqual(changed.body, corrected);
  assert.deepEqual(f.calls, [
    { name: "company_project_brief_read", args: { p_actor: actor.principal, p_company: companyId, p_project: projectId } },
    { name: "company_project_brief_correct", args: { p_actor: actor.principal, p_company: companyId,
      p_project: projectId, p_input: correction } },
  ]);
  assert.doesNotMatch(JSON.stringify(changed.body), /roomId|policyWitness|readerPrincipal/);
});

test("project brief rejects client authority, stale prose envelopes, disabled gates and oversized projections", async () => {
  for (const body of [{ ...correction, actor: actor.principal }, { ...correction, expectedBriefVersion: 0 },
    { ...correction, text: "x".repeat(501) }]) {
    const f = projectBriefFixture([]);
    assert.equal((await response(f, post(`/companies/${companyId}/projects/${projectId}/brief/corrections`, body),
      { kind: "company", action: "project-brief-correction", id: companyId, projectId })).status, 400);
    assert.deepEqual(f.calls, []);
  }
  const disabled = projectBriefFixture([], false);
  assert.equal((await response(disabled, get(`/companies/${companyId}/projects/${projectId}/brief`),
    { kind: "company", action: "project-brief", id: companyId, projectId })).status, 503);
  const leaked = { ...briefDocument, coverage: "stale" };
  const drift = projectBriefFixture([leaked]);
  assert.equal((await response(drift, get(`/companies/${companyId}/projects/${projectId}/brief`),
    { kind: "company", action: "project-brief", id: companyId, projectId })).status, 503);
  const oversized = { ...briefDocument, sections: { ...briefDocument.sections,
    decisions: Array.from({ length: 10 }, (_, index) => ({ ...briefItem,
      itemId: index.toString(16).padStart(64, "0"), excerpt: "x".repeat(500) })) },
    corrections: Array.from({ length: 60 }, (_, index) => ({ correctionId: `16100000-0000-4000-8000-${index.toString(16).padStart(12, "0")}`,
      createdVersion: 1, targetItemId: "0".repeat(64), text: "y".repeat(500),
      createdAt: "2026-10-15T10:06:00+00:00", carried: false, authoredByMe: false })) };
  const tooLarge = projectBriefFixture([oversized]);
  assert.equal((await response(tooLarge, get(`/companies/${companyId}/projects/${projectId}/brief`),
    { kind: "company", action: "project-brief", id: companyId, projectId })).status, 503);
});

test("project brain task open returns the exact viewer-filtered board card for its project", async () => {
  const f = projectBriefFixture([structuredClone(projectBoardCard)]);
  const result = await response(f, get(`/companies/${companyId}/projects/${projectId}/brain/tasks/${cardId}`),
    { kind: "company", action: "project-brain-task", id: companyId, projectId, cardId });
  assert.equal(result.status, 200);
  assert.deepEqual(result.body, projectBoardCard);
  assert.deepEqual(f.calls, [{ name: "company_board_card_read", args: {
    p_actor: actor.principal, p_company: companyId, p_card: cardId,
  } }]);
});

test("project brain task open uses one 404 for wrong-project and viewer-hidden cards", async () => {
  for (const authorityResult of [
    { ...structuredClone(projectBoardCard), projectId: otherId },
    new MatrixAuthorityError(404),
  ]) {
    const f = projectBriefFixture([authorityResult]);
    const result = await response(f, get(`/companies/${companyId}/projects/${projectId}/brain/tasks/${cardId}`),
      { kind: "company", action: "project-brain-task", id: companyId, projectId, cardId });
    assert.equal(result.status, 404);
    assert.deepEqual(result.body, { schemaVersion: 1, error: { code: "not_found" } });
  }
});

function fileFixture(results: unknown[], enabled = true, server = "https://drive.example/") {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const workspace = matrixCompanyWorkspace(async (name, args) => {
    calls.push({ name, args });
    if (!results.length) throw new Error("unexpected RPC");
    return results.shift();
  }, true, false, { enabled: () => enabled, driveServerUrl: () => server });
  return { workspace, calls };
}

async function fileResponse(f: ReturnType<typeof fileFixture>, request: Request, resource: MatrixCompanyResource) {
  const answer = await f.workspace(actor, request, resource);
  return { status: answer.status, body: await answer.json(), headers: answer.headers };
}

test("company file reserve persists preparing state and exposes no token before a Space is ready", async () => {
  const f = fileFixture([{ schemaVersion: 1, state: "space_preparing" }]);
  const result = await fileResponse(f, post(`/companies/${companyId}/channels/${channelId}/files`, reserveBody),
    { kind: "company", action: "reserve-file", id: companyId, channelId });
  assert.equal(result.status, 503);
  assert.deepEqual(result.body, {
    schemaVersion: 1, status: 503,
    headers: { cacheControl: "no-store", retryAfterSeconds: 10 },
    body: { errcode: "matrix_unavailable", reason: "space_preparing" },
  });
  assert.equal(result.headers.get("retry-after"), "10");
  assert.equal(f.calls[0]!.name, "company_drive_file_reserve");
  assert.deepEqual(f.calls[0]!.args, {
    p_actor: actor.principal, p_company: companyId, p_channel: channelId, p_input: reserveBody,
    p_token_digest: f.calls[0]!.args.p_token_digest,
  });
  assert.match(String(f.calls[0]!.args.p_token_digest), /^[a-f0-9]{64}$/);
});

test("reserve and download keep raw grants in native responses and only their digest crosses SQL", async () => {
  const f = fileFixture([
    { schemaVersion: 1, state: "reserved", requestId, file: fileRef, uploadGrant: { expiresAtMs: 1791880800000 } },
    { schemaVersion: 1, state: "ready", file: fileRef, downloadGrant: { expiresAtMs: 1791880800001 } },
  ]);
  const reserved = await fileResponse(f, post(`/companies/${companyId}/channels/${channelId}/files`, reserveBody),
    { kind: "company", action: "reserve-file", id: companyId, channelId });
  assert.equal(reserved.status, 200);
  assert.equal(reserved.body.serverUrl, "https://drive.example");
  assert.match(reserved.body.uploadGrant.token, /^[A-Za-z0-9_-]{43}$/);
  assert.equal(f.calls[0]!.args.p_token_digest,
    createHash("sha256").update(reserved.body.uploadGrant.token).digest("hex"));
  assert.equal(JSON.stringify(f.calls[0]!.args).includes(reserved.body.uploadGrant.token), false);

  const downloaded = await fileResponse(f, post(`/companies/${companyId}/channels/${channelId}/files/${fileId}/download`, { revision: 1 }),
    { kind: "company", action: "download-file", id: companyId, channelId, fileId });
  assert.equal(downloaded.status, 200);
  assert.equal(downloaded.body.serverUrl, "https://drive.example");
  assert.match(downloaded.body.downloadGrant.token, /^[A-Za-z0-9_-]{43}$/);
  assert.equal(f.calls[1]!.args.p_token_digest,
    createHash("sha256").update(downloaded.body.downloadGrant.token).digest("hex"));
});

test("status and publication preserve the immutable file, room, event and transaction", async () => {
  const transaction = `atum-cf-${requestId}`;
  const published = { schemaVersion: 1, state: "published", file: fileRef,
    roomId: "!general:matrix.example", eventId: "$file-event", matrixTransactionId: transaction };
  const statusValue = { schemaVersion: 1, state: "published", requestId, file: fileRef,
    roomId: published.roomId, eventId: published.eventId, matrixTransactionId: transaction };
  const statusFixture = fileFixture([statusValue, published]);
  const status = await fileResponse(statusFixture,
    get(`/companies/${companyId}/channels/${channelId}/files/by-request/${requestId}`),
    { kind: "company", action: "status-file", id: companyId, channelId, requestId });
  assert.deepEqual(status.body, statusValue);
  assert.deepEqual(statusFixture.calls[0]!.args, {
    p_actor: actor.principal, p_company: companyId, p_channel: channelId, p_request: requestId,
  });
  const body = { requestId, fileId, revision: 1, roomId: published.roomId,
    eventId: published.eventId, matrixTransactionId: transaction };
  const publish = await fileResponse(statusFixture,
    post(`/companies/${companyId}/channels/${channelId}/files/${fileId}/publish`, body),
    { kind: "company", action: "publish-file", id: companyId, channelId, fileId });
  assert.deepEqual(publish.body, published);
  assert.deepEqual(statusFixture.calls[1]!.args, {
    p_actor: actor.principal, p_company: companyId, p_channel: channelId, p_file: fileId, p_input: body,
  });
});

test("company file routes reject renderer authority, malformed metadata, disabled gates and provider drift", async () => {
  const cases: Array<[Request, MatrixCompanyResource]> = [
    [post("/files", { ...reserveBody, actor: otherId }), { kind: "company", action: "reserve-file", id: companyId, channelId }],
    [post("/files", { ...reserveBody, size: 20 * 1024 * 1024 + 1 }), { kind: "company", action: "reserve-file", id: companyId, channelId }],
    [post("/files", { ...reserveBody, sha256: "A".repeat(64) }), { kind: "company", action: "reserve-file", id: companyId, channelId }],
    [post("/download", { revision: 2 }), { kind: "company", action: "download-file", id: companyId, channelId, fileId }],
    [get("/status"), { kind: "company", action: "status-file", id: companyId, channelId, requestId: "bad" }],
  ];
  for (const [request, resource] of cases) {
    const f = fileFixture([]);
    assert.equal((await fileResponse(f, request, resource)).status, 400);
    assert.deepEqual(f.calls, []);
  }
  const disabled = fileFixture([], false);
  assert.equal((await fileResponse(disabled, post("/files", reserveBody),
    { kind: "company", action: "reserve-file", id: companyId, channelId })).status, 503);
  assert.deepEqual(disabled.calls, []);

  const drift = fileFixture([{ schemaVersion: 1, state: "reserved", requestId,
    file: { ...fileRef, company_id: otherId }, uploadGrant: { expiresAtMs: 1791880800000 } }]);
  const result = await fileResponse(drift, post("/files", reserveBody),
    { kind: "company", action: "reserve-file", id: companyId, channelId });
  assert.equal(result.status, 503);
  assert.deepEqual(result.body, {
    schemaVersion: 1, status: 503, headers: { cacheControl: "no-store" },
    body: { errcode: "matrix_unavailable", reason: "provider_unavailable" },
  });
});

test("company file route failures use the frozen closed envelope", async () => {
  for (const [error, status, errcode, reason, retry] of [
    [new MatrixAuthorityError(403), 403, "matrix_denied", "denied", null],
    [new MatrixAuthorityError(429, undefined, 42), 429, "matrix_limit", "limit", 42],
    [new Error("provider leaked detail"), 503, "matrix_unavailable", "provider_unavailable", null],
  ] as const) {
    const workspace = matrixCompanyWorkspace(async () => { throw error; }, true, false,
      { enabled: () => true, driveServerUrl: () => "https://drive.example/" });
    const result = await fileResponse({ workspace, calls: [] },
      post(`/companies/${companyId}/channels/${channelId}/files`, reserveBody),
      { kind: "company", action: "reserve-file", id: companyId, channelId });
    assert.equal(result.status, status);
    assert.deepEqual(result.body, {
      schemaVersion: 1, status,
      headers: { cacheControl: "no-store", ...(retry === null ? {} : { retryAfterSeconds: retry }) },
      body: { errcode, reason },
    });
    assert.equal(result.headers.get("retry-after"), retry === null ? null : String(retry));
    assert.equal(JSON.stringify(result.body).includes("provider leaked detail"), false);
  }
});
