// @vitest-environment node
import { describe, expect, it, vi } from "vitest";
import type { SupabaseClient } from "@supabase/supabase-js";

vi.mock("server-only", () => ({}));

import {
  ADMIN_CALLBACK_URL,
  type AdminIdentityAdmission,
  type AdminMasConfiguration,
  type AdminOidcClient,
  admitAdminIdentity,
  completeAdminAuthorization,
  createAdminAuthorization,
  lookupCanonicalAdminPrincipal,
  openAdminSession,
  sealAdminOidcTransaction,
  sealAdminSession,
} from "../admin-mas-auth";

const issuer = "https://mas.test/";
const principal = "11111111-1111-4111-8111-111111111111";
const other = "22222222-2222-4222-8222-222222222222";
const subject = "01MASOWNER";
const key = Buffer.alloc(32, 7);
const now = Date.parse("2026-10-31T08:00:00Z");

const config = {
  issuer,
  clientId: "01M68CYB0E8M74M999A0Q220YC",
  callbackUrl: ADMIN_CALLBACK_URL,
  envelopeKey: key,
  matrix: {} as AdminMasConfiguration["matrix"],
} satisfies AdminMasConfiguration;

function admission(overrides: Partial<AdminIdentityAdmission> = {}): AdminIdentityAdmission {
  return {
    issuer,
    allowlist: new Set([principal]),
    lookup: async (actualIssuer, actualSubject) => ({
      issuer: actualIssuer,
      subject: actualSubject,
      principal,
      kind: "human",
      state: "active",
    }),
    userStatus: async () => "active",
    ...overrides,
  };
}

function oidcClient(overrides: Partial<AdminOidcClient> = {}): AdminOidcClient {
  return {
    randomState: () => "s".repeat(43),
    randomNonce: () => "n".repeat(43),
    randomPKCECodeVerifier: () => "v".repeat(43),
    calculatePKCECodeChallenge: async () => "c".repeat(43),
    configuration: async () => ({}) as never,
    buildAuthorizationUrl: (_configuration, parameters) => {
      const url = new URL("https://mas.test/authorize");
      Object.entries(parameters).forEach(([name, value]) => url.searchParams.set(name, value));
      return url;
    },
    authorizationCodeGrant: async () => ({ claims: () => ({ iss: issuer, sub: subject }) }),
    ...overrides,
  };
}

const transaction = () => sealAdminOidcTransaction({
  state: "s".repeat(43), nonce: "n".repeat(43), verifier: "v".repeat(43), issuedAt: now, switchAccount: false,
}, config);

describe("MAS admin identity admission", () => {
  it("admits an allow-listed active human after a fresh MAS status read", async () => {
    const status = vi.fn(async () => "active" as const);
    await expect(admitAdminIdentity({ issuer, subject }, admission({ userStatus: status }))).resolves.toEqual({
      kind: "mas", issuer, subject, principal,
    });
    expect(status).toHaveBeenCalledOnce();
  });

  it("denies unknown and non-human principals without creating one", async () => {
    const status = vi.fn(async () => "active" as const);
    await expect(admitAdminIdentity({ issuer, subject }, admission({ lookup: async () => null, userStatus: status })))
      .resolves.toBeNull();
    await expect(admitAdminIdentity({ issuer, subject }, admission({
      lookup: async () => ({ issuer, subject, principal, kind: "agent", state: "active" }), userStatus: status,
    }))).resolves.toBeNull();
    expect(status).not.toHaveBeenCalled();
  });

  it("denies a valid identity when the current allow-list is empty or excludes it", async () => {
    await expect(admitAdminIdentity({ issuer, subject }, admission({ allowlist: null }))).resolves.toBeNull();
    await expect(admitAdminIdentity({ issuer, subject }, admission({ allowlist: new Set([other]) }))).resolves.toBeNull();
  });
});

describe("admin session envelope", () => {
  const actor = { kind: "mas" as const, issuer, subject, principal };

  it("accepts an unexpired authentic session and denies expiry or forgery", () => {
    const sealed = sealAdminSession(actor, config, now);
    expect(openAdminSession(sealed, config, now + 1000)).toMatchObject(actor);
    expect(openAdminSession(sealed, config, now + 15 * 60_000 + 1)).toBeNull();
    const damaged = `${sealed.slice(0, -1)}${sealed.endsWith("A") ? "B" : "A"}`;
    expect(openAdminSession(damaged, config, now + 1000)).toBeNull();
  });
});

describe("authorization code callback", () => {
  it("builds openid-only authorization with S256 PKCE, state, nonce and optional account selection", async () => {
    const created = await createAdminAuthorization(config, true, oidcClient(), now);
    expect(created.url.searchParams.get("scope")).toBe("openid");
    expect(created.url.searchParams.get("code_challenge_method")).toBe("S256");
    expect(created.url.searchParams.get("state")).toBe("s".repeat(43));
    expect(created.url.searchParams.get("nonce")).toBe("n".repeat(43));
    expect(created.url.searchParams.get("prompt")).toBe("select_account");
    expect(created.url.searchParams.has("offline_access")).toBe(false);
  });

  it("rejects bad state before exchanging a code", async () => {
    const grant = vi.fn();
    const url = new URL(`${ADMIN_CALLBACK_URL}?code=synthetic&state=${"x".repeat(43)}`);
    await expect(completeAdminAuthorization(config, url, transaction(), admission(),
      oidcClient({ authorizationCodeGrant: grant }), now)).resolves.toBeNull();
    expect(grant).not.toHaveBeenCalled();
  });

  it.each(["nonce", "pkce"])("rejects a %s validation failure from openid-client", async (failure) => {
    const grant = vi.fn(async (_configuration, _url, checks) => {
      expect(checks).toEqual({
        expectedState: "s".repeat(43),
        expectedNonce: "n".repeat(43),
        pkceCodeVerifier: "v".repeat(43),
        idTokenExpected: true,
      });
      throw new Error(`bad ${failure}`);
    });
    const url = new URL(`${ADMIN_CALLBACK_URL}?code=synthetic&state=${"s".repeat(43)}`);
    await expect(completeAdminAuthorization(config, url, transaction(), admission(),
      oidcClient({ authorizationCodeGrant: grant }), now)).resolves.toBeNull();
    expect(grant).toHaveBeenCalledOnce();
  });
});

describe("canonical lookup", () => {
  it("uses SELECT-only identity and principal reads and never creates a principal", async () => {
    const tables: string[] = [];
    const writes: string[] = [];
    const rows: Record<string, unknown> = {
      principal_identities: { principal },
      principals: { id: principal, kind: "human", state: "active" },
    };
    const service = {
      schema: (schema: string) => {
        expect(schema).toBe("atum");
        return {
          from: (table: string) => {
            tables.push(table);
            const builder = {
              select: () => builder,
              eq: () => builder,
              maybeSingle: async () => ({ data: rows[table], error: null }),
              insert: () => { writes.push(table); throw new Error("write forbidden"); },
            };
            return builder;
          },
          rpc: () => { writes.push("rpc"); throw new Error("resolver forbidden"); },
        };
      },
    } as unknown as SupabaseClient;
    await expect(lookupCanonicalAdminPrincipal(service, issuer, subject)).resolves.toEqual({
      issuer, subject, principal, kind: "human", state: "active",
    });
    expect(tables).toEqual(["principal_identities", "principals"]);
    expect(writes).toEqual([]);
  });
});
