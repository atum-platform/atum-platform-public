// @vitest-environment node
import { AppIntakeErrorSchema } from "@atum-platform/app-protocol";
import { describe, expect, it, vi } from "vitest";
import { dbError, fakeService, intakeVectors, clone, sha256, type RpcHandler } from "./test-support";

vi.mock("server-only", () => ({}));

const admin = await import("./admin");
const { parseDeveloperToken } = await import("./tokens");

const ADMIN_ONE = "11111111-1111-4111-8111-111111111111";
const ADMIN_TWO = "22222222-2222-4222-8222-222222222222";
const ADMIN_IDS = `${ADMIN_ONE},${ADMIN_TWO}`;
const DEV = "65300000-0000-4000-8000-00000000000a";
const ID = "5d0c1f0e-7a3b-4c2d-9e1f-0a1b2c3d4e5f";
const ORIGIN = "https://atum.test";

const session = (id: string | null) => ({ auth: { getUser: async () => ({ data: { user: id ? { id } : null } }) } });
function deps(handlers: Record<string, RpcHandler>, user: string | null = ADMIN_ONE) {
  const fake = fakeService(handlers);
  return { fake, dependencies: { auth: session(user), service: fake.client, adminIds: ADMIN_IDS } };
}
const post = (path: string, body: unknown, headers: Record<string, string> = {}) => new Request(`${ORIGIN}${path}`, {
  method: "POST",
  headers: { "content-type": "application/json", origin: ORIGIN, ...headers },
  body: JSON.stringify(body),
});
async function expectError(response: Response, status: number, code: string) {
  expect(response.status).toBe(status);
  expect(response.headers.get("cache-control")).toBe("no-store");
  const body = await response.json();
  expect(AppIntakeErrorSchema.safeParse(body).success, JSON.stringify(body)).toBe(true);
  expect(body.error).toBe(code);
}
const adminView = (state = "accepted") => ({
  ...clone(intakeVectors.status.responses.find((entry: { name: string }) => entry.name === "pending review").body.submission),
  state, developer: DEV, app_id: null, reviewed_by: `admin:${ADMIN_ONE}`, review_operator_label: null, owner: null,
});

describe("operator authentication (look-pack pattern)", () => {
  it("hides every operator route from a non-admin and a signed-out caller, and is unavailable without a client", async () => {
    for (const user of [null, "33333333-3333-4333-8333-333333333333"]) {
      const { fake, dependencies } = deps({}, user);
      await expectError(await admin.adminListSubmissions(new Request(`${ORIGIN}/api/admin/apps/submissions`), dependencies), 404, "not_found");
      await expectError(await admin.adminReviewSubmission(post(`/x`, { decision: "accept" }), ID, dependencies), 404, "not_found");
      await expectError(await admin.adminIssueDeveloperToken(post(`/x`, {}), DEV, dependencies), 404, "not_found");
      expect(fake.calls).toEqual([]);
    }
    await expectError(await admin.adminListSubmissions(new Request(`${ORIGIN}/x`), { auth: null, service: null }), 503, "temporarily_unavailable");
  });

  it("requires a same-origin JSON body for every mutation", async () => {
    const { fake, dependencies } = deps({ app_submission_review: () => adminView() });
    await expectError(await admin.adminReviewSubmission(post("/x", { decision: "accept" }, { origin: "https://evil.example" }), ID, dependencies),
      422, "invalid_request");
    await expectError(await admin.adminReviewSubmission(post("/x", { decision: "accept" }, { "content-type": "text/plain" }), ID, dependencies),
      422, "invalid_request");
    await expectError(await admin.adminReviewSubmission(post("/x", { decision: "accept", pad: "x".repeat(5_000) }), ID, dependencies),
      413, "payload_too_large");
    expect(fake.calls).toEqual([]);
  });
});

describe("submissions", () => {
  it("lists with a validated filter and reads one", async () => {
    const { fake, dependencies } = deps({ app_submission_admin_list: () => [adminView()], app_submission_admin_read: () => adminView() });
    const listed = await admin.adminListSubmissions(new Request(`${ORIGIN}/api/admin/apps/submissions?state=pending_review&limit=5`), dependencies);
    expect(listed.status).toBe(200);
    expect(fake.calls[0]).toEqual({ name: "app_submission_admin_list", args: { p_state: "pending_review", p_limit: 5 } });
    for (const query of ["?state=bogus", "?limit=0", "?limit=101", "?developer=x"]) {
      await expectError(await admin.adminListSubmissions(new Request(`${ORIGIN}/api/admin/apps/submissions${query}`), dependencies),
        422, "invalid_request");
    }
    expect((await admin.adminReadSubmission(ID, dependencies)).status).toBe(200);
    await expectError(await admin.adminReadSubmission("nope", dependencies), 404, "not_found");
  });

  it("decides a review as the session's admin, with the label kept separate; two admins stay distinct", async () => {
    for (const [user, label] of [[ADMIN_ONE, "release desk"], [ADMIN_TWO, "release desk"]] as const) {
      const { fake, dependencies } = deps({ app_submission_review: () => ({ ...adminView(), replayed: false }) }, user);
      const response = await admin.adminReviewSubmission(post("/x", { decision: "accept", operator_label: label }), ID, dependencies);
      expect(response.status).toBe(200);
      expect((await response.json()).submission).not.toHaveProperty("replayed");
      expect(fake.calls[0]!.args).toEqual({
        p_admin: `admin:${user}`, p_operator_label: label, p_submission: ID, p_decision: "accept", p_reason: null,
      });
    }
  });

  it("refuses an actor in the body and an inconsistent decision", async () => {
    const { fake, dependencies } = deps({});
    for (const body of [
      { decision: "accept", reviewed_by: "admin:x" },
      { decision: "accept", reason: "policy" },
      { decision: "reject" },
      { decision: "approve" },
    ]) {
      await expectError(await admin.adminReviewSubmission(post("/x", body), ID, dependencies), 422, "invalid_request");
    }
    expect(fake.calls).toEqual([]);
  });

  it.each([
    ["app_intake:stale_revision", "PT409", 409, "stale_revision"],
    ["app_intake:origin_owned", "PT403", 403, "origin_owned"],
    ["app_intake:invalid_state", "PT409", 409, "invalid_state"],
    ["app_intake:not_found", "P0002", 404, "not_found"],
  ])("maps a review refusal %s", async (message, code, status, error) => {
    const { dependencies } = deps({ app_submission_review: () => { throw dbError(message, code); } });
    await expectError(await admin.adminReviewSubmission(post("/x", { decision: "reject", reason: "policy" }), ID, dependencies), status, error);
  });
});

