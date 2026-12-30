// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import {
  appMatchEnabled,
  appMatchFingerprints,
  discoverExistingAppAccount,
  resolveMoonConnectAuthorizeUrl,
} from "../app-match";
import { appRegistrationDigest, configuredAppRegistration } from "../app-registration";

const rawKey = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
const user: {
  id: string;
  email: string | null;
  email_confirmed_at: string | null;
  phone: string | null;
  phone_confirmed_at: string | null;
} = {
  id: "50000000-0000-4000-8000-000000000001",
  email: " Owner@Example.Test ",
  email_confirmed_at: "2026-08-15T00:00:00Z",
  phone: "+84 912 345 678",
  phone_confirmed_at: "2026-08-15T00:00:00Z",
};

function service(begin: unknown, recordError: unknown = null) {
  const rpc = vi.fn((name: string) => name === "begin_app_match_probe"
    ? { single: vi.fn().mockResolvedValue({ data: begin, error: null }) }
    : Promise.resolve({ data: name === "record_app_match_probe" ? "matched" : null, error: recordError }));
  return { client: { schema: vi.fn(() => ({ rpc })) } as never, rpc };
}

const environment = {
  ATUM_MATCH_KEY: rawKey,
  ATUM_MOON_MATCH_PROBE_URL: "http://127.0.0.1:3001/api/atum/match/v1/probe",
  ATUM_MOON_MATCH_SERVICE_TOKEN: "s".repeat(43),
};

