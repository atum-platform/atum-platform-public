import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { MatrixAuthorityError } from "../matrix-authority.ts";
import { companyEmailInvitations, openEnvelope } from "../matrix-company-email-invitations.ts";

const owner = { issuer: "https://auth.atumplatform.com/", subject: "01J00000000000000000000001",
  principal: "18000000-0000-4000-8000-000000000001" };
const companyId = "18000000-0000-4000-8000-000000000002";
const requestId = "18000000-0000-4000-8000-000000000003";
const invitationId = "18000000-0000-4000-8000-000000000004";
const key = Buffer.alloc(32, 7).toString("base64url");
const pepper = "email-invitation-test-pepper-has-more-than-32-bytes";
const accepted = { schemaVersion: 10, invitationId, state: "accepted", mailStatus: "accepted",
  expiresAt: 1_800_604_800, replayed: false };

let oldFingerprint: string | undefined;
beforeEach(() => {
  oldFingerprint = process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY;
  process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY = Buffer.alloc(32, 9).toString("base64url");
});
afterEach(() => {
  if (oldFingerprint === undefined) delete process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY;
  else process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY = oldFingerprint;
});

function fixture(options: { resolution?: "absent" | "unverified" | "verified"; verifiedFacts?: boolean;
  rpcResult?: unknown; autoClaim?: boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "company_email_invitation_authorize") return true;
    if (name === "company_email_invitation_create") return options.rpcResult ?? accepted;
    if (name === "company_email_invitation_status") return options.rpcResult ?? {
      schemaVersion: 10, invitationId, mailStatus: "sent", sentAt: 1_800_000_100, failure: null };
    if (name === "company_email_invitation_claim") return options.rpcResult ?? {
      schemaVersion: 10, outcomes: [{ companyId, invitationId, state: "claimed", retryable: false }], replayed: false,
    };
    throw new Error(name);
  });
  const resolution = options.resolution ?? "absent";
  const mas = {
    emailByAddress: vi.fn(async email => resolution === "absent" ? { state: "absent" as const }
      : resolution === "unverified" ? { state: "unverified" as const }
      : { state: "verified" as const, email, masUser: "01J00000000000000000000002",
        matrixUser: "@user-0123456789abcdef0123456789abcdef:atumplatform.com" as const,
        proof: "upstream_verified_claim" as const }),
    verifiedEmails: vi.fn(async () => options.verifiedFacts === false ? { state: "unverified" as const }
      : { state: "verified" as const, facts: [{ email: "Person@Example.com", proof: "password_registration" as const }] }),
  };
  const service = companyEmailInvitations({ rpc, mas, config: {
    enabled: () => true,
    verifiedFactsEnabled: () => options.autoClaim ?? true,
    deliveryConfigured: () => true,
    inviteLinkPepper: () => pepper,
    encryptionKey: () => key,
  } });
  return { calls, rpc, service, mas };
}

