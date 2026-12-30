import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { matrixRpcError } from "./matrix-authority.ts";
import { matrixCompanyWorkspace, type MatrixCompanyResource } from "./matrix-company-workspace.ts";

// company-workspace/1.12 direct add: routing, wire gating, request shaping, email never adds.
const actor = { issuer: "https://mas.example", subject: "owner", principal: "27700000-0000-4000-8000-0000000000a1" };
const companyId = "13000000-0000-4000-8000-000000000003";
const pack = (path: string) => JSON.parse(readFileSync(new URL(`../../../../spec/${path}`, import.meta.url), "utf8"));
const add = (name: string) => pack(`company-direct-add/v1/fixtures/${name}`);

function handler(result: unknown, options: { admin?: boolean; email?: { memberAdd: (input: unknown) => unknown } | false } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const emailCalls: unknown[] = [];
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (result instanceof Error) throw result;
    return result;
  };
  const disabled = { enabled: () => false };
  const workspace = matrixCompanyWorkspace(rpc, true, false, { enabled: () => false, driveServerUrl: () => "https://drive.example" },
    disabled, disabled, disabled, {
      adminEnabled: () => options.admin ?? true,
      channelAdmissionSupported: () => false, companyConversationsSupported: () => false,
      channelAdmissionEnabled: () => false, companyConversationsEnabled: () => false, roomControllerReady: () => false,
      inviteLinkPepper: () => "direct-add-test-pepper-is-at-least-32-bytes",
      inviteLinkOrigin: () => "https://atumplatform.com",
      ...(options.email === false ? {} : { emailInvitations: {
        enabled: () => true, deliveryConfigured: () => true, autoClaimState: () => "verification_required" as const,
        // The only email entry the member-add route may use; `create` (the account-resolving one) must stay untouched.
        memberAdd: async (_owner: unknown, _company: string, input: unknown) => {
          emailCalls.push(input);
          return options.email ? options.email.memberAdd(input) : add("response.invited.json");
        },
        create: async () => { throw new Error("member-add must not use the account-resolving create"); },
        claim: async () => ({ schemaVersion: 10, outcomes: [], replayed: false }),
        mailStatus: async () => ({}),
      } }),
    });
  return { calls, emailCalls, workspace };
}
const headers = (wire?: string) => ({ authorization: "Bearer test", "content-type": "application/json",
  ...(wire ? { "Atum-Company-Wire": wire } : {}) });
const getReq = (wire?: string) => new Request(`https://api.example/api/matrix/v1/companies/${companyId}/member-add`,
  { headers: headers(wire) });
const postReq = (body: unknown, wire: string | null = "1.12") => new Request(`https://api.example/api/matrix/v1/companies/${companyId}/member-add`,
  { method: "POST", headers: headers(wire ?? undefined), body: JSON.stringify(body) });
async function run(f: ReturnType<typeof handler>, request: Request, action: "member-add" | "member-add-readiness") {
  const resource = { kind: "company", action, id: companyId } as MatrixCompanyResource;
  const response = await f.workspace(actor, request, resource);
  return { status: response.status, body: await response.json() as Record<string, any> };
}

test("both routes are invisible off wire 1.12 and never reach SQL", async () => {
  for (const wire of [null, "1.3", "1.10", "1.11"]) {
    const f = handler(add("readiness.allowed.json"));
    assert.equal((await run(f, getReq(wire ?? undefined), "member-add-readiness")).status, 404, `GET ${wire}`);
    assert.equal((await run(f, postReq(add("request.matrix-user.json"), wire), "member-add")).status, 404, `POST ${wire}`);
    assert.deepEqual(f.calls, []);
  }
});

test("readiness is read for the verified caller only and validated on the way out", async () => {
  const f = handler(add("readiness.invite-only.json"));
  const ok = await run(f, getReq("1.12"), "member-add-readiness");
  assert.equal(ok.status, 200);
  assert.deepEqual(ok.body, add("readiness.invite-only.json"));
  assert.deepEqual(f.calls, [{ name: "company_member_add_readiness_v112", args: { p_actor: actor.principal, p_company: companyId } }]);
  const bad = handler(add("readiness.invalid-roles.json"));
  assert.equal((await run(bad, getReq("1.12"), "member-add-readiness")).status, 503);
});

