// @vitest-environment node
import { createHash } from "node:crypto";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { AppLaunchEnvelopeWireSchema } from "@atum/protocol";

const appId = "00000000-0000-4000-8000-000000000002";
const credentialId = "00000000-0000-4000-8000-000000000077";

const state = vi.hoisted(() => ({
  app: null as null | Record<string, unknown>,
  rateLimitAllowed: true,
  rateLimitAllowedByBucket: null as null | ((bucket: string) => boolean),
  rateLimitBuckets: [] as string[],
  pending: false,
  pendingArgs: null as Record<string, unknown> | null,
  redeemArgs: null as Record<string, unknown> | null,
  redeem: { data: null as unknown, error: null as { message: string } | null },
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-credential-auth", () => ({
  authenticateInboundApp: async () => state.app,
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        if (name === "check_rate_limit") {
          state.rateLimitBuckets.push(String(args.bucket_key));
          const allowed = state.rateLimitAllowedByBucket
            ? state.rateLimitAllowedByBucket(String(args.bucket_key))
            : state.rateLimitAllowed;
          return { data: { allowed, remaining: 1, retry_after_seconds: 23 }, error: null };
        }
        if (name === "app_launch_code_pending") {
          state.pendingArgs = args;
          return { data: state.pending, error: null };
        }
        if (name === "redeem_app_launch_code") {
          state.redeemArgs = args;
          return state.redeem;
        }
        return { data: null, error: { message: `unexpected rpc ${name}` } };
      },
    }),
  }),
}));

import { bypassesBrowserSession } from "@/middleware";
import { POST } from "./route";

const code = "Q".repeat(43);
const wire = {
  profile: "atum.app-launch/1",
  launch_id: "77777777-7777-4777-8777-777777777777",
  key_id: "launch-2026-09",
  signature: "A".repeat(86),
  payload_base64url: "e30",
};

