// @vitest-environment node
import { createHash } from "node:crypto";
import { key as testKey, cert as testCert } from "./fixtures/test-tls";
import { createServer } from "node:https";
import type { AddressInfo } from "node:net";
import type { TLSSocket } from "node:tls";

import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const requestHeaders = vi.hoisted(() => vi.fn());
vi.mock("next/headers", () => ({ headers: requestHeaders }));

import { createLifecycleCredentialCache } from "../app-credentials";
import {
  deliverAppLifecycleSoon,
  deliverNextAppLifecycleEvent,
  lifecycleDeliveryAfterResponse,
  pinnedPost,
} from "../lifecycle-delivery";


const eventId = "44444444-4444-4444-8444-444444444444";
const outboxId = "77777777-7777-4777-8777-777777777777";
const leaseToken = "88888888-8888-4888-8888-888888888888";
const credentialId = "99999999-9999-4999-8999-999999999999";
const token = "moon-lifecycle-secret";
const tokenHash = createHash("sha256").update(token).digest("hex");
const wire = {
  profile: "atum.app-lifecycle/1",
  event_id: eventId,
  key_id: "lifecycle-key-1",
  signature: "A".repeat(86),
  payload_base64url: "e30",
};
const lease = {
  outbox_id: outboxId,
  lease_token: leaseToken,
  delivery_url: "https://moon.example/api/atum/lifecycle",
  app_slug: "moon",
  credential_id: credentialId,
  credential_secret_hash: tokenHash,
  wire,
};

function client(claim: unknown, settlement: "delivered" | "retry_scheduled" | "dead_lettered" = "delivered") {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  return {
    calls,
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        calls.push({ name, args });
        return { data: name === "claim_app_lifecycle_delivery" ? claim : settlement, error: null };
      },
    }),
  };
}

const publicLookup = async () => [{ address: "8.8.8.8" }];
const credentialEnv = {
  ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { platform_to_app: [token] } }),
};