describe("app match migration boundary", () => {
  it("stays dormant unless its own flag is exactly true", () => {
    expect(appMatchEnabled({
      ATUM_MOON_MATCH_ENABLED: "true",
      ATUM_MOON_MATCH_COHORT_USER_IDS: user.id,
    }, user.id)).toBe(true);
    expect(appMatchEnabled({
      ATUM_MOON_MATCH_ENABLED: "true",
      ATUM_MOON_MATCH_COHORT_USER_IDS: "*",
    }, user.id)).toBe(true);
    expect(appMatchEnabled({ ATUM_MOON_MATCH_ENABLED: "true" }, user.id)).toBe(false);
    expect(appMatchEnabled({
      ATUM_MOON_MATCH_ENABLED: "TRUE",
      ATUM_MOON_MATCH_COHORT_USER_IDS: user.id,
    }, user.id)).toBe(false);
    expect(appMatchEnabled({}, user.id)).toBe(false);
  });

  it("matches the frozen cross-language HMAC bytes without leaking identifiers", () => {
    const result = appMatchFingerprints(user, rawKey);
    expect(result).toEqual({
      keyVersion: 1,
      identifiers: [
        { kind: "email", value: "f4nAmPtxHh4aBObHZ_xo6BqFKuwfRs21FbN4xlPdgc8" },
        { kind: "phone", value: "3Xv1XloRPYEabe9QpolUmxVeDYwpYt5fGW7M2eLoGsk" },
      ],
    });
    expect(JSON.stringify(result)).not.toContain("owner@example.test");
    expect(JSON.stringify(result)).not.toContain("912345678");
  });

  it("uses only verified identifiers and refuses a missing purpose-scoped key", () => {
    expect(appMatchFingerprints({ ...user, email_confirmed_at: null }, rawKey)).toMatchObject({
      identifiers: [{ kind: "phone" }],
    });
    expect(appMatchFingerprints({ ...user, email_confirmed_at: null, phone_confirmed_at: null }, rawKey))
      .toEqual({ error: "match_identifier_unverified" });
    expect(appMatchFingerprints(user, "invalid"))
      .toEqual({ error: "match_configuration_missing" });
    expect(appMatchFingerprints(user, rawKey, "2")).toMatchObject({ keyVersion: 2 });
    expect(appMatchFingerprints(user, rawKey, "invalid"))
      .toEqual({ error: "match_configuration_missing" });
    expect(appMatchFingerprints({ ...user, phone: "not-e164" }, rawKey)).toMatchObject({
      identifiers: [{ kind: "email" }],
    });
    expect(appMatchFingerprints({ ...user, email: " ", phone: "not-e164" }, rawKey))
      .toEqual({ error: "match_identifier_unverified" });
  });

  it("records matched only after a strict provider response", async () => {
    const state = service({ candidate_status: "pending", probe_authorized: true, probe_attempts: 1 });
    const fetchMock = vi.fn(async (_url: string | URL | Request, init?: RequestInit) => {
      const body = JSON.parse(String(init?.body));
      return Response.json({ profile: "atum.match/1", request_id: body.request_id, matched: true });
    });
    await expect(discoverExistingAppAccount({ user, service: state.client, environment, fetchImpl: fetchMock as typeof fetch }))
      .resolves.toEqual({ status: "available" });
    expect(state.rpc).toHaveBeenLastCalledWith("record_app_match_probe", expect.objectContaining({
      expected_probe_attempt: 1,
      probe_outcome: "matched",
    }));
    expect(JSON.stringify(fetchMock.mock.calls)).not.toContain("Owner@Example.Test");
  });

  it("sends the protocol version header on the probe", async () => {
    // Regression: the probe once omitted this header. Every `/api/atum/*`
    // surface answers 426 `unsupported_protocol_version` without it, before
    // reading the body, so the probe failed closed against live Moon and burned
    // one of its three attempts per attempt.
    const state = service({ candidate_status: "pending", probe_authorized: true, probe_attempts: 1 });
    const fetchMock = vi.fn(async (_url: string | URL | Request, init?: RequestInit) => {
      const body = JSON.parse(String(init?.body));
      return Response.json({ profile: "atum.match/1", request_id: body.request_id, matched: true });
    });
    await discoverExistingAppAccount({ user, service: state.client, environment, fetchImpl: fetchMock as typeof fetch });
    const headers = fetchMock.mock.calls[0]?.[1]?.headers as Record<string, string>;
    expect(headers["atum-protocol-version"]).toBe("0");
  });

  it("records provider and schema failures as probe_failed, never unmatched", async () => {
    const state = service({ candidate_status: "pending", probe_authorized: true, probe_attempts: 2 });
    const fetchImpl = vi.fn(async () => Response.json({ matched: false })) as typeof fetch;
    await expect(discoverExistingAppAccount({ user, service: state.client, environment, fetchImpl }))
      .resolves.toEqual({ error: "match_provider_unavailable" });
    expect(state.rpc).toHaveBeenLastCalledWith("record_app_match_probe", expect.objectContaining({
      expected_probe_attempt: 2,
      probe_outcome: "probe_failed",
    }));
  });

  it("does not call the provider when the database refuses another probe", async () => {
    const state = service({ candidate_status: "dismissed", probe_authorized: false, probe_attempts: 1 });
    const fetchImpl = vi.fn() as typeof fetch;
    await expect(discoverExistingAppAccount({ user, service: state.client, environment, fetchImpl }))
      .resolves.toEqual({ status: "dismissed" });
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it("reads connection endpoints from the reviewed declaration", async () => {
    // The pinned registration decides (Guardrail G7); a deployment variable never does.
    const moon = configuredAppRegistration("moon", {})!;
    const versionId = "50000000-0000-4000-8000-0000000000aa";
    const pinned = { schema: () => ({ from: (table: string) => {
      const query = { select: () => query, eq: () => query, maybeSingle: async () => ({ error: null, data: table === "apps"
        ? { id: moon.appId, slug: "moon", status: "active", active_version_id: versionId }
        : { id: versionId, app_id: moon.appId, status: "approved", conformance_status: "passed", runtime_kind: "remote",
          manifest_digest: appRegistrationDigest(moon) } }) };
      return query;
    } }) } as never;
    await expect(resolveMoonConnectAuthorizeUrl(pinned, {})).resolves
      .toEqual({ status: "ready", authorizeUrl: "https://moon.atumplatform.com/atum/lien-ket" });
    await expect(resolveMoonConnectAuthorizeUrl(pinned, { ATUM_MOON_CONNECT_AUTHORIZE_URL: "https://other.example/connect" }))
      .resolves.toEqual({ status: "ready", authorizeUrl: "https://moon.atumplatform.com/atum/lien-ket" });
  });
});
