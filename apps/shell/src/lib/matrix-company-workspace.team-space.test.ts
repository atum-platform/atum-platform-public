import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { MatrixAuthorityError } from "./matrix-authority.ts";
import { matrixCompanyWorkspace, type MatrixCompanyResource } from "./matrix-company-workspace.ts";

const actor = { issuer: "https://mas.example", subject: "owner", principal: "27700000-0000-4000-8000-000000000001" };
const companyId = "27700000-0000-4000-8000-000000000002";
const invitationId = "27700000-0000-4000-8000-000000000003";
const linkId = "27700000-0000-4000-8000-000000000004";
const requestId = "27700000-0000-4000-8000-000000000005";
const pepper = "team-space-test-pepper-is-at-least-32-bytes";
const fixture = (name: string) => JSON.parse(readFileSync(
  new URL(`../../../../spec/company-workspace/${name}`, import.meta.url), "utf8"));
const fileFixture = (name: string) => JSON.parse(readFileSync(
  new URL(`../../../../spec/company-drive-files/v1.2/fixtures/${name}`, import.meta.url), "utf8"));

function handler(result: unknown | ((name: string, args: Record<string, unknown>) => unknown), options: {
  admin?: boolean; channels?: boolean; conversations?: boolean; files?: boolean; inviteLinkOrigin?: string;
  email?: { active?: boolean; create?: (input: unknown) => unknown; claim?: (input: unknown) => unknown };
} = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (typeof result === "function") return result(name, args);
    if (result instanceof Error) throw result;
    return result;
  };
  const disabled = { enabled: () => false };
  const fileConfig = { enabled: () => options.files ?? false, driveServerUrl: () => "https://drive.example" };
  const workspace = matrixCompanyWorkspace(rpc, true, false, fileConfig, disabled, disabled, disabled, {
    adminEnabled: () => options.admin ?? true,
    channelAdmissionSupported: () => options.channels ?? false,
    companyConversationsSupported: () => options.conversations ?? false,
    channelAdmissionEnabled: () => options.channels ?? false,
    companyConversationsEnabled: () => options.conversations ?? false,
    roomControllerReady: () => options.channels ?? false,
    inviteLinkPepper: () => pepper,
    inviteLinkOrigin: () => options.inviteLinkOrigin ?? "https://atumplatform.com",
    ...(options.email ? { emailInvitations: {
      enabled: () => true,
      deliveryConfigured: () => true,
      mailStatus: async () => ({ schemaVersion: 10, invitationId: "18000000-0000-4000-8000-000000000004",
        mailStatus: "queued", sentAt: null, failure: null }),
      autoClaimState: () => options.email?.active === false ? "verification_required" : "active",
      create: async (_owner, _company, input) => options.email?.create?.(input) ?? fixture("v1.9/fixtures/email-invitation.create.response.json"),
      claim: async (_owner, input) => options.email?.claim?.(input) ?? { schemaVersion: 10, outcomes: [], replayed: false },
      memberAdd: async () => { throw new Error("unexpected member add"); },
    } } : {}),
  });
  return { calls, workspace };
}

const get = (path: string, wire?: string) => new Request(`https://api.example${path}`, {
  headers: { authorization: "Bearer test", ...(wire ? { "Atum-Company-Wire": wire } : {}) },
});
const post = (path: string, body: unknown, wire: string) => new Request(`https://api.example${path}`, {
  method: "POST", headers: { authorization: "Bearer test", "content-type": "application/json",
    "Atum-Company-Wire": wire }, body: JSON.stringify(body),
});
async function run(f: ReturnType<typeof handler>, request: Request, resource: MatrixCompanyResource) {
  const response = await f.workspace(actor, request, resource);
  return { status: response.status, body: await response.json() as Record<string, any>, headers: response.headers };
}

test("capabilities advertise one ordered implemented prefix and separate activation", async () => {
  const f = handler(null, { admin: false, channels: true, conversations: false });
  const response = await run(f, get("/api/matrix/v1/company-capabilities"),
    { kind: "company", action: "company-capabilities" });
  assert.equal(response.status, 200);
  assert.deepEqual(response.body.supportedWireVersions, ["1", "1.1", "1.2", "1.3", "1.4"]);
  assert.equal(response.body.activation.teamAdmin, "inactive");
  assert.equal(response.body.features.companyConversations, false);
  assert.deepEqual(f.calls, []);
});

test("full Team Space capability keeps the ordered discovery prefix through 1.5", async () => {
  const f = handler(null, { channels: true, conversations: true });
  const response = await run(f, get("/api/matrix/v1/company-capabilities"),
    { kind: "company", action: "company-capabilities" });
  assert.equal(response.status, 200);
  assert.deepEqual(response.body.supportedWireVersions, ["1", "1.1", "1.2", "1.3", "1.4", "1.5"]);
});

test("1.9 capability separates email support from the verified-fact activation gate", async () => {
  const gated = handler(null, { channels: true, conversations: true, email: { active: false } });
  const response = await run(gated, get("/api/matrix/v1/company-capabilities", "1.9"),
    { kind: "company", action: "company-capabilities" });
  assert.equal(response.status, 200);
  assert.equal(response.body.wireVersion, "1.9");
  assert.equal(response.body.features.emailInvitations, true);
  assert.equal(response.body.features.emailAutoClaim, "verification_required");
  assert.equal(response.body.supportedWireVersions.at(-1), "1.9");
});

