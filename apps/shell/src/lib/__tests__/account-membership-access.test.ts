import { describe, expect, it, vi } from "vitest";

import { accountMembershipAccess } from "../account-membership-access";

function client(result: unknown, shouldThrow = false) {
  const rpc = shouldThrow
    ? vi.fn().mockRejectedValue(new Error("network failure"))
    : vi.fn().mockResolvedValue(result);
  return {
    value: { schema: vi.fn(() => ({ rpc })) },
    rpc,
  };
}

describe("account membership request access", () => {
  it("accepts only an explicit true response from the self-bound RPC", async () => {
    const active = client({ data: true, error: null });
    await expect(accountMembershipAccess(active.value)).resolves.toBe("active");
    expect(active.rpc).toHaveBeenCalledWith("has_active_account_membership");

    await expect(accountMembershipAccess(client({ data: false, error: null }).value))
      .resolves.toBe("inactive");
  });

  it("fails closed when the membership boundary errors or returns a malformed value", async () => {
    await expect(accountMembershipAccess(client({ data: null, error: { message: "unavailable" } }).value))
      .resolves.toBe("unavailable");
    await expect(accountMembershipAccess(client({ data: "true", error: null }).value))
      .resolves.toBe("unavailable");
    await expect(accountMembershipAccess(client(null, true).value))
      .resolves.toBe("unavailable");
  });
});