describe("app lifecycle delivery", () => {
  it("uses the classified address while retaining Host, SNI, and certificate verification", async () => {
    let receivedHost = "";
    let receivedSni = "";
    const server = createServer({ key: testKey, cert: testCert }, (request, response) => {
      receivedHost = request.headers.host ?? "";
      receivedSni = (request.socket as TLSSocket & { servername?: string }).servername ?? "";
      response.writeHead(202, { "content-type": "application/json" });
      response.end("{}");
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const port = (server.address() as AddressInfo).port;
    try {
      const response = await pinnedPost(
        new URL(`https://moon.example:${port}/api/atum/lifecycle`),
        { address: "127.0.0.1", family: 4 },
        { "content-type": "application/json" },
        "{}",
        { ca: testCert, timeoutMilliseconds: 1_000 },
      );
      await response.text();
      expect(response.status).toBe(202);
      expect(receivedHost).toBe(`moon.example:${port}`);
      expect(receivedSni).toBe("moon.example");
    } finally {
      server.closeAllConnections();
      await new Promise<void>((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
    }
  });

  it("enforces an absolute deadline on a receiver that never responds", async () => {
    const server = createServer({ key: testKey, cert: testCert }, () => {});
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const port = (server.address() as AddressInfo).port;
    try {
      await expect(pinnedPost(
        new URL(`https://moon.example:${port}/api/atum/lifecycle`),
        { address: "127.0.0.1", family: 4 }, {}, "{}",
        { ca: testCert, timeoutMilliseconds: 50 },
      )).rejects.toThrow("lifecycle_delivery_timeout");
    } finally {
      server.closeAllConnections();
      await new Promise<void>((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
    }
  });

  it("delivers one exact signed wire and settles an event-bound receipt", async () => {
    const fake = client(lease);
    const fetchImpl = vi.fn(async (_url: URL | RequestInfo, init?: RequestInit) => {
      expect(new Headers(init?.headers).get("authorization")).toBe(`Bearer ${token}`);
      expect(new Headers(init?.headers).get("idempotency-key")).toBe(eventId);
      expect(JSON.parse(String(init?.body))).toEqual(wire);
      expect(init?.redirect).toBe("error");
      return new Response(JSON.stringify({ event_id: eventId, outcome: "applied" }), {
        status: 200,
        headers: { "content-type": "application/json" },
      });
    });

    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv,
    })).resolves.toEqual({ state: "delivered", eventId, outcome: "applied" });
    expect(fake.calls.map(({ name }) => name)).toEqual([
      "claim_app_lifecycle_delivery", "settle_app_lifecycle_delivery",
    ]);
    expect(fake.calls[1]?.args).toMatchObject({
      delivered: true,
      response_event_id: eventId,
      response_http_status: 200,
    });
    expect(fake.calls[1]?.args.response_digest).toMatch(/^[0-9a-f]{64}$/u);
  });

  it("uses the dedicated lifecycle bearer without replacing the invoke bearer", async () => {
    const fake = client(lease);
    const fetchImpl = vi.fn(async (_url: URL | RequestInfo, init?: RequestInit) => {
      const headers = new Headers(init?.headers);
      expect(headers.get("authorization")).toBe(`Bearer ${token}`);
      expect(headers.get("atum-protocol-version")).toBe("0");
      return new Response(JSON.stringify({ event_id: eventId, outcome: "applied" }), { status: 200 });
    });

    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv: {
        ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({
          moon: { platform_to_app: ["moon-invoke-secret"] },
        }),
        ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: [token] }),
      },
    })).resolves.toEqual({ state: "delivered", eventId, outcome: "applied" });
    expect(fetchImpl).toHaveBeenCalledOnce();
  });

  it("onboards an individual app credential while preserving another app's bundled credential", async () => {
    const andyCredentialId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    const andyToken = "andy-lifecycle-secret";
    const credentials = {
      ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: [token] }),
      ATUM_LIFECYCLE_CREDENTIAL_AAAAAAAA_AAAA_4AAA_8AAA_AAAAAAAAAAAA: andyToken,
    };
    for (const [appLease, expectedToken] of [
      [lease, token],
      [{ ...lease, app_slug: "andy", credential_id: andyCredentialId,
        credential_secret_hash: createHash("sha256").update(andyToken).digest("hex"),
        delivery_url: "https://andy.example/api/atum/link-events" }, andyToken],
    ] as const) {
      const fetchImpl = vi.fn(async (_url: URL | RequestInfo, init?: RequestInit) => {
        expect(new Headers(init?.headers).get("authorization")).toBe(`Bearer ${expectedToken}`);
        return new Response(JSON.stringify({ event_id: eventId, outcome: "applied" }), { status: 200 });
      });
      await expect(deliverNextAppLifecycleEvent(client(appLease), {
        fetchImpl, lookupImpl: publicLookup, credentialEnv: credentials,
      })).resolves.toMatchObject({ state: "delivered" });
      expect(fetchImpl).toHaveBeenCalledOnce();
    }
  });

  it.each(["", "wrong-secret"])("refuses an invalid individual credential instead of falling back: %j", async (individual) => {
    const fake = client(lease, "retry_scheduled");
    const fetchImpl = vi.fn();
    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl, lookupImpl: publicLookup,
      credentialEnv: {
        ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: [token] }),
        ATUM_LIFECYCLE_CREDENTIAL_99999999_9999_4999_8999_999999999999: individual,
      },
    })).resolves.toMatchObject({ state: "retry_scheduled", errorCode: "credential_unavailable" });
    expect(fetchImpl).not.toHaveBeenCalled();
    expect(fake.calls[1]?.args).toMatchObject({ failure_consumes_attempt: false });
  });

  it("does not use another credential ID's individual secret even when its value matches", async () => {
    const fetchImpl = vi.fn();
    await expect(deliverNextAppLifecycleEvent(client(lease, "retry_scheduled"), {
      fetchImpl, lookupImpl: publicLookup,
      credentialEnv: {
        ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({}),
        ATUM_LIFECYCLE_CREDENTIAL_AAAAAAAA_AAAA_4AAA_8AAA_AAAAAAAAAAAA: token,
      },
    })).resolves.toMatchObject({ state: "retry_scheduled", errorCode: "credential_unavailable" });
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it("never sends when the secret-manager value does not match the leased credential", async () => {
    const fake = client(lease, "retry_scheduled");
    const fetchImpl = vi.fn();
    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv: {
        ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { platform_to_app: ["wrong"] } }),
      },
    })).resolves.toEqual({ state: "retry_scheduled", eventId, errorCode: "credential_unavailable" });
    expect(fetchImpl).not.toHaveBeenCalled();
    expect(fake.calls[1]?.args).toMatchObject({ failure_consumes_attempt: false });
  });

  it("selects the database-bound token anywhere in a rotation overlap", async () => {
    const fake = client(lease);
    const fetchImpl = vi.fn(async (_url: URL | RequestInfo, init?: RequestInit) => {
      expect(new Headers(init?.headers).get("authorization")).toBe(`Bearer ${token}`);
      return new Response(JSON.stringify({ event_id: eventId, outcome: "replayed" }), { status: 200 });
    });
    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv: {
        ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({
          moon: { platform_to_app: ["new-rotation-secret", token] },
        }),
      },
    })).resolves.toEqual({ state: "delivered", eventId, outcome: "replayed" });
  });

  it("re-resolves DNS and refuses any private destination before fetch", async () => {
    const fake = client(lease, "retry_scheduled");
    const fetchImpl = vi.fn();
    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: async () => [{ address: "10.0.0.7" }],
      credentialEnv,
    })).resolves.toEqual({ state: "retry_scheduled", eventId, errorCode: "endpoint_denied" });
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it.each([
    ["another event", { event_id: "11111111-1111-4111-8111-111111111111", outcome: "applied" }],
    ["an extra field", { event_id: eventId, outcome: "applied", ok: true }],
    ["a missing outcome", { event_id: eventId }],
    ["an unknown outcome", { event_id: eventId, outcome: "accepted" }],
  ])("rejects a 2xx receipt with %s", async (_name, receipt) => {
    const fake = client(lease, "retry_scheduled");
    const fetchImpl = vi.fn(async () => new Response(JSON.stringify(receipt), { status: 200 }));
    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv,
    })).resolves.toEqual({ state: "retry_scheduled", eventId, errorCode: "invalid_receipt" });
    expect(fake.calls[1]?.args).toMatchObject({
      delivered: false,
      failure_error_code: "invalid_receipt",
      retry_after_seconds: 300,
      failure_consumes_attempt: true,
    });
  });

  it("passes a consuming 30-second receiver failure to database settlement", async () => {
    const fake = client(lease, "retry_scheduled");
    const fetchImpl = vi.fn(async () => {
      throw new Error("receiver offline");
    });

    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv,
    })).resolves.toEqual({ state: "retry_scheduled", eventId, errorCode: "receiver_unavailable" });
    expect(fake.calls[1]?.args).toMatchObject({
      delivered: false,
      failure_error_code: "receiver_unavailable",
      retry_after_seconds: 30,
      failure_consumes_attempt: true,
    });
  });

  it("propagates a dead-lettered database settlement result", async () => {
    const fake = client(lease, "dead_lettered");
    const fetchImpl = vi.fn(async () => new Response("unavailable", { status: 503 }));

    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv,
    })).resolves.toEqual({ state: "dead_lettered", eventId, errorCode: "receiver_unavailable" });
    expect(fake.calls[1]?.args).toMatchObject({
      delivered: false,
      failure_error_code: "receiver_unavailable",
      retry_after_seconds: 30,
      failure_consumes_attempt: true,
    });
  });
});