test("a Matrix-ID add sends exactly three fields, with the actor from the token", async () => {
  for (const [name, fixture] of [["added", "response.added.json"], ["already", "response.already-member.json"],
    ["not_allowed", "response.not-allowed.json"], ["roster_full", "response.roster-full.json"],
    ["unknown_user", "response.unknown-user.json"]] as const) {
    const f = handler(add(fixture));
    const request = add("request.matrix-user.json");
    const result = await run(f, postReq(request), "member-add");
    assert.equal(result.status, 200, name);
    assert.deepEqual(result.body, add(fixture), name);
    assert.deepEqual(f.calls, [{ name: "company_member_add_v112", args: { p_actor: actor.principal, p_company: companyId,
      p_input: { requestId: request.requestId, target: { kind: "matrixUser", memberMatrixUser: "@lan:atum.example" },
        role: "member" } } }]);
    assert.deepEqual(f.emailCalls, []);
  }
});

test("a principal, an owner role or a malformed target is refused before SQL", async () => {
  for (const fixture of ["request.invalid-extra.json", "request.invalid-role.json", "request.invalid-target.json"]) {
    const f = handler(add("response.added.json"));
    assert.equal((await run(f, postReq(add(fixture)), "member-add")).status, 400, fixture);
    assert.deepEqual(f.calls, []);
  }
});

test("a response outside the contract (an unknown-user detail) is never forwarded", async () => {
  const f = handler(add("response.invalid-unknown-user-detail.json"));
  assert.equal((await run(f, postReq(add("request.matrix-user.json")), "member-add")).status, 503);
});

test("an email target never adds: it takes the invitation path and answers invited", async () => {
  const f = handler(add("response.added.json"));
  const request = add("request.email.json");
  const result = await run(f, postReq(request), "member-add");
  assert.equal(result.status, 200);
  assert.deepEqual(result.body, add("response.invited.json"));
  assert.deepEqual(Object.keys(result.body).sort(), ["expiresAt", "invitationId", "outcome", "replayed", "schemaVersion"]);
  assert.deepEqual(f.calls, []);
  assert.deepEqual(f.emailCalls, [{ requestId: request.requestId, email: "lan@example.com", locale: "vi", role: "member" }]);
});

test("an email admin request is refused by the schema before any service", async () => {
  const f = handler(null);
  assert.equal((await run(f, postReq(add("request.invalid-email-admin.json")), "member-add")).status, 400);
  assert.deepEqual(f.emailCalls, []);
  const off = handler(null, { email: false });
  assert.equal((await run(off, postReq(add("request.email.json")), "member-add")).status, 503);
});

test("an email not_allowed or replayed answer passes through in the contract shape", async () => {
  for (const fixture of ["response.not-allowed.json", "response.invited.json"]) {
    const f = handler(null, { email: { memberAdd: () => ({ ...add(fixture), replayed: true }) } });
    const result = await run(f, postReq(add("request.email.json")), "member-add");
    assert.equal(result.status, 200, fixture);
    assert.equal(result.body.replayed, true, fixture);
  }
  const leak = handler(null, { email: { memberAdd: () => ({ ...add("response.invited.json"), accountExists: true }) } });
  assert.equal((await run(leak, postReq(add("request.email.json")), "member-add")).status, 503);
});

test("team administration off refuses both routes before SQL", async () => {
  const f = handler(add("readiness.allowed.json"), { admin: false });
  assert.equal((await run(f, getReq("1.12"), "member-add-readiness")).status, 503);
  assert.equal((await run(f, postReq(add("request.matrix-user.json")), "member-add")).status, 503);
  assert.deepEqual(f.calls, []);
});

