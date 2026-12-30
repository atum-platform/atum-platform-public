// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  enabled: true,
  betaEnabled: false,
  beta: "granted" as "granted" | "denied" | "unavailable",
  access: "active" as "active" | "inactive" | "unavailable",
  ensureResult: {
    membership: {
      membership_id: "49000000-0000-4000-8000-000000000099",
      membership_status: "active",
      has_verified_email: true,
      has_verified_phone: false,
    },
  } as { membership: Record<string, unknown> } | { error: string },
  accessCheck: vi.fn(),
  betaCheck: vi.fn(),
  ensure: vi.fn(),
  ensureIdentity: vi.fn(),
  identityResult: { identity: { handle: "owner-1234" } } as
    { identity: Record<string, unknown> } | { error: string },
  getUser: vi.fn(),
  bearerUser: {
    id: "49000000-0000-4000-8000-000000000001",
    email: "owner@example.test",
    email_confirmed_at: "2026-08-15T00:00:00Z",
    phone: null,
    phone_confirmed_at: null,
  } as Record<string, unknown> | null,
  getUserError: null as { code: string; message: string } | null,
  clientOptions: [] as Record<string, unknown>[],
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/account-membership-access", () => ({
  accountMembershipAccess: state.accessCheck.mockImplementation(async () => state.access),
}));
vi.mock("@/lib/account-membership", () => ({
  accountMembershipEnabled: vi.fn(() => state.enabled),
  ensureAccountMembership: state.ensure.mockImplementation(async () => state.ensureResult),
  membershipErrorStatus: vi.fn((error: string) => {
    if (error === "membership_sync_failed") return 503;
    if (error === "identifier_conflict") return 409;
    if (error === "identifier_invalid") return 422;
    return 403;
  }),
}));
vi.mock("@/lib/beta-access", () => ({
  closedBetaEnabled: vi.fn(() => state.betaEnabled),
  betaAccess: state.betaCheck.mockImplementation(async () => state.beta),
}));
vi.mock("@/lib/identity", () => ({
  ensureIdentity: state.ensureIdentity.mockImplementation(async () => state.identityResult),
}));
vi.mock("@/lib/supabase/config", () => ({
  getSupabaseConfig: vi.fn(() => ({ url: "http://127.0.0.1:55321", anonKey: "local-anon" })),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: vi.fn(() => ({})),
}));
vi.mock("@supabase/supabase-js", () => ({
  createClient: vi.fn((_url: string, _key: string, options: Record<string, unknown>) => {
    state.clientOptions.push(options);
    const user = state.bearerUser;
    return {
      auth: {
        getUser: state.getUser.mockImplementation(async () => ({
          data: { user },
          error: state.getUserError,
        })),
      },
    };
  }),
}));

import { authorizeDesktop, sharedDeviceCredential } from "@/lib/desktop-http";

beforeEach(() => {
  state.enabled = true;
  state.betaEnabled = false;
  state.beta = "granted";
  state.access = "active";
  state.ensureResult = {
    membership: {
      membership_id: "49000000-0000-4000-8000-000000000099",
      membership_status: "active",
      has_verified_email: true,
      has_verified_phone: false,
    },
  };
  state.accessCheck.mockClear();
  state.betaCheck.mockClear();
  state.ensure.mockClear();
  state.ensureIdentity.mockClear();
  state.identityResult = { identity: { handle: "owner-1234" } };
  state.getUser.mockClear();
  state.bearerUser = {
    id: "49000000-0000-4000-8000-000000000001",
    email: "owner@example.test",
    email_confirmed_at: "2026-08-15T00:00:00Z",
    phone: null,
    phone_confirmed_at: null,
  };
  state.getUserError = null;
  state.clientOptions = [];
});

