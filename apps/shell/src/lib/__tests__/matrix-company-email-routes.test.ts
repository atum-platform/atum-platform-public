import { describe, expect, it, vi } from "vitest";

import { MatrixAuthorityError } from "../matrix-authority.ts";
import { matrixCompanyWorkspace } from "../matrix-company-workspace.ts";

const owner = { issuer: "https://auth.atumplatform.com/", subject: "01J00000000000000000000001",
  principal: "18000000-0000-4000-8000-000000000001" };
const companyId = "18000000-0000-4000-8000-000000000002";
const requestId = "18000000-0000-4000-8000-000000000003";

function workspace(options: { active?: boolean; delivery?: boolean; createError?: MatrixAuthorityError } = {}) {
  const create = vi.fn(async () => {
    if (options.createError) throw options.createError;
    return { schemaVersion: 10, invitationId: "18000000-0000-4000-8000-000000000004",
      state: "accepted", mailStatus: "accepted", expiresAt: 1_800_604_800, replayed: false };
  });
  const claim = vi.fn(async () => ({ schemaVersion: 10, outcomes: [], replayed: false }));
  const mailStatus = vi.fn(async () => ({ schemaVersion: 10, invitationId: "18000000-0000-4000-8000-000000000004",
    mailStatus: "sent", sentAt: 1_800_000_100, failure: null }));
  const handler = matrixCompanyWorkspace(async () => { throw new Error("unexpected RPC"); }, true, false,
    undefined, undefined, undefined, undefined, {
      adminEnabled: () => true,
      channelAdmissionSupported: () => true,
      companyConversationsSupported: () => true,
      channelAdmissionEnabled: () => true,
      companyConversationsEnabled: () => true,
      roomControllerReady: () => true,
      inviteLinkPepper: () => "route-test-pepper-with-at-least-32-bytes",
      inviteLinkOrigin: () => "https://atumplatform.com",
      emailInvitations: { enabled: () => true, deliveryConfigured: () => options.delivery !== false,
        autoClaimState: () => options.active === false ? "verification_required" : "active", create, claim, mailStatus,
        memberAdd: async () => { throw new Error("unexpected member add"); } },
    });
  return { claim, create, handler, mailStatus };
}

function request(path: string, body?: unknown) {
  return new Request(`https://api.example${path}`, { method: body === undefined ? "GET" : "POST",
    headers: { authorization: "Bearer test", "Atum-Company-Wire": "1.9",
      ...(body === undefined ? {} : { "content-type": "application/json" }) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
}

describe("company-workspace/1.9 Shell dispatch", () => {
  it("advertises support separately from auto-claim verification readiness", async () => {
    const f = workspace({ active: false });
    const response = await f.handler(owner, request("/api/matrix/v1/company-capabilities"),
      { kind: "company", action: "company-capabilities" });
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({ schemaVersion: 10, wireVersion: "1.9",
      features: { emailInvitations: true, emailAutoClaim: "verification_required" } });
  });

  it("dispatches create and claim with no client-supplied claim identity", async () => {
    const f = workspace();
    const create = { requestId, email: "person@example.com", locale: "vi" };
    const created = await f.handler(owner, request(`/api/matrix/v1/companies/${companyId}/email-invitations`, create),
      { kind: "company", action: "email-invitation-create", id: companyId });
    expect(created.status).toBe(200);
    expect(f.create).toHaveBeenCalledWith(owner, companyId, create);
    const claim = { requestId };
    const claimed = await f.handler(owner, request("/api/matrix/v1/email-invitations/claim", claim),
      { kind: "company", action: "email-invitation-claim" });
    expect(claimed.status).toBe(200);
    expect(f.claim).toHaveBeenCalledWith(owner, claim);
  });

  it("publishes closed retryability without private identity detail", async () => {
    const f = workspace({ createError: new MatrixAuthorityError(503, undefined, undefined, undefined,
      "email_invite_verification_unavailable") });
    const response = await f.handler(owner, request(`/api/matrix/v1/companies/${companyId}/email-invitations`,
      { requestId, email: "person@example.com", locale: "en" }),
    { kind: "company", action: "email-invitation-create", id: companyId });
    await expect(response.json()).resolves.toEqual({ error: "matrix_503",
      details: { reason: "email_invite_verification_unavailable", retryable: true } });
  });

  describe("invite readiness profile 2 and mail status", () => {
    const invitation = "18000000-0000-4000-8000-000000000004";
    const capabilities = (f: ReturnType<typeof workspace>, profile: string) => f.handler(owner,
      new Request("https://api.example/api/matrix/v1/company-capabilities", { headers: { authorization: "Bearer test",
        "Atum-Company-Wire": "1.3", "Atum-Company-Invites": profile } }), { kind: "company", action: "company-capabilities" });
    const status = (f: ReturnType<typeof workspace>, headers: Record<string, string>, method = "GET") => f.handler(owner,
      new Request(`https://api.example/api/matrix/v1/companies/${companyId}/email-invitations/${invitation}`,
        { method, headers: { authorization: "Bearer test", ...headers } }),
      { kind: "company", action: "email-invitation-status", id: companyId, invitationId: invitation });

    it("keeps profile 1 byte-compatible while sender config exists", async () => {
      const response = await capabilities(workspace({ active: true }), "1");
      await expect(response.json()).resolves.toMatchObject({ schemaVersion: 1, emailInvite: "delivery_unavailable",
        emailDelivery: "not_implemented" });
    });

    it("offers the email method only when creation, sender and automatic claim are all ready", async () => {
      await expect((await capabilities(workspace({ active: true }), "2")).json()).resolves.toMatchObject({
        schemaVersion: 2, emailInvite: "ready", emailCreation: "ready", emailDelivery: "ready", emailAutoClaim: "active" });
      await expect((await capabilities(workspace({ active: false }), "2")).json()).resolves.toMatchObject({
        emailInvite: "verification_required", emailDelivery: "ready", emailAutoClaim: "verification_required" });
      await expect((await capabilities(workspace({ delivery: false }), "2")).json()).resolves.toMatchObject({
        emailInvite: "delivery_unavailable", emailDelivery: "not_configured" });
    });

    it("serves the caller's mail status on wire 1.9 profile 2 only", async () => {
      const f = workspace();
      const ok = await status(f, { "Atum-Company-Wire": "1.9", "Atum-Company-Invites": "2" });
      expect(ok.status).toBe(200);
      await expect(ok.json()).resolves.toMatchObject({ mailStatus: "sent", sentAt: 1_800_000_100, failure: null });
      expect(f.mailStatus).toHaveBeenCalledWith(owner, companyId, invitation);
      expect((await status(f, { "Atum-Company-Wire": "1.9" })).status).toBe(404);
      expect((await status(f, { "Atum-Company-Wire": "1.3", "Atum-Company-Invites": "2" })).status).toBe(404);
      expect((await status(f, { "Atum-Company-Wire": "1.9", "Atum-Company-Invites": "2" }, "POST")).status).toBe(400);
    });
  });
});
