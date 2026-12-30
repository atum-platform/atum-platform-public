// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { ensureIdentity } from "@/lib/identity";

function serviceWith(existing: Record<string, unknown> | null) {
  const updates: Array<Record<string, unknown>> = [];
  const service = {
    schema: () => ({
      from: () => ({
        select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: existing, error: null }) }) }),
        update: (patch: Record<string, unknown>) => {
          updates.push(patch);
          return { eq: () => ({ select: () => ({ single: async () => ({ data: { ...existing, ...patch }, error: null }) }) }) };
        },
        insert: () => ({ select: () => ({ single: async () => ({ data: existing, error: null }) }) }),
      }),
    }),
  };
  return { service: service as never, updates };
}

const user = { id: "77000000-0000-4000-8000-000000000001", user_metadata: { full_name: "Google Name" } } as never;

describe("ensureIdentity and a person-set display name", () => {
  it("still seeds a never-chosen name from auth metadata", async () => {
    const { service, updates } = serviceWith({
      user_id: "77000000-0000-4000-8000-000000000001", handle: "an-sen-7701", display_name: "Old",
      phone_discoverable: true, display_name_customized: false,
    });
    const result = await ensureIdentity(user, service);
    expect("identity" in result && result.identity.display_name).toBe("Google Name");
    expect(updates).toEqual([{ display_name: "Google Name" }]);
  });

  it("never overwrites a name the person chose themselves", async () => {
    const { service, updates } = serviceWith({
      user_id: "77000000-0000-4000-8000-000000000001", handle: "an-sen-7701", display_name: "Nguyễn Minh",
      phone_discoverable: true, display_name_customized: true,
    });
    const result = await ensureIdentity(user, service);
    expect("identity" in result && result.identity.display_name).toBe("Nguyễn Minh");
    expect(updates).toEqual([]);
  });
});