test("capabilities profile 3 adds directAdd; profiles 1 and 2 keep their bytes", async () => {
  const resource = { kind: "company", action: "company-capabilities" } as MatrixCompanyResource;
  const capabilities = async (profile: string, admin: boolean) => {
    const f = handler({}, { admin });
    const response = await f.workspace(actor, new Request("https://api.example/api/matrix/v1/company-capabilities",
      { headers: { authorization: "Bearer test", "Atum-Company-Wire": "1.3", "Atum-Company-Invites": profile } }), resource);
    return { status: response.status, body: await response.json() as Record<string, unknown> };
  };
  const on = await capabilities("3", true);
  assert.equal(on.status, 200);
  assert.equal(on.body.schemaVersion, 3);
  assert.equal(on.body.directAdd, "ready");
  assert.equal((await capabilities("3", false)).body.directAdd, "inactive");
  const two = await capabilities("2", true);
  assert.equal(two.body.schemaVersion, 2);
  assert.equal("directAdd" in two.body, false);
  const one = await capabilities("1", true);
  assert.equal(one.body.schemaVersion, 1);
  assert.equal("directAdd" in one.body, false);
  assert.equal((await capabilities("4", true)).status, 400);
  // Everything profile 3 carries beyond profile 2 is the one field.
  const { schemaVersion: _a, directAdd: _b, ...rest3 } = on.body;
  const { schemaVersion: _c, ...rest2 } = two.body;
  assert.deepEqual(rest3, rest2);
});

test("policy 1.3 reads and writes through the existing administration endpoints", async () => {
  const update = pack("company-policy/v1.3/fixtures/update.request.json");
  const response = pack("company-policy/v1.3/fixtures/update.response.json");
  const f = handler(response);
  const request = new Request(`https://api.example/api/matrix/v1/companies/${companyId}/policy`, { method: "POST",
    headers: { ...headers("1.3"), "Atum-Company-Policy": "1.3" }, body: JSON.stringify(update) });
  const result = await f.workspace(actor, request, { kind: "company", action: "policy-update", id: companyId });
  assert.equal(result.status, 200);
  assert.equal(f.calls[0]!.name, "company_admin_command_policy_v13");
  assert.deepEqual(f.calls[0]!.args.p_input, update);
  assert.equal((await result.json() as any).policy.directMemberAdd, "members");

  const without = { ...update, policy: { ...update.policy } };
  delete without.policy.directMemberAdd;
  const refused = handler(response);
  const bad = await refused.workspace(actor, new Request(`https://api.example/api/matrix/v1/companies/${companyId}/policy`, {
    method: "POST", headers: { ...headers("1.3"), "Atum-Company-Policy": "1.3" }, body: JSON.stringify(without) }),
    { kind: "company", action: "policy-update", id: companyId });
  assert.equal(bad.status, 400);
  assert.deepEqual(refused.calls, []);

  const snapshot = handler(pack("company-policy/v1.3/fixtures/read.response.json"));
  const read = await snapshot.workspace(actor, new Request(`https://api.example/api/matrix/v1/companies/${companyId}/administration`,
    { headers: { ...headers("1.3"), "Atum-Company-Policy": "1.3" } }), { kind: "company", action: "admin-read", id: companyId });
  assert.equal(read.status, 200);
  assert.equal(snapshot.calls[0]!.name, "company_admin_command_policy_v13");
});

test("policy 1.2 clients still reach the 1.2 command", async () => {
  const f = handler(pack("company-policy/v1.2/fixtures/read.response.json"));
  const read = await f.workspace(actor, new Request(`https://api.example/api/matrix/v1/companies/${companyId}/administration`,
    { headers: { ...headers("1.3"), "Atum-Company-Policy": "1.2" } }), { kind: "company", action: "admin-read", id: companyId });
  assert.equal(read.status, 200);
  assert.equal(f.calls[0]!.name, "company_admin_command_policy_v12");
});

test("the fresh-request budget is a 429 member_add_limited with Retry-After and no target detail", async () => {
  const limited = matrixRpcError({ code: "PT429", message: "member_add_limited", details: "2252" });
  assert.equal(limited.status, 429);
  const f = handler(limited);
  const response = await f.workspace(actor, postReq(add("request.matrix-user.json")),
    { kind: "company", action: "member-add", id: companyId } as MatrixCompanyResource);
  assert.equal(response.status, 429);
  assert.deepEqual(await response.json(), { error: "matrix_429", details: { reason: "member_add_limited" } });
  assert.equal(response.headers.get("Retry-After"), "2252");
  // A real and an unknown target produce byte-identical refusals: the budget runs before the target is looked at.
  const other = handler(limited);
  const second = await other.workspace(actor, postReq({ ...add("request.matrix-user.json"),
    target: { kind: "matrixUser", memberMatrixUser: "@someone-else:atum.example" } }),
    { kind: "company", action: "member-add", id: companyId } as MatrixCompanyResource);
  assert.equal(await second.text(), JSON.stringify({ error: "matrix_429", details: { reason: "member_add_limited" } }));
});
