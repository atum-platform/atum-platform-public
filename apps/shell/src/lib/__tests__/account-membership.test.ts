// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import {
  accountMembershipEnabled,
  ensureAccountMembership,
  membershipErrorStatus,
  membershipFingerprints,
} from "../account-membership";

const rawKey = Buffer.alloc(32, 7).toString("base64url");
const user = {
  id: "47000000-0000-4000-8000-000000000001",
  email: " Owner@Example.Test ",
  email_confirmed_at: "2026-08-14T00:00:00Z",
  phone: "+84 912 345 678",
  phone_confirmed_at: "2026-08-14T00:00:00Z",
};

function serviceResult(result: { data: unknown; error: unknown }) {
  const single = vi.fn().mockResolvedValue(result);
  const rpc = vi.fn(() => ({ single }));
  return { service: { schema: vi.fn(() => ({ rpc })) } as never, rpc, single };
}

describe("account membership boundary", () => {
  it("stays dark unless the server-only flag is exact", () => {
    expect(accountMembershipEnabled({ ATUM_ACCOUNT_MEMBERSHIP_ENABLED: "true" })).toBe(true);
    expect(accountMembershipEnabled({ ATUM_ACCOUNT_MEMBERSHIP_ENABLED: "TRUE" })).toBe(false);
    expect(accountMembershipEnabled({})).toBe(false);
  });

  it("normalizes verified identifiers and emits only domain-separated opaque fingerprints", () => {
    const first = membershipFingerprints(user, rawKey);
    const second = membershipFingerprints({ ...user, email: "owner@example.test", phone: "84912345678" }, rawKey);
    expect(first).toEqual(second);
    expect(first).toMatchObject({
      emailFingerprint: expect.stringMatching(/^\\x[0-9a-f]{64}$/u),
      phoneFingerprint: expect.stringMatching(/^\\x[0-9a-f]{64}$/u),
      fingerprintVersion: 1,
    });
    expect((first as { emailFingerprint: string }).emailFingerprint)
      .not.toBe((first as { phoneFingerprint: string }).phoneFingerprint);
    expect(JSON.stringify(first)).not.toContain("owner@example.test");
    expect(JSON.stringify(first)).not.toContain("912345678");
  });

  it("fails closed on missing key, unverified identifiers, and invalid verified phone", () => {
    expect(membershipFingerprints(user, "too-short")).toEqual({ error: "membership_configuration_missing" });
    expect(membershipFingerprints({ email: user.email, email_confirmed_at: undefined, phone: undefined, phone_confirmed_at: undefined }, rawKey))
      .toEqual({ error: "identifier_unverified" });
    expect(membershipFingerprints({ email: undefined, email_confirmed_at: undefined, phone: "123", phone_confirmed_at: user.phone_confirmed_at }, rawKey))
      .toEqual({ error: "identifier_invalid" });
  });

  it("passes only UUID and opaque fingerprints to the membership RPC", async () => {
    const membership = {
      membership_id: "47000000-0000-4000-8000-000000000099",
      membership_status: "active",
      has_verified_email: true,
      has_verified_phone: true,
    };
    const state = serviceResult({ data: membership, error: null });
    await expect(ensureAccountMembership(user, state.service, rawKey)).resolves.toEqual({ membership });
    expect(state.rpc).toHaveBeenCalledWith("ensure_account_membership", {
      target_user_id: user.id,
      target_email_fingerprint: expect.stringMatching(/^\\x[0-9a-f]{64}$/u),
      target_phone_fingerprint: expect.stringMatching(/^\\x[0-9a-f]{64}$/u),
      target_fingerprint_version: 1,
    });
    expect(JSON.stringify(state.rpc.mock.calls)).not.toContain("Owner@Example.Test");
    expect(JSON.stringify(state.rpc.mock.calls)).not.toContain("912 345 678");
  });

  it("maps database conflicts and lifecycle stops without returning provider detail", async () => {
    for (const [message, expected] of [
      ["account_membership_identifier_conflict", "identifier_conflict"],
      ["account_membership_identifier_unverified", "identifier_unverified"],
      ["account_membership_suspended", "membership_suspended"],
      ["account_membership_deleted", "membership_deleted"],
      ["private database detail", "membership_sync_failed"],
    ] as const) {
      const state = serviceResult({ data: null, error: { message } });
      await expect(ensureAccountMembership(user, state.service, rawKey)).resolves.toEqual({ error: expected });
    }
  });

  it("rejects malformed success rows and assigns stable HTTP classes", async () => {
    const state = serviceResult({ data: { membership_status: "active" }, error: null });
    await expect(ensureAccountMembership(user, state.service, rawKey)).resolves
      .toEqual({ error: "membership_sync_failed" });
    expect(membershipErrorStatus("identifier_conflict")).toBe(409);
    expect(membershipErrorStatus("identifier_invalid")).toBe(422);
    expect(membershipErrorStatus("membership_suspended")).toBe(403);
    expect(membershipErrorStatus("membership_configuration_missing")).toBe(503);
  });
});