describe("Team Space email invitation Shell adapter", () => {
  it("authorizes, then queues an address-bound invitation without plaintext", async () => {
    const f = fixture({ resolution: "absent" });
    await expect(f.service.create(owner, companyId,
      { requestId, email: " Person@Example.com ", locale: "vi" })).resolves.toEqual(accepted);
    expect(f.calls.map(call => call.name)).toEqual(["company_email_invitation_authorize", "company_email_invitation_create"]);
    const args = f.calls[1]!.args;
    expect(args.p_target_matrix_user).toBeNull();
    expect(args.p_email_fingerprint).toMatch(/^\\x[0-9a-f]{64}$/u);
    expect(args.p_recipient_ciphertext).toMatch(/^\\x01[0-9a-f]+$/u);
    expect(args.p_token_ciphertext).toMatch(/^\\x01[0-9a-f]+$/u);
    expect(JSON.stringify(args)).not.toContain("person@example.com");
  });

  // Coordinator decision 2026-11-06 (PR #801 round 3): no account-state-dependent FAILURE. Exact-email people search
  // is an approved product feature, so a verified account still gets an in-app directory invitation; an unverified
  // match is treated exactly like an absent address (the old route answered 503 for it).
  it("answers absent, unverified and verified addresses with the same envelope; only a verified match targets an account", async () => {
    const seen: Array<{ result: unknown; calls: Array<{ name: string; args: Record<string, unknown> }> }> = [];
    for (const resolution of ["absent", "unverified", "verified"] as const) {
      const f = fixture({ resolution });
      const result = await f.service.create(owner, companyId, { requestId, email: "person@example.com", locale: "en" });
      seen.push({ result, calls: f.calls });
    }
    for (const item of seen) {
      expect(item.result).toEqual(accepted);
      expect(item.calls.map(call => call.name)).toEqual(["company_email_invitation_authorize", "company_email_invitation_create"]);
    }
    expect(seen[0]!.calls[1]!.args.p_target_matrix_user).toBeNull();
    expect(seen[1]!.calls[1]!.args.p_target_matrix_user).toBeNull();
    expect(seen[2]!.calls[1]!.args.p_target_matrix_user).toBe("@user-0123456789abcdef0123456789abcdef:atumplatform.com");
    const shape = (calls: typeof seen[number]["calls"]) => calls.map(call => [call.name, Object.keys(call.args).sort()]);
    expect(shape(seen[1]!.calls)).toEqual(shape(seen[0]!.calls));
    expect(shape(seen[2]!.calls)).toEqual(shape(seen[0]!.calls));
  });


  it("claims with server-derived fingerprints only", async () => {
    const f = fixture();
    const answer = await f.service.claim(owner, { requestId });
    expect(answer).toMatchObject({ schemaVersion: 10, replayed: false });
    expect(f.calls).toHaveLength(1);
    expect(f.calls[0]!.name).toBe("company_email_invitation_claim");
    expect(f.calls[0]!.args.p_fingerprints).toEqual([{ fingerprint: expect.stringMatching(/^\\x[0-9a-f]{64}$/u), keyVersion: 1 }]);
    expect(JSON.stringify(f.calls[0]!.args)).not.toContain("example.com");
    expect(f.calls[0]!.args).not.toHaveProperty("p_email");
    expect(f.calls[0]!.args).not.toHaveProperty("p_token");
  });

  it("keeps claim fail-closed until the verified-fact gate is active", async () => {
    const f = fixture({ autoClaim: false });
    expect(f.service.autoClaimState()).toBe("verification_required");
    await expect(f.service.claim(owner, { requestId }))
      .rejects.toMatchObject({ status: 503, reason: "email_invite_verification_unavailable" });
    expect(f.calls).toEqual([]);
  });

  it("refuses malformed SQL envelopes", async () => {
    const f = fixture({ rpcResult: { ...accepted, email: "person@example.com" } });
    await expect(f.service.create(owner, companyId, { requestId, email: "person@example.com", locale: "en" }))
      .rejects.toBeInstanceOf(MatrixAuthorityError);
  });
});

describe("Team Space email invitation mail status and sealed envelopes", () => {
  it("opens exactly what create sealed, and nothing under another label or key", async () => {
    const f = fixture({ resolution: "absent" });
    await f.service.create(owner, companyId, { requestId, email: "Person@Example.com", locale: "vi" });
    const args = f.calls[1]!.args;
    expect(openEnvelope("recipient", String(args.p_recipient_ciphertext), key)).toBe("person@example.com");
    const token = openEnvelope("token", String(args.p_token_ciphertext), key);
    expect(token).toMatch(/^[A-Za-z0-9_-]{43}$/u);
    expect(() => openEnvelope("token", String(args.p_recipient_ciphertext), key)).toThrow();
    expect(() => openEnvelope("recipient", String(args.p_recipient_ciphertext), Buffer.alloc(32, 8).toString("base64url"))).toThrow();
    expect(() => openEnvelope("recipient", "\\x01" + "00".repeat(40), key)).toThrow();
  });

  it("reads mail status through the database with the caller's principal and validates the envelope", async () => {
    const f = fixture();
    await expect(f.service.mailStatus(owner, companyId, invitationId)).resolves.toMatchObject({ mailStatus: "sent" });
    expect(f.calls).toEqual([{ name: "company_email_invitation_status",
      args: { p_actor: owner.principal, p_company: companyId, p_invitation: invitationId } }]);
    await expect(f.service.mailStatus(owner, "not-a-uuid", invitationId)).rejects.toMatchObject({ status: 400 });
  });

  it("refuses a status envelope that would leak an address or an unknown state", async () => {
    for (const bad of [
      { schemaVersion: 10, invitationId, mailStatus: "sent", sentAt: 1, failure: null, email: "a@b.co" },
      { schemaVersion: 10, invitationId, mailStatus: "delivered", sentAt: 1, failure: null },
      { schemaVersion: 10, invitationId, mailStatus: "failed", sentAt: null, failure: "bounced" },
    ]) {
      const f = fixture({ rpcResult: bad });
      await expect(f.service.mailStatus(owner, companyId, invitationId)).rejects.toBeInstanceOf(MatrixAuthorityError);
    }
  });

  it("reports delivery configuration independently of creation readiness", () => {
    expect(fixture().service.deliveryConfigured()).toBe(true);
  });
});