test("1.9 create and no-email claim dispatch only through the private email service", async () => {
  const seen: unknown[] = [];
  const f = handler(null, { email: {
    create: input => { seen.push(input); return fixture("v1.9/fixtures/email-invitation.create.response.json"); },
    claim: input => { seen.push(input); return { schemaVersion: 10, outcomes: [], replayed: false }; },
  } });
  const create = fixture("v1.9/fixtures/email-invitation.create.request.json");
  assert.equal((await run(f, post(`/api/matrix/v1/companies/${companyId}/email-invitations`, create, "1.9"),
    { kind: "company", action: "email-invitation-create", id: companyId })).status, 200);
  const claim = fixture("v1.9/fixtures/email-invitation.claim.request.json");
  assert.equal((await run(f, post("/api/matrix/v1/email-invitations/claim", claim, "1.9"),
    { kind: "company", action: "email-invitation-claim" })).status, 200);
  assert.deepEqual(seen, [create, claim]);
  assert.deepEqual(f.calls, []);
});

test("invite-link creation keeps the bearer out of SQL and replays without a URL", async () => {
  const created = {
    schemaVersion: 3, replayed: false,
    link: { id: linkId, companyId, role: "member", state: "active", createdAt: 10, expiresAt: 20, maxUses: 10, uses: 0 },
  };
  const f = handler(created, { inviteLinkOrigin: "https://join.atumplatform.com" });
  const response = await run(f, post(`/api/matrix/v1/companies/${companyId}/invite-links`,
    { requestId, role: "member" }, "1.2"), { kind: "company", action: "invite-link-create", id: companyId });
  assert.equal(response.status, 200);
  // The token rides in the URL fragment so it never reaches a server or hosting log.
  assert.match(response.body.link.url, /^https:\/\/join\.atumplatform\.com\/j#[A-Za-z0-9_-]{43}$/);
  assert.doesNotMatch(response.body.link.url, /atum\.app/u);
  const token = response.body.link.url.split("#").at(-1)!;
  assert.equal(f.calls[0]!.args.p_token_digest,
    createHmac("sha256", pepper).update(`atum.company-workspace/1.2\0${token}`).digest("hex"));
  assert.equal(JSON.stringify(f.calls[0]).includes(token), false);
  assert.equal(response.headers.get("Pragma"), "no-cache");

  const replay = handler({ schemaVersion: 3, replayed: true,
    link: { id: linkId, role: "member", state: "active", createdAt: 10, expiresAt: 20, maxUses: 10, uses: 1 } });
  const replayed = await run(replay, post(`/api/matrix/v1/companies/${companyId}/invite-links`,
    { requestId, role: "member" }, "1.2"), { kind: "company", action: "invite-link-create", id: companyId });
  assert.equal(replayed.status, 200);
  assert.equal("url" in replayed.body.link, false);
});

test("preview and redeem hash then strip bearer tokens before RPC", async () => {
  const token = "a".repeat(43);
  const preview = handler(fixture("v1.2/fixtures/invite-link.preview.response.json"));
  assert.equal((await run(preview, post("/api/matrix/v1/invite-links/preview", { token }, "1.2"),
    { kind: "company", action: "invite-link-preview" })).status, 200);
  assert.deepEqual(preview.calls[0]!.args.p_input, {});
  assert.equal(JSON.stringify(preview.calls[0]).includes(token), false);

  const redeem = handler(fixture("v1.2/fixtures/invite-link.redeem.response.json"));
  assert.equal((await run(redeem, post("/api/matrix/v1/invite-links/redeem", { requestId, token }, "1.2"),
    { kind: "company", action: "invite-link-redeem" })).status, 200);
  assert.deepEqual(redeem.calls[0]!.args.p_input, { requestId });
  assert.equal(JSON.stringify(redeem.calls[0]).includes(token), false);
});

test("1.3 administration routes validate closed requests and select exact RPC operations", async () => {
  const cases: Array<[MatrixCompanyResource, string, string, Record<string, unknown>, unknown]> = [
    [{ kind: "company", action: "ownership-transfer", id: companyId }, "transfer-owner", "ownership-transfer.request.json",
      fixture("v1.3/fixtures/ownership-transfer.request.json"), fixture("v1.3/fixtures/ownership-transfer.response.json")],
    [{ kind: "company", action: "role-change", id: companyId }, "role-change", "role-change.request.json",
      fixture("v1.3/fixtures/role-change.request.json"), fixture("v1.3/fixtures/role-change.response.json")],
    [{ kind: "company", action: "policy-update", id: companyId }, "policy-update", "policy-update.request.json",
      fixture("v1.3/fixtures/policy-update.request.json"), fixture("v1.3/fixtures/policy-update.response.json")],
    [{ kind: "company", action: "invitation-create", id: companyId }, "invitation-create", "invitation-create.request.json",
      fixture("v1.3/fixtures/invitation-create.request.json"), fixture("v1.3/fixtures/invitation-create.response.json")],
  ];
  for (const [resource, operation, label, body, answer] of cases) {
    const f = handler(answer);
    const response = await run(f, post(`/api/matrix/v1/companies/${companyId}/${label}`, body, "1.3"), resource);
    assert.equal(response.status, 200, label);
    const invitation = operation === "invitation-create";
    assert.equal(f.calls[0]!.name, invitation ? "company_admin_command_wire" : "company_admin_command", label);
    if (invitation) assert.equal(f.calls[0]!.args.p_wire, "1.3", label);
    assert.equal(f.calls[0]!.args.p_operation, operation, label);
    assert.deepEqual(f.calls[0]!.args.p_input, body, label);
  }
});

const v110 = (name: string) => fixture(`v1.10/fixtures/${name}`);

test("1.10 capability probe lists 1.10 after the implemented prefix", async () => {
  const f = handler(null);
  const response = await run(f, get("/api/matrix/v1/company-capabilities", "1.10"),
    { kind: "company", action: "company-capabilities" });
  assert.equal(response.status, 200);
  assert.equal(response.body.schemaVersion, 11);
  assert.equal(response.body.supportedWireVersions.at(-1), "1.10");
  assert.ok(!response.body.supportedWireVersions.includes("1.9"), "1.9 stays unadvertised without email");
  assert.deepEqual(response.body.features, { directoryInvitations: true });
  assert.deepEqual(f.calls, []);
});

test("1.10 create sends the Matrix user ID to the wire-keyed authority and never a principal", async () => {
  const body = v110("invitation-create.request.json");
  const f = handler(v110("invitation-create.response.json"));
  const response = await run(f, post(`/api/matrix/v1/companies/${companyId}/invitations`, body, "1.10"),
    { kind: "company", action: "invitation-create", id: companyId });
  assert.equal(response.status, 200);
  assert.equal(response.body.invitation.targetHandle, null);
  assert.deepEqual(f.calls, [{ name: "company_admin_command_wire", args: { p_actor: actor.principal, p_wire: "1.10",
    p_operation: "invitation-create", p_company: companyId, p_subject: null, p_input: body } }]);
});

test("1.10 create refuses handle, principal and malformed input before RPC", async () => {
  for (const name of ["invitation-create-handle.request.json", "invitation-create-principal.request.json",
    "invitation-create-uppercase.request.json", "invitation-create-owner.request.json"]) {
    const f = handler(null);
    const response = await run(f, post(`/api/matrix/v1/companies/${companyId}/invitations`, v110(name), "1.10"),
      { kind: "company", action: "invitation-create", id: companyId });
    assert.equal(response.status, 400, name);
    assert.deepEqual(f.calls, [], name);
  }
  const old = handler(null);
  assert.notEqual((await run(old, post(`/api/matrix/v1/companies/${companyId}/invitations`,
    v110("invitation-create.request.json"), "1.3"), { kind: "company", action: "invitation-create", id: companyId })).status, 200);
  assert.deepEqual(old.calls, [], "1.3 never forwards a Matrix ID");
});

test("1.10 never answers with a 1.3 body, and 1.3 never with a handle-less one", async () => {
  const bad110 = handler(fixture("v1.3/fixtures/invitation-create.response.json"));
  assert.equal((await run(bad110, post(`/api/matrix/v1/companies/${companyId}/invitations`,
    v110("invitation-create.request.json"), "1.10"), { kind: "company", action: "invitation-create", id: companyId })).status, 503);
  const bad13 = handler({ ...v110("invitation-accept.response.json"), schemaVersion: 4 });
  assert.equal((await run(bad13, post("/accept", { requestId, action: "accept" }, "1.3"),
    { kind: "company", action: "invitation-accept", id: companyId, invitationId })).status, 503);
});

test("1.10 reselects the snapshot and invitation mutations; other admin routes stay closed", async () => {
  const read = handler(v110("admin.snapshot.response.json"));
  const snapshot = await run(read, get(`/api/matrix/v1/companies/${companyId}/administration`, "1.10"),
    { kind: "company", action: "admin-read", id: companyId });
  assert.equal(snapshot.status, 200);
  assert.equal(read.calls[0]!.name, "company_admin_command_wire");
  assert.equal(read.calls[0]!.args.p_wire, "1.10");
  assert.equal(read.calls[0]!.args.p_operation, "read");

  const cases: Array<[MatrixCompanyResource, Record<string, unknown>, unknown, string]> = [
    [{ kind: "company", action: "invitation-accept", id: companyId, invitationId }, { requestId, action: "accept" },
      v110("invitation-accept.response.json"), "invitation-accept"],
    [{ kind: "company", action: "invitation-resend", id: companyId, invitationId }, { requestId },
      v110("invitation-resend.response.json"), "invitation-resend"],
  ];
  for (const [resource, body, answer, operation] of cases) {
    const f = handler(answer);
    const response = await run(f, post("/x", body, "1.10"), resource);
    assert.equal(response.status, 200, operation);
    assert.deepEqual(f.calls[0]!.args, { p_actor: actor.principal, p_wire: "1.10", p_operation: operation,
      p_company: companyId, p_subject: invitationId, p_input: body });
  }

  const cancel13 = handler(fixture("v1.3/fixtures/invitation-mutation-declined.response.json"));
  await run(cancel13, post("/cancel", { requestId, action: "cancel" }, "1.4"),
    { kind: "company", action: "invitation-cancel", id: companyId, invitationId });
  assert.equal(cancel13.calls[0]!.args.p_wire, "1.3", "every 1.3-shaped wire is guarded as 1.3");

  const closed = handler(null);
  assert.equal((await run(closed, post("/role", fixture("v1.3/fixtures/role-change.request.json"), "1.10"),
    { kind: "company", action: "role-change", id: companyId })).status, 404);
  assert.equal((await run(closed, get(`/api/matrix/v1/companies/${companyId}/invite-links`, "1.10"),
    { kind: "company", action: "invite-link-list", id: companyId })).status, 404);
  assert.deepEqual(closed.calls, []);
});

test("invitation mutations bind the route id and never accept a mismatched action", async () => {
  const answer = fixture("v1.3/fixtures/invitation-mutation-declined.response.json");
  const f = handler(answer);
  const declined = await run(f, post("/decline", { requestId, action: "decline" }, "1.3"),
    { kind: "company", action: "invitation-decline", id: companyId, invitationId });
  assert.equal(declined.status, 200);
  assert.equal(f.calls[0]!.args.p_subject, invitationId);
  assert.equal(f.calls[0]!.args.p_operation, "invitation-decline");

  const bad = handler(answer);
  assert.equal((await run(bad, post("/decline", { requestId, action: "accept" }, "1.3"),
    { kind: "company", action: "invitation-decline", id: companyId, invitationId })).status, 400);
  assert.deepEqual(bad.calls, []);
});

test("new typed refusals stay on new wires and unsupported wires are closed before RPC", async () => {
  const typed = handler(new MatrixAuthorityError(404, undefined, undefined, undefined, "invite_link_unavailable"));
  const refused = await run(typed, post("/preview", { token: "a".repeat(43) }, "1.2"),
    { kind: "company", action: "invite-link-preview" });
  assert.deepEqual(refused.body, { error: "matrix_404", details: { reason: "invite_link_unavailable" } });

  const closed = handler(null);
  assert.equal((await run(closed, post("/preview", { token: "a".repeat(43) }, "1.1"),
    { kind: "company", action: "invite-link-preview" })).status, 404);
  assert.deepEqual(closed.calls, []);
});

test("1.4 channel reads select browse, admitted directory, snapshot, and member RPCs", async () => {
  const cases: Array<[MatrixCompanyResource, string, unknown]> = [
    [{ kind: "company", action: "browse-channels", id: companyId }, "browse",
      fixture("v1.4/fixtures/channel-browse.response.json")],
    [{ kind: "company", action: "list-channels", id: companyId }, "directory",
      fixture("v1.4/fixtures/channel-admitted-directory.response.json")],
    [{ kind: "company", action: "read-channel", id: companyId,
      channelId: "14000000-0000-4000-8000-000000000002" }, "read",
      fixture("v1.4/fixtures/channel-admitted-public.snapshot.json")],
    [{ kind: "company", action: "channel-members", id: companyId,
      channelId: "14000000-0000-4000-8000-000000000002" }, "members",
      fixture("v1.4/fixtures/channel-members.response.json")],
  ];
  for (const [resource, operation, answer] of cases) {
    const f = handler(answer, { channels: true });
    const response = await run(f, get("/channels", "1.4"), resource);
    assert.equal(response.status, 200, operation);
    assert.equal(response.headers.get("Atum-Channel-Publish-Exposes-Prior-History"), operation === "read" ? "true" : null);
    assert.equal(f.calls[0]!.name, "company_channel_read_v14", operation);
    assert.equal(f.calls[0]!.args.p_operation, operation);
  }
});

test("1.6 routes probe directly while ordered discovery omits them", async () => {
  const browse = handler(fixture("v1.6/fixtures/channel-browse-empty-channel.response.json"),
    { channels: true, conversations: false });
  const discovered = await run(browse, get("/api/matrix/v1/company-capabilities"),
    { kind: "company", action: "company-capabilities" });
  assert.deepEqual(discovered.body.supportedWireVersions, ["1", "1.1", "1.2", "1.3", "1.4"]);
  const browsed = await run(browse, get("/channels/browse", "1.6"),
    { kind: "company", action: "browse-channels", id: companyId });
  assert.equal(browsed.status, 200);
  assert.deepEqual(browse.calls[0], { name: "company_channel_read_v16", args: {
    p_actor: actor.principal, p_company: companyId, p_channel: null, p_operation: "browse",
  } });
  assert.equal(browsed.body.channels[0].channelGeneration, 4);
  assert.equal(browsed.body.channels[0].memberCount, 0);

  const invitations = handler(fixture("v1.6/fixtures/invitation-self-directory.response.json"),
    { channels: true, conversations: false });
  const listed = await run(invitations, get("/api/matrix/v1/company-invitations", "1.6"),
    { kind: "company", action: "invitation-self-directory" });
  assert.equal(listed.status, 200);
  assert.deepEqual(invitations.calls[0], { name: "company_invitation_self_read_v16",
    args: { p_actor: actor.principal } });
  assert.deepEqual(Object.keys(listed.body.invitations[0]).sort(),
    ["companyDisplayName", "companyId", "expiresAt", "id", "role"]);

  const old = handler(fixture("v1.4/fixtures/channel-browse.response.json"), { channels: true });
  assert.equal((await run(old, get("/channels/browse", "1.5"),
    { kind: "company", action: "browse-channels", id: companyId })).status, 200);
  assert.equal(old.calls[0]!.name, "company_channel_read_v14");
});

test("1.7 set_avatar sends only the authenticated actor, company, and closed MXC input", async () => {
  const body = fixture("v1.7/fixtures/set-avatar.request.json");
  const answer = fixture("v1.7/fixtures/set-avatar.response.json");
  const f = handler(answer);
  const changed = await run(f, post(`/api/matrix/v1/companies/${companyId}/set-avatar`, body, "1.7"),
    { kind: "company", action: "set-avatar", id: companyId });
  assert.equal(changed.status, 200);
  assert.deepEqual(changed.body, answer);
  assert.deepEqual(f.calls, [{ name: "company_set_avatar", args: {
    p_actor: actor.principal, p_company: companyId, p_input: body,
  } }]);

  for (const invalid of [
    { ...body, avatarUri: "https://cdn.atum.app/logo.png" },
    { ...body, actor: actor.principal },
    { ...body, bytes: "iVBORw0KGgo=" },
  ]) {
    const refused = handler(answer);
    assert.equal((await run(refused, post("/set-avatar", invalid, "1.7"),
      { kind: "company", action: "set-avatar", id: companyId })).status, 400);
    assert.deepEqual(refused.calls, []);
  }

  const disabled = handler(answer, { admin: false });
  assert.equal((await run(disabled, post("/set-avatar", body, "1.7"),
    { kind: "company", action: "set-avatar", id: companyId })).status, 503);
  assert.deepEqual(disabled.calls, []);

  const old = handler(answer);
  assert.equal((await run(old, post("/set-avatar", body, "1.6"),
    { kind: "company", action: "set-avatar", id: companyId })).status, 404);
  assert.deepEqual(old.calls, []);
});

test("1.8 serves every collection through a bounded opaque cursor page", async () => {
  const channelId = "18000000-0000-4000-8000-000000000002";
  const cases: Array<[MatrixCompanyResource, string, string, string, string | null]> = [
    [{ kind: "company", action: "admin-read", id: companyId }, "members", "members-page.response.json",
      `/administration?collection=members&limit=25`, null],
    [{ kind: "company", action: "admin-read", id: companyId }, "invitations", "invitations-page.response.json",
      `/administration?collection=invitations`, null],
    [{ kind: "company", action: "invite-link-list", id: companyId }, "invite_links", "invite-links-page.response.json",
      `/invite-links`, null],
    [{ kind: "company", action: "browse-channels", id: companyId }, "public_channels", "public-channels-page.response.json",
      `/channels/browse`, null],
    [{ kind: "company", action: "list-channels", id: companyId }, "admitted_channels", "admitted-channels-page.response.json",
      `/channels`, null],
    [{ kind: "company", action: "channel-members", id: companyId, channelId }, "channel_members",
      "channel-members-page.response.json", `/channels/${channelId}/members`, channelId],
    [{ kind: "company", action: "conversation-directory", id: companyId }, "conversations", "conversations-page.response.json",
      `/conversations`, null],
  ];
  for (const [resource, collection, file, path, expectedChannel] of cases) {
    const answer = { ...fixture(`v1.8/fixtures/${file}`), nextCursor: null };
    const f = handler(answer, { channels: true, conversations: true });
    const response = await run(f, get(path, "1.8"), resource);
    assert.equal(response.status, 200, collection);
    assert.equal(response.body.collection, collection);
    assert.equal(response.body.schemaVersion, 9);
    assert.deepEqual(f.calls[0], { name: "company_workspace_list_v18", args: {
      p_actor: actor.principal, p_collection: collection, p_company: companyId, p_channel: expectedChannel,
      p_after_rank: null, p_after_created_at: null, p_after_id: null,
      p_limit: path.includes("limit=25") ? 25 : 100,
    } }, collection);
  }

  const members = fixture("v1.8/fixtures/members-page.response.json");
  const rawCursor = { rank: 0, createdAt: "2026-10-31T03:04:05.000Z", id: invitationId };
  const paged = handler({ ...members, nextCursor: rawCursor });
  const first = await run(paged, get("/administration?collection=members&limit=1", "1.8"),
    { kind: "company", action: "admin-read", id: companyId });
  assert.equal(first.status, 200);
  assert.match(first.body.nextCursor, /^[A-Za-z0-9_-]+$/u);
  const second = await run(paged, get(`/administration?collection=members&limit=1&cursor=${first.body.nextCursor}`, "1.8"),
    { kind: "company", action: "admin-read", id: companyId });
  assert.equal(second.status, 200);
  assert.deepEqual(paged.calls[1]?.args, {
    p_actor: actor.principal, p_collection: "members", p_company: companyId, p_channel: null,
    p_after_rank: 0, p_after_created_at: rawCursor.createdAt, p_after_id: invitationId, p_limit: 1,
  });

  const wrongRoute = await run(paged,
    get(`/invite-links?cursor=${first.body.nextCursor}`, "1.8"),
    { kind: "company", action: "invite-link-list", id: companyId });
  assert.equal(wrongRoute.status, 400);
  assert.equal(paged.calls.length, 2);
});

test("the 1.6 browse consumer joins through the existing closed 1.4 command authority", async () => {
  const channelId = "14000000-0000-4000-8000-000000000002";
  const join = fixture("v1.4/fixtures/channel-join.request.json");
  const f = handler(fixture("v1.4/fixtures/channel-command.response.json"), { channels: true });
  const joined = await run(f, post("/channels/join", join, "1.4"),
    { kind: "company", action: "join-channel", id: companyId, channelId });
  assert.equal(joined.status, 200);
  assert.deepEqual(f.calls[0], { name: "company_channel_command_v14", args: {
    p_actor: actor.principal, p_company: companyId, p_channel: channelId, p_input: join,
  } });

  const directProbeConsumer = handler(fixture("v1.4/fixtures/channel-command.response.json"), { channels: true });
  const joinedFromBrowse = await run(directProbeConsumer, post("/channels/join", join, "1.6"),
    { kind: "company", action: "join-channel", id: companyId, channelId });
  assert.equal(joinedFromBrowse.status, 200);
  assert.deepEqual(directProbeConsumer.calls[0], { name: "company_channel_command_v14", args: {
    p_actor: actor.principal, p_company: companyId, p_channel: channelId, p_input: join,
  } });

  const invite = fixture("v1.4/fixtures/channel-invite.request.json");
  const invitation = handler(fixture("v1.4/fixtures/channel-invitation.response.json"), { channels: true });
  assert.equal((await run(invitation, post("/channels/invite", invite, "1.4"),
    { kind: "company", action: "invite-channel", id: companyId, channelId })).status, 200);
});

test("1.5 conversation routes preserve participant sets and hidden state", async () => {
  const conversationId = "15000000-0000-4000-8000-000000000010";
  const open = fixture("v1.5/fixtures/conversation-open.request.json");
  const opened = handler(fixture("v1.5/fixtures/conversation-open.response.json"), { channels: true, conversations: true });
  assert.equal((await run(opened, post("/conversations", open, "1.5"),
    { kind: "company", action: "conversation-open", id: companyId })).status, 200);
  assert.equal(opened.calls[0]!.name, "company_conversation_command_v15");
  assert.equal(opened.calls[0]!.args.p_operation, "open");

  const directory = handler(fixture("v1.5/fixtures/conversation-directory.response.json"),
    { channels: true, conversations: true });
  assert.equal((await run(directory, get("/conversations", "1.5"),
    { kind: "company", action: "conversation-directory", id: companyId })).status, 200);

  const hiddenBody = fixture("v1.5/fixtures/conversation-hidden.request.json");
  const hidden = handler(fixture("v1.5/fixtures/conversation-hidden.response.json"),
    { channels: true, conversations: true });
  assert.equal((await run(hidden, post("/conversations/hidden", hiddenBody, "1.5"),
    { kind: "company", action: "conversation-hidden", id: companyId, conversationId })).status, 200);
});

test("company-drive-files 1.2 routes preserve the target union and closed lifecycle", async () => {
  const fileCompanyId = "51200000-0000-4000-8000-000000000001";
  const fileId = "51200000-0000-4000-8000-000000000004";
  const cases: Array<[MatrixCompanyResource, string, string, string, string]> = [
    [{ kind: "company", action: "reserve-file-v12", id: fileCompanyId }, "reserve-private-channel.request.json",
      "reserve.response.json", "company_drive_file_reserve_v12", "1.2"],
    [{ kind: "company", action: "publish-file-v12", id: fileCompanyId, fileId }, "publish.request.json",
      "publish.response.json", "company_drive_file_publish_v12", "1.3"],
    [{ kind: "company", action: "status-file-v12", id: fileCompanyId, fileId }, "status.request.json",
      "status.response.json", "company_drive_file_status_v12", "1.4"],
    [{ kind: "company", action: "download-grant-file-v12", id: fileCompanyId, fileId }, "download-grant.request.json",
      "download-grant.response.json", "company_drive_file_download_grant_v12", "1.5"],
    [{ kind: "company", action: "preview-file-v12", id: fileCompanyId, fileId }, "preview.request.json",
      "preview.response.json", "company_drive_file_preview_v12", "1.5"],
  ];
  for (const [resource, requestName, responseName, rpcName, wire] of cases) {
    const requestBody = fileFixture(requestName);
    const f = handler(fileFixture(responseName), { channels: true, conversations: true, files: true });
    const response = await run(f, post("/files", requestBody, wire), resource);
    assert.equal(response.status, 200, rpcName);
    assert.equal(response.headers.get("Vary"), "Atum-Company-Wire", rpcName);
    assert.deepEqual(f.calls[0], { name: rpcName, args: { p_actor: actor.principal, p_input: requestBody } }, rpcName);
  }
});

test("file v1.2 preview pending and unsupported wires fail closed without provider material", async () => {
  const fileCompanyId = "51200000-0000-4000-8000-000000000001";
  const fileId = "51200000-0000-4000-8000-000000000004";
  const body = fileFixture("preview.request.json");
  const pending = handler({ _error: "preview_unavailable" }, { conversations: true, files: true });
  const unavailable = await run(pending, post("/files/preview", body, "1.2"),
    { kind: "company", action: "preview-file-v12", id: fileCompanyId, fileId });
  assert.deepEqual({ status: unavailable.status, body: unavailable.body }, { status: 503, body: {
    schemaVersion: 2, status: 503, headers: { cacheControl: "no-store" },
    body: { errcode: "matrix_unavailable", reason: "preview_unavailable" },
  } });

  const closed = handler(fileFixture("preview.response.json"), { conversations: true, files: true });
  assert.equal((await run(closed, post("/files/preview", body, "1.1"),
    { kind: "company", action: "preview-file-v12", id: fileCompanyId, fileId })).status, 404);
  assert.deepEqual(closed.calls, []);
});

test("direct channel profile creates and adds on public/private channels; legacy stays frozen", async () => {
  const pack = new URL("../../../../spec/company-channel-command/v1.1/fixtures/", import.meta.url);
  const read = (name: string) => JSON.parse(readFileSync(new URL(name, pack), "utf8"));
  const channelId = read("create.response.json").channelId;
  for (const wire of ["1.4", "1.5", "1.6", "1.8"]) {
    for (const visibility of ["public", "private"]) {
      const body = read(`create-${visibility}.request.json`);
      const f = handler(read("create.response.json"), { channels: true });
      const request = post("/channels", body, wire);
      request.headers.set("Atum-Company-Channel-Command", "1.1");
      assert.equal((await run(f, request, { kind: "company", action: "create-channel", id: companyId })).status, 200);
      assert.deepEqual(f.calls[0], { name: "company_channel_command_v15", args: {
        p_actor: actor.principal, p_company: companyId, p_channel: null, p_input: body,
      } });
    }
  }
  const f = handler(read("add.response.json"), { channels: true });
  const request = post("/channels/members", read("add.request.json"), "1.4");
  request.headers.set("Atum-Company-Channel-Command", "1.1");
  assert.equal((await run(f, request, { kind: "company", action: "channel-members", id: companyId, channelId })).status, 200);
  assert.equal(f.calls[0]?.name, "company_channel_command_v15");
  const legacy = handler(null, { channels: true });
  assert.equal((await run(legacy, post("/channels", read("create-public.request.json"), "1.4"),
    { kind: "company", action: "create-channel", id: companyId })).status, 503);
  const duplicate = post("/channels", read("duplicate.request.json"), "1.4");
  duplicate.headers.set("Atum-Company-Channel-Command", "1.1");
  assert.equal((await run(legacy, duplicate, { kind: "company", action: "create-channel", id: companyId })).status, 400);
  const disabled = handler(null, { channels: false });
  assert.equal((await run(disabled, request, { kind: "company", action: "channel-members", id: companyId, channelId })).status, 503);
  assert.equal(legacy.calls.length, 0);
  assert.equal(disabled.calls.length, 0);
});

const policyFixture = (name: string) => JSON.parse(readFileSync(
  new URL(`../../../../spec/company-policy/v1.1/fixtures/${name}.json`, import.meta.url), "utf8"));
test("policy profile updates through existing company policy endpoint", async () => {
  const f = handler(policyFixture("update.response"));
  const request = post(`/companies/${companyId}/policy`, policyFixture("update.request"), "1.3");
  request.headers.set("Atum-Company-Policy", "1.1");
  const result = await run(f, request, { kind: "company", action: "policy-update", id: companyId });
  assert.equal(result.status, 200);
  assert.equal(f.calls[0]!.name, "company_admin_command_policy_v11");
  assert.deepEqual(f.calls[0]!.args.p_input, policyFixture("update.request"));
  assert.equal(result.body.policy.privateChannelMembership, "members");
});
test("policy profile rejects invalid values before RPC", async () => {
  const f = handler(null);
  const request = post(`/companies/${companyId}/policy`, policyFixture("invalid.request"), "1.3");
  request.headers.set("Atum-Company-Policy", "1.1");
  const result = await run(f, request, { kind: "company", action: "policy-update", id: companyId });
  assert.equal(result.status, 400);
  assert.deepEqual(f.calls, []);
});
test("policy profile reads through existing administration endpoint", async () => {
  const snapshot = fixture("v1.3/fixtures/admin-snapshot.response.json");
  snapshot.company.policy = policyFixture("update.response").policy;
  const f = handler(snapshot);
  const request = get(`/companies/${companyId}/administration`, "1.3");
  request.headers.set("Atum-Company-Policy", "1.1");
  const result = await run(f, request, { kind: "company", action: "admin-read", id: companyId });
  assert.equal(result.status, 200);
  assert.equal(f.calls[0]!.name, "company_admin_command_policy_v11");
  assert.deepEqual(result.body.company.policy, snapshot.company.policy);
});
test("unsupported policy profile refuses before RPC", async () => {
  const f = handler(null);
  const request = get(`/companies/${companyId}/administration`, "1.3");
  request.headers.set("Atum-Company-Policy", "9");
  const result = await run(f, request, { kind: "company", action: "admin-read", id: companyId });
  assert.equal(result.status, 400);
  assert.deepEqual(f.calls, []);
});

test("operation-specific invite readiness reports each method and verified-email gate", async () => {
  for (const [options, expected] of [
    [{ email: { active: false } }, { directoryInvite: "ready", emailInvite: "delivery_unavailable", emailCreation: "ready", inviteLink: "ready", emailAutoClaim: "verification_required" }],
    [{ inviteLinkOrigin: "invalid" }, { directoryInvite: "ready", emailInvite: "not_configured", emailCreation: "not_configured", inviteLink: "not_configured", emailAutoClaim: "verification_required" }],
    [{}, { directoryInvite: "ready", emailInvite: "not_configured", emailCreation: "not_configured", inviteLink: "ready", emailAutoClaim: "verification_required" }],
    [{ admin: false }, { directoryInvite: "inactive", emailInvite: "inactive", emailCreation: "inactive", inviteLink: "inactive", emailAutoClaim: "verification_required" }],
  ] as const) {
    const f = handler({}, options);
    const request = get("/company-capabilities", "1.3");
    request.headers.set("Atum-Company-Invites", "1");
    const result = await run(f, request, { kind: "company", action: "company-capabilities" });
    assert.equal(result.status, 200);
    assert.deepEqual(result.body, { schemaVersion: 1, emailDelivery: "not_implemented", ...expected });
  }
});
test("company invitation policy uses successor profile on existing endpoint", async () => {
  const input = policyFixture("update.request");
  input.policy.companyInvitations = "members";
  const output = { ...policyFixture("update.response"), policy: input.policy };
  const f = handler(output);
  const request = post(`/companies/${companyId}/policy`, input, "1.3");
  request.headers.set("Atum-Company-Policy", "1.2");
  const result = await run(f, request, { kind: "company", action: "policy-update", id: companyId });
  assert.equal(result.status, 200);
  assert.equal(f.calls[0]!.name, "company_admin_command_policy_v12");
  assert.deepEqual(result.body.policy, input.policy);
});

test("visibility conversion uses its own closed request and response on the modern channel wire", async () => {
  const channelId = "18000000-0000-4000-8000-000000000009";
  const requestId = "18000000-0000-4000-8000-000000000010";
  const resource: MatrixCompanyResource = { kind: "company", action: "set-channel-visibility", id: companyId, channelId };
  const body = { requestId, visibility: "private", expectedChannelGeneration: 7 };
  const result = { schemaVersion: 1, channelId, visibility: "private", channelGeneration: 8,
    metadataRevision: 3, replayed: false };
  const f = handler(result, { channels: true });
  const response = await run(f, post("/channels/set-visibility", body, "1.4"), resource);
  assert.equal(response.status, 200);
  assert.deepEqual(response.body, result);
  assert.deepEqual(f.calls, [{
    name: "company_channel_set_visibility", args: {
      p_actor: actor.principal, p_company: companyId, p_channel: channelId, p_input: body,
    },
  }]);

  for (const input of [{ ...body, expectedChannelGeneration: 1.5 },
    { ...body, actor: actor.principal }, { ...body, visibility: "world_readable" }]) {
    assert.equal((await run(f, post("/channels/set-visibility", input, "1.4"), resource)).status, 400);
  }
  assert.equal(f.calls.length, 1);
  const mismatched = handler({ ...result, visibility: "public" }, { channels: true });
  assert.equal((await run(mismatched, post("/channels/set-visibility", body, "1.4"), resource)).status, 503);
});

test("group conversion uses an authenticated, closed, opt-in wire", async t => {
  const flag = "ATUM_TEAM_SPACE_GROUP_DM_CONVERSION";
  const before = process.env[flag];
  t.after(() => { if (before === undefined) delete process.env[flag]; else process.env[flag] = before; });
  const conversationId = linkId;
  const resource = { kind: "company", action: "conversation-convert", id: companyId, conversationId } as const;
  const path = `/api/matrix/v1/companies/${companyId}/conversations/${conversationId}/convert`;
  const input = { requestId, displayName: "Room", memberRef: "f".repeat(43), expectedConversationGeneration: 1 };
  const receipt = { schemaVersion: 1, channelId: conversationId, roomId: "!original:example",
    channelGeneration: 2, replayed: false };
  const f = handler(receipt, { conversations: true });

  delete process.env[flag];
  assert.equal((await run(f, post(path, input, "1.8"), resource)).status, 503);
  process.env[flag] = "true";
  assert.equal((await run(f, post(path, { ...input, roomId: "!attacker:example" }, "1.8"), resource)).status, 400);
  assert.equal(f.calls.length, 0);
  const success = await run(f, post(path, input, "1.8"), resource);
  assert.equal(success.status, 200);
  assert.equal(success.headers.get("Atum-Group-DM-Conversion"), "true");
  assert.deepEqual(success.body, receipt);
  assert.deepEqual(f.calls, [{ name: "company_group_dm_convert",
    args: { p_actor: actor.principal, p_company: companyId, p_conversation: conversationId, p_input: input } }]);
});