describe("app lifecycle delivery right after a link change", () => {
  function clock() {
    let now = 0;
    const slept: number[] = [];
    return {
      slept,
      now: () => now,
      sleep: async (milliseconds: number) => { slept.push(milliseconds); now += milliseconds; },
    };
  }
  const delivered = (id: string) => ({ state: "delivered" as const, eventId: id, outcome: "applied" as const });
  const ownEventId = "55555555-5555-4555-8555-555555555555";

  it("keeps claiming while the queued event is unsigned and delivers it once signed", async () => {
    // Claims see nothing until the signer has signed the row, then the signed row once.
    let claims = 0;
    const settlements: string[] = [];
    const fake = {
      schema: () => ({
        rpc: async (name: string) => {
          if (name === "claim_app_lifecycle_delivery") {
            claims += 1;
            return { data: claims === 4 ? lease : null, error: null };
          }
          settlements.push(name);
          return { data: "delivered", error: null };
        },
      }),
    };
    const fetchImpl = vi.fn(async () => new Response(JSON.stringify({ event_id: eventId, outcome: "applied" }), { status: 200 }));
    const time = clock();

    await expect(deliverAppLifecycleSoon(() => deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch, lookupImpl: publicLookup, credentialEnv,
    }), { now: time.now, sleep: time.sleep, intervalMilliseconds: 400, budgetMilliseconds: 5_000 }))
      .resolves.toEqual([delivered(eventId)]);
    // Three idle claims before the signed row; it is delivered and settled exactly once.
    expect(time.slept.slice(0, 3)).toEqual([400, 400, 400]);
    expect(claims).toBeGreaterThan(4);
    expect(fetchImpl).toHaveBeenCalledTimes(1);
    expect(settlements).toEqual(["settle_app_lifecycle_delivery"]);
    expect(time.now()).toBeLessThanOrEqual(5_000);
  });

  it("keeps going after delivering someone else's older event, so the member's own event follows", async () => {
    // The oldest due row belongs to another member; the member's own row is signed a little later.
    const queue = [delivered(eventId), { state: "idle" as const }, delivered(ownEventId)];
    const deliverNext = vi.fn(async () => queue.shift() ?? { state: "idle" as const });
    const time = clock();
    await expect(deliverAppLifecycleSoon(deliverNext, {
      now: time.now, sleep: time.sleep, intervalMilliseconds: 400, budgetMilliseconds: 5_000,
    })).resolves.toEqual([delivered(eventId), delivered(ownEventId)]);
    expect(time.now()).toBeLessThanOrEqual(5_000);
  });

  it("stops after three deliveries, the same cap as one cron sweep", async () => {
    const deliverNext = vi.fn(async () => delivered(eventId));
    const time = clock();
    await expect(deliverAppLifecycleSoon(deliverNext, { now: time.now, sleep: time.sleep }))
      .resolves.toEqual([delivered(eventId), delivered(eventId), delivered(eventId)]);
    expect(deliverNext).toHaveBeenCalledTimes(3);
    expect(time.slept).toEqual([]);
  });

  it("ends on a scheduled retry or a dead letter and leaves those to the cron", async () => {
    for (const state of ["retry_scheduled", "dead_lettered"] as const) {
      const failure = { state, eventId, errorCode: "receiver_unavailable" };
      const queue = [delivered(ownEventId), failure];
      const deliverNext = vi.fn(async () => queue.shift() ?? delivered(eventId));
      const time = clock();
      await expect(deliverAppLifecycleSoon(deliverNext, { now: time.now, sleep: time.sleep }))
        .resolves.toEqual([delivered(ownEventId), failure]);
      // No further claim spends another row's attempt against a failing receiver.
      expect(deliverNext).toHaveBeenCalledTimes(2);
    }
  });

  it("gives up inside its budget when nothing becomes claimable", async () => {
    const deliverNext = vi.fn(async () => ({ state: "idle" as const }));
    const time = clock();
    await expect(deliverAppLifecycleSoon(deliverNext, {
      now: time.now, sleep: time.sleep, intervalMilliseconds: 400, budgetMilliseconds: 5_000,
    })).resolves.toEqual([]);
    expect(deliverNext.mock.calls.length).toBeGreaterThan(1);
    expect(deliverNext).toHaveBeenCalledTimes(time.slept.length + 1);
    expect(time.slept.every((milliseconds) => milliseconds === 400)).toBe(true);
    expect(time.now()).toBeLessThanOrEqual(5_000);
  });

  it("surfaces a failed claim to the caller instead of retrying it", async () => {
    const deliverNext = vi.fn(async () => { throw new Error("lifecycle_claim_failed"); });
    const time = clock();
    await expect(deliverAppLifecycleSoon(deliverNext, { now: time.now, sleep: time.sleep }))
      .rejects.toThrow("lifecycle_claim_failed");
    expect(deliverNext).toHaveBeenCalledTimes(1);
  });
});