describe("desktop-http authorizeDesktop", () => {
  it("rechecks active membership on every authenticated desktop bearer request", async () => {
    const result = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
      headers: { authorization: "Bearer user-token" },
    }));
    expect(result).toMatchObject({ userId: "49000000-0000-4000-8000-000000000001", token: "user-token" });
    expect(state.getUser).toHaveBeenCalledWith("user-token");
    expect(state.accessCheck).toHaveBeenCalledOnce();
    expect(state.clientOptions).toHaveLength(2);
    expect(state.clientOptions[0]).not.toHaveProperty("global");
    expect(state.clientOptions[1]).toMatchObject({
      global: { headers: { Authorization: "Bearer user-token" } },
    });
  });

  it.each([undefined, "", "Basic credentials", "Bearer malformed token"])(
    "rejects a missing or malformed Authorization value without token validation: %j",
    async (authorization) => {
      const headers = new Headers();
      if (authorization !== undefined) headers.set("authorization", authorization);
      const result = await authorizeDesktop(new Request("http://atum.test/api/identity/apps", { headers }));
      if (!result.response) throw new Error("malformed authorization unexpectedly succeeded");
      expect(result.response.status).toBe(401);
      await expect(result.response.json()).resolves.toMatchObject({ error: { code: "unauthorized" } });
      expect(state.getUser).not.toHaveBeenCalled();
    },
  );

  it("maps invalid and expired verified-token failures without exposing the credential", async () => {
    const rawToken = "never-log-this-bearer";
    const warning = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    const information = vi.spyOn(console, "info").mockImplementation(() => undefined);
    try {
      state.bearerUser = null;
      state.getUserError = { code: "bad_jwt", message: "invalid token" };
      const invalid = await authorizeDesktop(new Request("http://atum.test/api/identity/apps", {
        headers: { authorization: `Bearer ${rawToken}` },
      }));
      if (!invalid.response) throw new Error("invalid token unexpectedly succeeded");
      expect(invalid.response.status).toBe(401);
      await expect(invalid.response.json()).resolves.toMatchObject({ error: { code: "unauthorized" } });

      state.getUserError = { code: "bad_jwt", message: "JWT expired" };
      const expired = await authorizeDesktop(new Request("http://atum.test/api/identity/apps", {
        headers: { authorization: `Bearer ${rawToken}` },
      }));
      if (!expired.response) throw new Error("expired token unexpectedly succeeded");
      await expect(expired.response.json()).resolves.toMatchObject({ error: { code: "token_expired" } });
      expect(JSON.stringify([warning.mock.calls, information.mock.calls])).not.toContain(rawToken);
    } finally {
      warning.mockRestore();
      information.mockRestore();
    }
  });

  it("bootstraps a missing desktop membership and identity only on the session seam", async () => {
    state.access = "inactive";
    const result = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
      headers: { authorization: "Bearer user-token" },
    }), { bootstrap: true });
    expect(result).toMatchObject({ userId: "49000000-0000-4000-8000-000000000001" });
    expect(state.ensure).toHaveBeenCalledOnce();
    expect(state.ensureIdentity).toHaveBeenCalledOnce();

    state.ensure.mockClear();
    state.ensureIdentity.mockClear();
    const blocked = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/conversations", {
      headers: { authorization: "Bearer user-token" },
    }));
    if (!blocked.response) throw new Error("non-session route unexpectedly bootstrapped");
    expect(blocked.response.status).toBe(401);
    expect(state.ensure).not.toHaveBeenCalled();
    expect(state.ensureIdentity).not.toHaveBeenCalled();
  });

  it("does not rewrite membership on an active session bootstrap", async () => {
    const result = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
      headers: { authorization: "Bearer user-token" },
    }), { bootstrap: true });
    expect(result).toMatchObject({ userId: "49000000-0000-4000-8000-000000000001" });
    expect(state.ensure).not.toHaveBeenCalled();
    expect(state.ensureIdentity).toHaveBeenCalledOnce();
  });

  it("fails closed when bootstrap sees suspended, deleted, or unavailable identity state", async () => {
    state.access = "inactive";
    for (const membershipError of ["membership_suspended", "membership_deleted"] as const) {
      state.ensureResult = { error: membershipError };
      const result = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
        headers: { authorization: "Bearer user-token" },
      }), { bootstrap: true });
      if (!result.response) throw new Error(`${membershipError} unexpectedly authorized`);
      expect(result.response.status).toBe(403);
    }

    state.ensureResult = {
      membership: {
        membership_id: "49000000-0000-4000-8000-000000000099",
        membership_status: "active",
        has_verified_email: true,
        has_verified_phone: false,
      },
    };
    state.identityResult = { error: "identity_load_failed" };
    const unavailable = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
      headers: { authorization: "Bearer user-token" },
    }), { bootstrap: true });
    if (!unavailable.response) throw new Error("identity failure unexpectedly authorized");
    expect(unavailable.response.status).toBe(503);
  });

  it("enforces beta access before any desktop bootstrap write", async () => {
    state.betaEnabled = true;
    state.beta = "denied";
    state.access = "inactive";
    const denied = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
      headers: { authorization: "Bearer user-token" },
    }), { bootstrap: true });
    if (!denied.response) throw new Error("beta-denied user unexpectedly authorized");
    expect(denied.response.status).toBe(403);
    await expect(denied.response.json()).resolves.toMatchObject({
      error: { code: "forbidden", details: { reason: "beta_access_required" } },
    });
    expect(state.ensure).not.toHaveBeenCalled();
    expect(state.ensureIdentity).not.toHaveBeenCalled();

    state.beta = "unavailable";
    const unavailable = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
      headers: { authorization: "Bearer user-token" },
    }), { bootstrap: true });
    if (!unavailable.response) throw new Error("unavailable beta authority unexpectedly authorized");
    expect(unavailable.response.status).toBe(503);
  });

  it("does not call beta authority while the gate is off", async () => {
    const result = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
      headers: { authorization: "Bearer user-token" },
    }));
    expect(result).toMatchObject({ userId: "49000000-0000-4000-8000-000000000001" });
    expect(state.betaCheck).not.toHaveBeenCalled();
  });

  it("maps inactive and unavailable bearer checks to stable desktop errors", async () => {
    state.access = "inactive";
    const inactive = await authorizeDesktop(new Request("http://atum.test", {
      headers: { authorization: "Bearer user-token" },
    }));
    if (!inactive.response) throw new Error("inactive membership unexpectedly authorized");
    expect(inactive.response.status).toBe(401);
    await expect(inactive.response.json()).resolves.toMatchObject({ error: { code: "unauthorized" } });

    state.access = "unavailable";
    const unavailable = await authorizeDesktop(new Request("http://atum.test", {
      headers: { authorization: "Bearer user-token" },
    }));
    if (!unavailable.response) throw new Error("unavailable membership unexpectedly authorized");
    expect(unavailable.response.status).toBe(503);
    await expect(unavailable.response.json()).resolves.toMatchObject({ error: { code: "auth_unavailable" } });
  });

  it("preserves existing desktop behavior while the membership flag is off", async () => {
    state.enabled = false;
    const result = await authorizeDesktop(new Request("http://atum.test", {
      headers: { authorization: "Bearer user-token" },
    }));
    expect(result).toMatchObject({ userId: "49000000-0000-4000-8000-000000000001" });
    expect(state.clientOptions).toHaveLength(1);
    expect(state.clientOptions[0]).not.toHaveProperty("global");
    expect(state.accessCheck).not.toHaveBeenCalled();
  });
});

describe("desktop-http sharedDeviceCredential", () => {
  it("returns a valid 43-character base64url device credential header", () => {
    const valid = "A0_z-".repeat(8) + "abc";
    const request = new Request("http://atum.test/api/managed-model/reservations", {
      headers: { "x-atum-device-credential": valid },
    });
    expect(sharedDeviceCredential(request)).toBe(valid);
  });

  it.each([undefined, "", "a".repeat(42), "a".repeat(44), `${"a".repeat(42)}!`])(
    "throws plain unauthorized Error for invalid header value: %j",
    (credential) => {
      const headers = new Headers();
      if (credential !== undefined) headers.set("x-atum-device-credential", credential);
      const request = new Request("http://atum.test/api/managed-model/reservations", { headers });
      expect(() => sharedDeviceCredential(request)).toThrowError(new Error("unauthorized"));
    },
  );
});