describe("developers and tokens", () => {
  it("registers a developer, then suspends", async () => {
    const { fake, dependencies } = deps({
      app_developer_create: () => ({ principal: DEV, state: "active", created_at: "2026-12-15T00:00:00.000Z", replayed: false }),
      app_developer_set_state: (args) => ({ principal: DEV, state: args.p_state }),
    });
    const created = await admin.adminUpsertDeveloper(post("/x", { principal: DEV }), dependencies);
    expect(created.status).toBe(201);
    const suspended = await admin.adminUpsertDeveloper(post("/x", { principal: DEV, state: "suspended", operator_label: "trust desk" }), dependencies);
    expect((await suspended.json()).developer.state).toBe("suspended");
    expect(fake.calls.at(-1)!.args).toEqual({ p_admin: `admin:${ADMIN_ONE}`, p_operator_label: "trust desk", p_principal: DEV, p_state: "suspended" });
    await expectError(await admin.adminUpsertDeveloper(post("/x", { principal: "not-a-uuid" }), dependencies), 422, "invalid_request");
  });

  it("issues a token shown once: the database receives only its digest", async () => {
    const { fake, dependencies } = deps({ app_developer_token_issue: (args) => ({ key_id: args.p_key_id, prefix: `atumdev_${String(args.p_key_id)}` }) });
    const response = await admin.adminIssueDeveloperToken(post("/x", { expires_at: "2027-06-01T00:00:00.000Z" }), DEV, dependencies);
    expect(response.status).toBe(201);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const body = await response.json();
    const parsed = parseDeveloperToken(body.token)!;
    expect(parsed).not.toBeNull();
    const args = fake.calls[0]!.args;
    expect(args).toEqual({
      p_admin: `admin:${ADMIN_ONE}`, p_operator_label: null, p_principal: DEV,
      p_key_id: parsed.keyId, p_digest: sha256(body.token), p_expires_at: "2027-06-01T00:00:00.000Z",
    });
    expect(JSON.stringify(args)).not.toContain(body.token);
  });

  it("rotates with a bounded predecessor overlap and revokes", async () => {
    const { fake, dependencies } = deps({
      app_developer_token_rotate: (args) => ({ key_id: args.p_key_id, predecessor_key_id: args.p_predecessor_key_id }),
      app_developer_token_revoke: (args) => ({ key_id: args.p_key_id, revoked_at: "2026-12-15T00:00:00.000Z", replayed: false }),
    });
    const rotated = await admin.adminIssueDeveloperToken(post("/x", {
      rotate: { predecessor_key_id: "AAAAAAAAAAAA", revoke_predecessor_at: "2026-12-15T12:00:00.000Z" },
    }), DEV, dependencies);
    expect(rotated.status).toBe(201);
    expect(fake.calls[0]!.name).toBe("app_developer_token_rotate");
    expect(fake.calls[0]!.args).toMatchObject({ p_predecessor_key_id: "AAAAAAAAAAAA", p_revoke_predecessor_at: "2026-12-15T12:00:00.000Z" });
    const revoked = await admin.adminRevokeDeveloperToken(post("/x", {}), "AAAAAAAAAAAA", dependencies);
    expect((await revoked.json()).credential).not.toHaveProperty("replayed");
    await expectError(await admin.adminRevokeDeveloperToken(post("/x", {}), "bad", dependencies), 404, "not_found");
    await expectError(await admin.adminIssueDeveloperToken(post("/x", { rotate: { predecessor_key_id: "short" } }), DEV, dependencies),
      422, "invalid_request");
  });

  it("maps a refused rotation (overlap past 24 hours, unknown predecessor)", async () => {
    const { dependencies } = deps({ app_developer_token_rotate: () => { throw dbError("app_intake:not_found:predecessor", "P0002"); } });
    await expectError(await admin.adminIssueDeveloperToken(post("/x", { rotate: { predecessor_key_id: "AAAAAAAAAAAA" } }), DEV, dependencies),
      404, "not_found");
    const late = deps({ app_developer_token_rotate: () => { throw dbError("app_intake:invalid_request:token", "22023"); } });
    await expectError(await admin.adminIssueDeveloperToken(post("/x", {
      rotate: { predecessor_key_id: "AAAAAAAAAAAA", revoke_predecessor_at: "2099-01-01T00:00:00.000Z" },
    }), DEV, late.dependencies), 422, "invalid_request");
  });
});
