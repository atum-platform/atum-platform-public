// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const OWNER_ID = "42000000-0000-4000-8000-000000000001";
const state = vi.hoisted(() => ({ claims: 0, messageReads: 0, approved: false }));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-registration", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-registration")>("@/lib/app-registration"),
  resolveAppRegistration: async (slug: string) => state.approved
    ? (await import("@/lib/__tests__/registration-fixture")).registrationFixture(slug)
    : { status: "feature_unavailable" },
}));

vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: { id: OWNER_ID } } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({
    from: () => {
      state.messageReads += 1;
      return { select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: null }) }) }) };
    },
  }) }),
}));
vi.mock("@/lib/specialists/dispatch", () => ({
  claimSpecialistTurnJob: async () => { state.claims += 1; return null; },
  processSpecialistTurnJob: async () => "completed",
}));

import { POST } from "./route";

function request() {
  return new Request("https://atum.test/api/specialists/andy/turn", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ message_id: "42000000-0000-4000-8000-000000000030" }),
  });
}

describe("Andy direct turn authority", () => {
  beforeEach(() => {
    state.claims = 0;
    state.messageReads = 0;
    process.env.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED = "true";
    delete process.env.ATUM_ANDY_CANARY_USER_IDS;
  });
  afterEach(() => {
    delete process.env.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED;
    delete process.env.ATUM_ANDY_CANARY_USER_IDS;
  });

  it("rejects an unapproved direct route before reading a message or claiming a job", async () => {
    process.env.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED = "false";
    const response = await POST(request(), { params: Promise.resolve({ specialist: "andy" }) });
    expect(response.status).toBe(403);
    expect(state.messageReads).toBe(0);
    expect(state.claims).toBe(0);
  });

  it("ignores legacy cohort membership when approval is absent", async () => {
    process.env.ATUM_ANDY_CANARY_USER_IDS = OWNER_ID;
    process.env.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED = "false";
    const response = await POST(request(), { params: Promise.resolve({ specialist: "andy" }) });
    expect(response.status).toBe(403);
    expect(state.messageReads).toBe(0);
  });
});