describe("app lifecycle delivery scheduled after the response", () => {
  const service = { schema: () => ({ rpc: async () => ({ data: null, error: null }) }) };
  function harness(overrides: {
    createClient?: () => typeof service | null;
    deliver?: (client: typeof service) => ReturnType<typeof deliverAppLifecycleSoon>;
  } = {}) {
    const tasks: Array<() => Promise<void>> = [];
    const after = vi.fn((task: () => Promise<void>) => { tasks.push(task); });
    const createClient = vi.fn(overrides.createClient ?? (() => service));
    const deliver = vi.fn(overrides.deliver ?? (async () => [{ state: "delivered" as const, eventId, outcome: "applied" as const }]));
    const info = vi.spyOn(console, "info").mockImplementation(() => {});
    const error = vi.spyOn(console, "error").mockImplementation(() => {});
    const schedule = lifecycleDeliveryAfterResponse({ after, createClient, deliver });
    return { tasks, after, createClient, deliver, info, error, schedule };
  }

  it("only registers the work and returns at once; delivery runs inside after()", async () => {
    const h = harness();
    expect(h.schedule()).toBeUndefined();
    expect(h.after).toHaveBeenCalledTimes(1);
    expect(h.createClient).not.toHaveBeenCalled();
    expect(h.deliver).not.toHaveBeenCalled();

    await h.tasks[0]!();
    expect(h.deliver).toHaveBeenCalledWith(service);
    expect(h.info).toHaveBeenCalledWith("app lifecycle immediate delivery", { delivered: 1, retried: 0, deadLettered: 0 });
    expect(h.error).not.toHaveBeenCalled();
  });

  it("catches a rejected delivery and a throwing client factory, logging only a fixed code", async () => {
    const rejected = harness({ deliver: async () => { throw new Error("lifecycle_settlement_failed"); } });
    rejected.schedule();
    await expect(rejected.tasks[0]!()).resolves.toBeUndefined();
    expect(rejected.error).toHaveBeenCalledWith("app lifecycle immediate delivery failed", { code: "lifecycle_settlement_failed" });
    vi.restoreAllMocks();

    const misaligned = harness({ createClient: () => { throw new Error(`project mismatch for ${outboxId}`); } });
    misaligned.schedule();
    await expect(misaligned.tasks[0]!()).resolves.toBeUndefined();
    expect(misaligned.deliver).not.toHaveBeenCalled();
    // The message is not a lifecycle code, so no part of it reaches the log.
    expect(misaligned.error).toHaveBeenCalledWith("app lifecycle immediate delivery failed", { code: "unexpected" });
  });

  it("does nothing when the service client is not configured", async () => {
    const h = harness({ createClient: () => null });
    h.schedule();
    await h.tasks[0]!();
    expect(h.deliver).not.toHaveBeenCalled();
    expect(h.info).not.toHaveBeenCalled();
    expect(h.error).not.toHaveBeenCalled();
  });

  it("uses the current route's OIDC token on each immediate delivery and retries SSM failure without charging an attempt", async () => {
    const tasks: Array<() => Promise<void>> = [];
    const fake = client({ ...lease, app_slug: "test-app" }, "retry_scheduled");
    const schedule = lifecycleDeliveryAfterResponse({ after: task => tasks.push(task), createClient: () => fake });
    const tokens: string[] = [];
    const aws = vi.fn(async (url: URL, init: RequestInit) => {
      if (url.hostname.startsWith("sts.")) {
        tokens.push(new URLSearchParams(String(init.body)).get("WebIdentityToken")!);
        return new Response("<AssumeRoleWithWebIdentityResult><Credentials><AccessKeyId>fixture</AccessKeyId>"
          + "<SecretAccessKey>fixture</SecretAccessKey><SessionToken>fixture</SessionToken></Credentials></AssumeRoleWithWebIdentityResult>");
      }
      throw new Error("synthetic SSM failure");
    });
    vi.stubGlobal("fetch", aws);
    vi.stubEnv("ATUM_LIFECYCLE_SSM_ENV", "nonprod");
    vi.stubEnv("ATUM_LIFECYCLE_SSM_ROLE_ARN", "arn:aws:iam::123456789012:role/fixture");
    vi.stubEnv("VERCEL_OIDC_TOKEN", "env-token");
    vi.stubEnv("ATUM_APP_LIFECYCLE_CREDENTIALS", "{}");
    vi.stubEnv("ATUM_LIFECYCLE_CREDENTIAL_99999999_9999_4999_8999_999999999999", undefined);
    try {
      for (const value of ["request-one", "request-two"]) {
        requestHeaders.mockResolvedValue(new Headers({ "x-vercel-oidc-token": value }));
        schedule();
        await tasks.shift()!();
      }
      expect(tokens).toEqual(["request-one", "request-two"]);
      expect(aws).toHaveBeenCalledTimes(4);
      for (const index of [1, 3]) {
        expect(fake.calls[index]?.args).toMatchObject({
          failure_error_code: "credential_unavailable", failure_consumes_attempt: false, retry_after_seconds: 300,
        });
      }
    } finally {
      vi.unstubAllGlobals();
      vi.unstubAllEnvs();
    }
  });
});