function post(body: unknown, bearer: string | null = "moon-secret") {
  return new Request("https://atum.example/api/platform/apps/launch/redeem", {
    method: "POST",
    headers: { ...(bearer === null ? {} : { authorization: `Bearer ${bearer}` }), "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function redeemBody(overrides: Record<string, unknown> = {}) {
  return { profile: "atum.app-launch-redeem/1", code, idempotency_key: "99999999-9999-4999-8999-999999999999", ...overrides };
}

beforeEach(() => {
  state.app = { appId: "moon", appUuid: appId, credentialId, scopes: ["launch.redeem"], source: "database" };
  state.rateLimitAllowed = true;
  state.rateLimitAllowedByBucket = null;
  state.rateLimitBuckets = [];
  state.pending = false;
  state.pendingArgs = null;
  state.redeemArgs = null;
  state.redeem = { data: { outcome: "redeemed", replay: false, wire }, error: null };
});

describe("app launch redemption", () => {
  it("is reachable without a browser session and refuses missing or non-database credentials", async () => {
    expect(bypassesBrowserSession("/api/platform/apps/launch/redeem")).toBe(true);
    state.app = null;
    expect((await POST(post(redeemBody(), null))).status).toBe(401);
    state.app = { appId: "moon", source: "legacy" };
    expect((await POST(post(redeemBody()))).status).toBe(401);
    state.app = { appId: "moon", source: "directional" };
    expect((await POST(post(redeemBody()))).status).toBe(401);
    expect(state.redeemArgs).toBeNull();
  });

  it("returns the exact five-key wire with no-store headers and hands only the code hash to the database", async () => {
    const response = await POST(post(redeemBody()));
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(AppLaunchEnvelopeWireSchema.parse(await response.json())).toEqual(wire);
    const codeHash = createHash("sha256").update(code, "utf8").digest("hex");
    expect(state.redeemArgs).toMatchObject({
      target_app_id: appId,
      candidate_code_hash: codeHash,
      stable_idempotency_key: "99999999-9999-4999-8999-999999999999",
    });
    expect(state.redeemArgs?.canonical_request_digest).toMatch(/^[0-9a-f]{64}$/u);
    expect(JSON.stringify(state.redeemArgs)).not.toContain(code);
    expect(state.pendingArgs).toEqual({ target_app_id: appId, candidate_code_hash: codeHash });
    expect(state.rateLimitBuckets).toEqual([`app-launch-redeem:${credentialId}`, `app-launch-redeem-app:${appId}`]);
  });

  it("reports a pending signature as temporarily unavailable with a short retry, consuming nothing", async () => {
    state.redeem = { data: null, error: { message: "app_launch_signature_pending" } };
    const response = await POST(post(redeemBody()));
    expect(response.status).toBe(503);
    expect(response.headers.get("retry-after")).toBe("1");
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
  });

  it("collapses invalid, malformed, and mismatched inputs to one response class", async () => {
    state.redeem = { data: { outcome: "invalid" }, error: null };
    expect((await POST(post(redeemBody()))).status).toBe(404);
    expect((await POST(post(redeemBody({ code: "short" })))).status).toBe(404);
    expect((await POST(post(redeemBody({ profile: "atum.claims/1" })))).status).toBe(404);
    expect((await POST(post(redeemBody({ user_id: "11111111-1111-4111-8111-111111111111" })))).status).toBe(404);
  });

  it("never returns a wire the protocol would reject", async () => {
    state.redeem = { data: { outcome: "redeemed", replay: false, wire: { ...wire, signature: "short" } }, error: null };
    expect((await POST(post(redeemBody()))).status).toBe(503);
  });

  it("applies the redemption limiter before the database and fails closed when it is unavailable", async () => {
    state.rateLimitAllowed = false;
    const response = await POST(post(redeemBody()));
    expect(response.status).toBe(503);
    expect(response.headers.get("retry-after")).toBe("23");
    expect(state.redeemArgs).toBeNull();
  });

  it("charges a retry of a code the database reports pending to a separate small budget", async () => {
    const codeHashForBucket = createHash("sha256").update(code, "utf8").digest("hex");
    state.pending = true;
    state.redeem = { data: null, error: { message: "app_launch_signature_pending" } };
    const response = await POST(post(redeemBody()));
    expect(response.status).toBe(503);
    expect(state.rateLimitBuckets).toEqual([
      `app-launch-redeem-retry:${credentialId}:${codeHashForBucket}`,
      `app-launch-redeem-pending:${credentialId}`,
      `app-launch-redeem-app:${appId}`,
    ]);
  });

  it("bounds many distinct pending codes by the credential-wide pending aggregate and the app budget", async () => {
    state.pending = true;
    state.redeem = { data: null, error: { message: "app_launch_signature_pending" } };
    state.rateLimitAllowedByBucket = (bucket) => bucket !== `app-launch-redeem-pending:${credentialId}`;
    for (let index = 0; index < 3; index += 1) {
      const response = await POST(post(redeemBody({ code: String(index).repeat(43) })));
      expect(response.status).toBe(503);
      expect(response.headers.get("retry-after")).toBe("23");
    }
    expect(state.redeemArgs).toBeNull();
    state.rateLimitAllowedByBucket = (bucket) => bucket !== `app-launch-redeem-app:${appId}`;
    expect((await POST(post(redeemBody()))).status).toBe(503);
    expect(state.redeemArgs).toBeNull();
    // The general credential budget is never the pending path's ceiling.
    expect(state.rateLimitBuckets.filter((bucket) => bucket === `app-launch-redeem:${credentialId}`)).toEqual([]);
  });

  it("keeps charging the general budgets for repeated invalid, expired, or malformed codes", async () => {
    state.pending = false;
    state.redeem = { data: { outcome: "invalid" }, error: null };
    for (let attempt = 0; attempt < 3; attempt += 1) {
      expect((await POST(post(redeemBody()))).status).toBe(404);
    }
    state.pendingArgs = null;
    expect((await POST(post(redeemBody({ code: "short" })))).status).toBe(404);
    expect(state.pendingArgs).toBeNull();
    expect(state.rateLimitBuckets.filter((bucket) => bucket.startsWith("app-launch-redeem-retry:"))).toEqual([]);
    expect(state.rateLimitBuckets.filter((bucket) => bucket === `app-launch-redeem:${credentialId}`)).toHaveLength(4);
  });
});

it("returns 503 for busy authority and preserves the redemption tuple for the retry", async () => {
  state.redeem = { data: { outcome: "unavailable" }, error: null };
  const busy = await POST(post(redeemBody()));
  expect(busy.status).toBe(503);
  expect(await busy.json()).toEqual({ error: "temporarily_unavailable" });
  const original = state.redeemArgs;
  state.redeem = { data: { outcome: "redeemed", replay: false, wire }, error: null };
  expect((await POST(post(redeemBody()))).status).toBe(200);
  expect(state.redeemArgs).toEqual(original);
});