it("readiness refuses a missing fingerprint prerequisite", () => {
  const f = fixture();
  expect(f.service.enabled()).toBe(true);
  delete process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY;
  expect(f.service.enabled()).toBe(false);
  expect(f.service.autoClaimState()).toBe("verification_required");
});

describe("member-add email target (PR #801 F1): no account lookup on any path", () => {
  const invited = { schemaVersion: 12, outcome: "invited", invitationId, expiresAt: 1_800_604_800, replayed: false };
  const memberAddFixture = (resolution: "absent" | "unverified" | "verified") => {
    const f = fixture({ resolution, rpcResult: invited });
    f.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      f.calls.push({ name, args });
      if (name === "company_member_add_email_v112") return invited;
      throw new Error(`unexpected ${name}`);
    });
    return f;
  };
  // The service is built by `fixture`; reach the MAS double through a second construction so it can be asserted on.
  const run = async (resolution: "absent" | "unverified" | "verified") => {
    const f = memberAddFixture(resolution);
    const calls = f.calls;
    const result = await f.service.memberAdd(owner, companyId,
      { requestId, email: " Person@Example.com ", locale: "vi", role: "member" });
    return { result, calls };
  };

  it("answers absent, unverified-match and verified-match addresses with the same envelope, status and RPC shape", async () => {
    const [absent, unverified, verified] = await Promise.all([run("absent"), run("unverified"), run("verified")]);
    expect(absent.result).toEqual(invited);
    expect(unverified.result).toEqual(invited);
    expect(verified.result).toEqual(invited);
    const shape = (calls: Array<{ name: string; args: Record<string, unknown> }>) => calls.map(call =>
      [call.name, Object.keys(call.args).sort(), typeof call.args.p_email_fingerprint]);
    expect(shape(unverified.calls)).toEqual(shape(absent.calls));
    expect(shape(verified.calls)).toEqual(shape(absent.calls));
    expect(absent.calls.map(call => call.name)).toEqual(["company_member_add_email_v112"]);
  });

  it("never asks MAS about the address, never authorizes through the resolving path, never passes a target", async () => {
    for (const resolution of ["absent", "unverified", "verified"] as const) {
      const emailByAddress = vi.fn(async () => { throw new Error("the address must not be looked up"); });
      const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
      const service = companyEmailInvitations({
        rpc: async (name, args) => { calls.push({ name, args }); return invited; },
        mas: { emailByAddress, verifiedEmails: vi.fn() } as never,
        config: { enabled: () => true, verifiedFactsEnabled: () => true, deliveryConfigured: () => true,
          inviteLinkPepper: () => pepper, encryptionKey: () => key },
      });
      await expect(service.memberAdd(owner, companyId, { requestId, email: "person@example.com", locale: "en", role: "member" }))
        .resolves.toEqual(invited);
      expect(emailByAddress, resolution).not.toHaveBeenCalled();
      expect(calls.map(call => call.name)).toEqual(["company_member_add_email_v112"]);
      expect(calls[0]!.args).not.toHaveProperty("p_target_matrix_user");
      expect(JSON.stringify(calls[0]!.args)).not.toContain("person@example.com");
      expect(calls[0]!.args.p_role).toBe("member");
    }
  });

  it("refuses an admin role or extra fields before any RPC", async () => {
    const f = memberAddFixture("absent");
    for (const bad of [{ role: "admin" }, { principal: owner.principal }, { role: "owner" }])
      await expect(f.service.memberAdd(owner, companyId,
        { requestId, email: "person@example.com", locale: "en", role: "member", ...bad })).rejects.toMatchObject({ status: 400 });
    expect(f.calls).toEqual([]);
  });
});