describe("B8: lifecycle bearer from AWS SSM Parameter Store and four-step rotation proof", () => {
  const v2Wire = (id: string) => ({
    profile: "atum.app-lifecycle/2" as const,
    event_id: id,
    key_id: "lifecycle-key-1",
    signature: "B".repeat(86),
    payload_base64url: "eyJldmVudF90eXBlIjoibGluay51bmxpbmtlZCJ9",
  });

  it("delivers from SSM as source 3 while respecting env 1 -> env 2 -> SSM 3 precedence", async () => {
    const ssmCredId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
    const ssmToken = "ssm-only-lifecycle-bearer-secret";
    const ssmLease = {
      ...lease,
      app_slug: "acme",
      delivery_url: "https://acme.example/api/atum/lifecycle",
      credential_id: ssmCredId,
      credential_secret_hash: createHash("sha256").update(ssmToken).digest("hex"),
      wire: v2Wire(eventId),
    };
    const ssmReader = vi.fn(async (parameterName: string) => {
      expect(parameterName).toBe(`/atum/prod/app-lifecycle/${ssmCredId}`);
      return ssmToken;
    });
    const fetchImpl = vi.fn(async (_url: URL | RequestInfo, init?: RequestInit) => {
      expect(new Headers(init?.headers).get("authorization")).toBe(`Bearer ${ssmToken}`);
      expect(JSON.parse(String(init?.body)).profile).toBe("atum.app-lifecycle/2");
      return new Response(JSON.stringify({ event_id: eventId, outcome: "applied" }), { status: 200 });
    });

    const fake = client(ssmLease);
    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv: {
        ATUM_APP_LIFECYCLE_CREDENTIALS: JSON.stringify({ moon: [token] }),
        ATUM_LIFECYCLE_SSM_ENV: "prod",
      },
      ssmReader,
    })).resolves.toEqual({ state: "delivered", eventId, outcome: "applied" });
    expect(ssmReader).toHaveBeenCalledOnce();
    expect(fetchImpl).toHaveBeenCalledOnce();
  });

  it("settles as credential_unavailable without consuming attempt when SSM returns a hash-mismatched value", async () => {
    const ssmCredId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
    const expectedSecret = "expected-ssm-secret-never-logged";
    const mismatchedSecret = "wrong-ssm-secret-never-logged";
    const fake = client({
      ...lease,
      app_slug: "acme",
      credential_id: ssmCredId,
      credential_secret_hash: createHash("sha256").update(expectedSecret).digest("hex"),
      wire: v2Wire(eventId),
    }, "retry_scheduled");
    const fetchImpl = vi.fn();
    const infoSpy = vi.spyOn(console, "info").mockImplementation(() => {});
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
      ssmReader: async () => mismatchedSecret,
    })).resolves.toEqual({ state: "retry_scheduled", eventId, errorCode: "credential_unavailable" });

    expect(fetchImpl).not.toHaveBeenCalled();
    expect(fake.calls[1]?.args).toMatchObject({
      delivered: false,
      failure_error_code: "credential_unavailable",
      retry_after_seconds: 300,
      failure_consumes_attempt: false,
    });
    const allLogs = JSON.stringify([infoSpy.mock.calls, errorSpy.mock.calls]);
    expect(allLogs).not.toContain(expectedSecret);
    expect(allLogs).not.toContain(mismatchedSecret);
  });

  it("rejects invalid SSM environment or credential ID before calling SSM", async () => {
    const ssmReader = vi.fn(async () => token);
    const fetchImpl = vi.fn();

    await expect(deliverNextAppLifecycleEvent(client(lease, "retry_scheduled"), {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "../evil" },
      ssmReader,
    })).resolves.toMatchObject({ state: "retry_scheduled", errorCode: "credential_unavailable" });
    expect(ssmReader).not.toHaveBeenCalled();

    await expect(deliverNextAppLifecycleEvent(client({ ...lease, credential_id: "../not-a-uuid" }, "retry_scheduled"), {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
      ssmReader,
    })).resolves.toMatchObject({ state: "retry_scheduled", errorCode: "credential_unavailable" });
    expect(ssmReader).not.toHaveBeenCalled();
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it("isolates SSM credential caching strictly within a single invocation and clears between invocations", async () => {
    const ssmCredId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
    let storedSecret = "invocation-one-secret";
    const ssmReader = vi.fn(async () => storedSecret);
    const fetchImpl = vi.fn(async () => new Response(JSON.stringify({ event_id: eventId, outcome: "applied" }), { status: 200 }));

    // Invocation 1: two deliveries share one invocation cache -> 1 SSM read.
    const cache1 = createLifecycleCredentialCache();
    const leaseV1 = {
      ...lease,
      app_slug: "acme",
      credential_id: ssmCredId,
      credential_secret_hash: createHash("sha256").update(storedSecret).digest("hex"),
      wire: v2Wire(eventId),
    };
    try {
      await expect(deliverNextAppLifecycleEvent(client(leaseV1), {
        fetchImpl: fetchImpl as typeof fetch,
        lookupImpl: publicLookup,
        credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
        ssmReader,
        credentialCache: cache1,
      })).resolves.toMatchObject({ state: "delivered" });
      await expect(deliverNextAppLifecycleEvent(client(leaseV1), {
        fetchImpl: fetchImpl as typeof fetch,
        lookupImpl: publicLookup,
        credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
        ssmReader,
        credentialCache: cache1,
      })).resolves.toMatchObject({ state: "delivered" });
      expect(ssmReader).toHaveBeenCalledTimes(1);
    } finally {
      cache1.clear();
    }
    expect(cache1.size).toBe(0);

    // Invocation 2: fresh cache reads updated value from SSM.
    storedSecret = "invocation-two-secret";
    const leaseV2 = {
      ...leaseV1,
      credential_secret_hash: createHash("sha256").update(storedSecret).digest("hex"),
    };
    const cache2 = createLifecycleCredentialCache();
    try {
      await expect(deliverNextAppLifecycleEvent(client(leaseV2), {
        fetchImpl: fetchImpl as typeof fetch,
        lookupImpl: publicLookup,
        credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
        ssmReader,
        credentialCache: cache2,
      })).resolves.toMatchObject({ state: "delivered" });
      expect(ssmReader).toHaveBeenCalledTimes(2);
    } finally {
      cache2.clear();
    }
  });

  it("delivers and acknowledges an unlink even when the app has deleted its Bot API webhook (§2.9 case a)", async () => {
    const ssmCredId = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
    const ssmToken = "unlink-without-webhook-bearer";
    const appState = {
      botApiWebhookUrl: null as string | null, // Bot API webhook deleted
      botApiWebhookSecret: null as string | null,
    };
    const unlinkLease = {
      ...lease,
      app_slug: "acme",
      delivery_url: "https://acme.example/api/atum/lifecycle",
      credential_id: ssmCredId,
      credential_secret_hash: createHash("sha256").update(ssmToken).digest("hex"),
      wire: v2Wire(eventId),
    };
    const fake = client(unlinkLease);
    const fetchImpl = vi.fn(async (url: URL | RequestInfo, init?: RequestInit) => {
      expect(appState.botApiWebhookUrl).toBeNull();
      expect(String(url)).toBe("https://acme.example/api/atum/lifecycle");
      expect(new Headers(init?.headers).get("authorization")).toBe(`Bearer ${ssmToken}`);
      return new Response(JSON.stringify({ event_id: eventId, outcome: "applied" }), { status: 200 });
    });

    await expect(deliverNextAppLifecycleEvent(fake, {
      fetchImpl: fetchImpl as typeof fetch,
      lookupImpl: publicLookup,
      credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
      ssmReader: async () => ssmToken,
    })).resolves.toEqual({ state: "delivered", eventId, outcome: "applied" });
    expect(fetchImpl).toHaveBeenCalledOnce();
  });

  it("proves the four-step lifecycle credential rotation sequence respecting D2, establishing-version obligation, and three-way retention (§2.9)", async () => {
    const v1Id = "10000000-0000-4000-8000-000000000001";
    const v2Id = "20000000-0000-4000-8000-000000000002";
    const cred1Id = "11111111-1111-4111-8111-111111111111";
    const cred2Id = "22222222-2222-4222-8222-222222222222";
    const bearer1 = "old-v1-ssm-lifecycle-bearer-secret";
    const bearer2 = "new-v2-ssm-lifecycle-bearer-secret";

    // Stub AWS SSM Parameter Store holding both credentials under /atum/prod/app-lifecycle/<id>.
    const ssmStore = new Map<string, string>([
      [`/atum/prod/app-lifecycle/${cred1Id}`, bearer1],
      [`/atum/prod/app-lifecycle/${cred2Id}`, bearer2],
    ]);
    const ssmReader = vi.fn(async (parameterName: string) => ssmStore.get(parameterName) ?? null);

    // Stateful platform seam mirroring 0055/0058/app-promote-body.sql invariants.
    type LinkRow = { id: string; establishedVersionId: string; state: "active" | "provisional" | "unlinked" };
    type OutboxRow = {
      outboxId: string;
      eventId: string;
      versionId: string;
      delivered: boolean;
      deadLettered: boolean;
      requeueable: boolean;
      leaseToken: string | null;
    };
    const db = {
      activeVersionId: v1Id,
      versions: new Map<string, { status: "approved" | "retired" }>([
        [v1Id, { status: "approved" }],
      ]),
      endpoints: new Map<string, { versionId: string; credentialId: string; deliveryUrl: string; enabled: boolean }>([
        [v1Id, { versionId: v1Id, credentialId: cred1Id, deliveryUrl: "https://acme.example/api/atum/lifecycle", enabled: true }],
      ]),
      credentials: new Map<string, { secretHash: string; revoked: boolean }>([
        [cred1Id, { secretHash: createHash("sha256").update(bearer1).digest("hex"), revoked: false }],
        [cred2Id, { secretHash: createHash("sha256").update(bearer2).digest("hex"), revoked: false }],
      ]),
      links: [
        { id: "link-v1-a", establishedVersionId: v1Id, state: "unlinked" },
        { id: "link-v1-b", establishedVersionId: v1Id, state: "active" },
      ] as LinkRow[],
      outbox: [
        {
          outboxId: "outbox-step1-unlink",
          eventId: "11111111-aaaa-4aaa-8aaa-111111111111",
          versionId: v1Id,
          delivered: false,
          deadLettered: false,
          requeueable: false,
          leaseToken: null,
        },
      ] as OutboxRow[],
    };

    const promoteToV2 = () => {
      // D2 guard: refuse promotion while any live lifecycle callback is undelivered.
      const undelivered = db.outbox.filter((row) => !row.delivered && !row.deadLettered).length;
      if (undelivered > 0) {
        throw new Error(`refused:drain_d2: ${undelivered} undelivered live lifecycle callback(s) exist`);
      }
      // C4 guard: every version with an active link must retain an enabled endpoint + unrevoked credential.
      for (const link of db.links.filter((l) => l.state === "active")) {
        const ep = db.endpoints.get(link.establishedVersionId);
        const cred = ep ? db.credentials.get(ep.credentialId) : null;
        if (!ep?.enabled || !cred || cred.revoked) {
          throw new Error(`refused:coverage_c4: version ${link.establishedVersionId} lacks usable credential`);
        }
      }
      // Commit successor pin while preserving V1 endpoint & credential for existing active links.
      db.versions.set(v2Id, { status: "approved" });
      db.endpoints.set(v2Id, {
        versionId: v2Id,
        credentialId: cred2Id,
        deliveryUrl: "https://acme.example/api/atum/lifecycle",
        enabled: true,
      });
      db.activeVersionId = v2Id;
    };

    const revokeCredential = (credentialId: string) => {
      const boundVersions = new Set(
        [...db.endpoints.values()]
          .filter((ep) => ep.credentialId === credentialId)
          .map((ep) => ep.versionId),
      );
      const activeOrProvisionalLinks = db.links.filter(
        (l) => (l.state === "active" || l.state === "provisional") && boundVersions.has(l.establishedVersionId),
      ).length;
      const undeliveredOrRequeueableEnvelopes = db.outbox.filter(
        (o) => boundVersions.has(o.versionId) && !o.delivered && (!o.deadLettered || o.requeueable),
      ).length;
      const rollbackTargets = [...boundVersions].filter(
        (verId) => verId === db.activeVersionId || db.versions.get(verId)?.status === "approved",
      ).length;
      if (activeOrProvisionalLinks > 0 || undeliveredOrRequeueableEnvelopes > 0 || rollbackTargets > 0) {
        return {
          ok: false as const,
          error: `refused:credential_still_required: (active_or_provisional_links=${activeOrProvisionalLinks}, undelivered_or_requeueable_envelopes=${undeliveredOrRequeueableEnvelopes}, rollback_targets=${rollbackTargets})`,
          counts: { activeOrProvisionalLinks, undeliveredOrRequeueableEnvelopes, rollbackTargets },
        };
      }
      db.credentials.get(credentialId)!.revoked = true;
      ssmStore.delete(`/atum/prod/app-lifecycle/${credentialId}`);
      return { ok: true as const };
    };

    const seamClient = {
      schema: () => ({
        rpc: async (name: string, args: Record<string, unknown>) => {
          if (name === "claim_app_lifecycle_delivery") {
            const next = db.outbox.find((row) => !row.delivered && !row.deadLettered);
            if (!next) return { data: null, error: null };
            const ep = db.endpoints.get(next.versionId)!;
            const cred = db.credentials.get(ep.credentialId)!;
            if (!ep.enabled || cred.revoked) return { data: null, error: null };
            next.leaseToken = "88888888-8888-4888-8888-888888888888";
            return {
              data: {
                outbox_id: next.outboxId,
                lease_token: next.leaseToken,
                delivery_url: ep.deliveryUrl,
                app_slug: "acme",
                credential_id: ep.credentialId,
                credential_secret_hash: cred.secretHash,
                wire: v2Wire(next.eventId),
              },
              error: null,
            };
          }
          const target = db.outbox.find((row) => row.outboxId === args.target_outbox_id);
          if (!target || target.leaseToken !== args.target_lease_token) {
            return { data: null, error: { message: "lease_not_owned" } };
          }
          if (args.delivered) {
            target.delivered = true;
            target.leaseToken = null;
            return { data: "delivered", error: null };
          }
          target.leaseToken = null;
          return { data: "retry_scheduled", error: null };
        },
      }),
    };

    const deliveredAuthHeaders: Array<{ eventId: string; authorization: string | null }> = [];
    // Receiver accepts both bearers during rotation overlap (strictly checking bearer before accepting).
    const receiverFetch: typeof fetch = async (_url, init) => {
      const auth = new Headers(init?.headers).get("authorization");
      const parsed = JSON.parse(String(init?.body)) as { event_id: string };
      if (auth !== `Bearer ${bearer1}` && auth !== `Bearer ${bearer2}`) {
        return new Response(JSON.stringify({ error: "lifecycle_bearer_invalid" }), { status: 401 });
      }
      deliveredAuthHeaders.push({ eventId: parsed.event_id, authorization: auth });
      return new Response(JSON.stringify({ event_id: parsed.event_id, outcome: "applied" }), { status: 200 });
    };

    // STEP 1: Refusal — undelivered V1 unlink blocks successor promotion with refused:drain_d2.
    expect(() => promoteToV2()).toThrow("refused:drain_d2");
    expect(db.activeVersionId).toBe(v1Id);
    expect(db.endpoints.has(v2Id)).toBe(false);
    expect(db.credentials.get(cred1Id)?.revoked).toBe(false);

    // STEP 2: Drain — pending V1 unlink is delivered using old bearer from SSM and acknowledged.
    await expect(deliverNextAppLifecycleEvent(seamClient, {
      fetchImpl: receiverFetch,
      lookupImpl: publicLookup,
      credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
      ssmReader,
    })).resolves.toEqual({ state: "delivered", eventId: "11111111-aaaa-4aaa-8aaa-111111111111", outcome: "applied" });
    expect(deliveredAuthHeaders.at(-1)).toEqual({
      eventId: "11111111-aaaa-4aaa-8aaa-111111111111",
      authorization: `Bearer ${bearer1}`,
    });
    expect(db.outbox.filter((o) => !o.delivered)).toHaveLength(0);

    // STEP 3: Promote with an old V1 active link in place — succeeds, preserving V1 endpoint & C1.
    expect(() => promoteToV2()).not.toThrow();
    expect(db.activeVersionId).toBe(v2Id);
    expect(db.endpoints.get(v1Id)?.enabled).toBe(true);
    expect(db.endpoints.get(v2Id)?.credentialId).toBe(cred2Id);

    // Before step 4, revoking C1 is refused (old active link + V1 rollback target still need it).
    const refusedBeforeStep4 = revokeCredential(cred1Id);
    expect(refusedBeforeStep4.ok).toBe(false);
    if (!refusedBeforeStep4.ok) {
      expect(refusedBeforeStep4.error).toContain("refused:credential_still_required");
      expect(refusedBeforeStep4.counts).toEqual({
        activeOrProvisionalLinks: 1,
        undeliveredOrRequeueableEnvelopes: 0,
        rollbackTargets: 1,
      });
    }
    expect(ssmStore.has(`/atum/prod/app-lifecycle/${cred1Id}`)).toBe(true);

    // STEP 4a: Unlink the old V1 link after cutover — obligation follows establishing version (V1 -> C1 from SSM!).
    const oldLink = db.links.find((l) => l.id === "link-v1-b")!;
    oldLink.state = "unlinked";
    const oldPostCutoverEventId = "33333333-aaaa-4aaa-8aaa-333333333333";
    db.outbox.push({
      outboxId: "outbox-step4-old-link",
      eventId: oldPostCutoverEventId,
      versionId: oldLink.establishedVersionId,
      delivered: false,
      deadLettered: false,
      requeueable: false,
      leaseToken: null,
    });
    await expect(deliverNextAppLifecycleEvent(seamClient, {
      fetchImpl: receiverFetch,
      lookupImpl: publicLookup,
      credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
      ssmReader,
    })).resolves.toEqual({ state: "delivered", eventId: oldPostCutoverEventId, outcome: "applied" });
    expect(deliveredAuthHeaders.at(-1)).toEqual({
      eventId: oldPostCutoverEventId,
      authorization: `Bearer ${bearer1}`,
    });

    // STEP 4b: Create and unlink a new link under V2 — delivered using NEW bearer C2 from SSM!
    const newLink: LinkRow = { id: "link-v2-c", establishedVersionId: db.activeVersionId, state: "active" };
    db.links.push(newLink);
    newLink.state = "unlinked";
    const newPostCutoverEventId = "44444444-bbbb-4bbb-8bbb-444444444444";
    db.outbox.push({
      outboxId: "outbox-step4-new-link",
      eventId: newPostCutoverEventId,
      versionId: newLink.establishedVersionId,
      delivered: false,
      deadLettered: false,
      requeueable: false,
      leaseToken: null,
    });
    await expect(deliverNextAppLifecycleEvent(seamClient, {
      fetchImpl: receiverFetch,
      lookupImpl: publicLookup,
      credentialEnv: { ATUM_LIFECYCLE_SSM_ENV: "prod" },
      ssmReader,
    })).resolves.toEqual({ state: "delivered", eventId: newPostCutoverEventId, outcome: "applied" });
    expect(deliveredAuthHeaders.at(-1)).toEqual({
      eventId: newPostCutoverEventId,
      authorization: `Bearer ${bearer2}`,
    });

    // Still refused while V1 remains a rollback target.
    const refusedRollbackTarget = revokeCredential(cred1Id);
    expect(refusedRollbackTarget.ok).toBe(false);
    if (!refusedRollbackTarget.ok) {
      expect(refusedRollbackTarget.counts).toEqual({
        activeOrProvisionalLinks: 0,
        undeliveredOrRequeueableEnvelopes: 0,
        rollbackTargets: 1,
      });
    }

    // Retire V1 once rollback window closes -> all three retention counts reach 0 -> revoke succeeds!
    db.versions.set(v1Id, { status: "retired" });
    expect(revokeCredential(cred1Id)).toEqual({ ok: true });
    expect(db.credentials.get(cred1Id)?.revoked).toBe(true);
    expect(ssmStore.has(`/atum/prod/app-lifecycle/${cred1Id}`)).toBe(false);
    expect(ssmStore.has(`/atum/prod/app-lifecycle/${cred2Id}`)).toBe(true);
  });
});
