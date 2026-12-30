// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  authorized: true, fails: false, configured: true,
  companyCalls: 0, contactCalls: 0,
  deferred: { company: 0, contact: 0 },
  failure: "recipient person@example.com token secret",
}));

function sweepCounts(deferred: number) {
  return { claimed: 1, sent: 1 - deferred, retried: 0, rejected: 0, unconfirmed: 0, skipped: 0, deferred };
}

vi.mock("server-only", () => ({}));
vi.mock("@/lib/cron-auth", () => ({ isAuthorizedCronRequest: () => state.authorized }));
vi.mock("@/lib/company-email-invitation-sender-runtime", () => ({
  INVITE_MAIL_OPERATOR_ERRORS: ["invite_mail_encryption_key_invalid"],
  runCompanyEmailInvitationSender: () => {
    state.companyCalls += 1;
    if (!state.configured) return null;
    if (state.fails) return Promise.reject(new Error(state.failure));
    return Promise.resolve(sweepCounts(state.deferred.company));
  },
  runContactEmailInvitationSender: () => {
    state.contactCalls += 1;
    return Promise.resolve(sweepCounts(state.deferred.contact));
  },
}));
import { GET, POST } from "./route";

const url = "https://atum.test/api/cron/company-email-invitations";
describe("company email invitation cron", () => {
  beforeEach(() => {
    state.authorized = true;
    state.fails = false;
    state.configured = true;
    state.companyCalls = 0;
    state.contactCalls = 0;
    state.deferred = { company: 0, contact: 0 };
    state.failure = "recipient person@example.com token secret";
    delete process.env.ATUM_COMPANY_INVITE_MAIL_PAUSED;
  });
  it("requires the cron bearer", async () => {
    state.authorized = false;
    expect((await GET(new Request(url))).status).toBe(401);
    expect(state.companyCalls).toBe(0);
    expect(state.contactCalls).toBe(0);
  });
  it("returns aggregate counts only", async () => {
    const response = await POST(new Request(url));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ claimed: 2, sent: 2, retried: 0, rejected: 0, unconfirmed: 0, skipped: 0, deferred: 0 });
    expect(state.companyCalls).toBe(1);
    expect(state.contactCalls).toBe(1);
  });
  it("stays quiet until the sender is configured", async () => {
    state.configured = false;
    const response = await POST(new Request(url));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ configured: false });
    expect(state.contactCalls).toBe(0);
  });
  it("does nothing while paused, but still needs the bearer", async () => {
    process.env.ATUM_COMPANY_INVITE_MAIL_PAUSED = "true";
    expect(await (await POST(new Request(url))).json()).toEqual({ paused: true });
    expect(state.companyCalls).toBe(0);
    expect(state.contactCalls).toBe(0);
    state.authorized = false;
    expect((await POST(new Request(url))).status).toBe(401);
  });
  it("fails closed without echoing the error", async () => {
    state.fails = true;
    const spy = vi.spyOn(console, "error").mockImplementation(() => {});
    const response = await POST(new Request(url));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "invite_mail_unavailable" });
    expect(JSON.stringify(spy.mock.calls)).not.toContain("person@example.com");
    spy.mockRestore();
  });
  it.each(["company", "contact"] as const)("reports unreadable %s rows using aggregate counts only", async (outbox) => {
    state.deferred[outbox] = 1;
    const spy = vi.spyOn(console, "error").mockImplementation(() => {});
    const response = await POST(new Request(url));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({
      error: "invite_mail_unreadable", claimed: 2, sent: 1, retried: 0, rejected: 0, unconfirmed: 0, skipped: 0, deferred: 1,
    });
    expect(spy.mock.calls).toEqual([["company email invitation sweep deferred rows", { error: "invite_mail_unreadable", deferred: 1 }]]);
  });
  it("names a malformed encryption key as the closed operator error", async () => {
    state.fails = true;
    state.failure = "invite_mail_encryption_key_invalid";
    const spy = vi.spyOn(console, "error").mockImplementation(() => {});
    const response = await POST(new Request(url));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "invite_mail_encryption_key_invalid" });
    spy.mockRestore();
  });
});
