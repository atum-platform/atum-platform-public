// @vitest-environment node
import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { APP_ONBOARDING_FIRST_VALUE_PROFILE, appOnboardingFirstValueContent } from "@atum/protocol/app-onboarding";
import { appBotsHost } from "../app-bots/host";
import type { MasAuthority, Rpc } from "../matrix-authority";
import {
  appOnboardingDeliveryAfterResponse,
  prepareAppOnboardingFirstValue,
  resolveFirstValueProfile,
} from "../app-onboarding-first-value";

const id = "26000000-0000-4000-8000-000000000001";
const leaseToken = "26000000-0000-4000-8000-000000000002";
const hostId = "26000000-0000-4000-8000-000000000003";
const instanceId = "26000000-0000-4000-8000-000000000004";
const subject = `ps_${"S".repeat(43)}`;

const andyPlanResponse = async () => Response.json({
  marker: "andy_welcome_v1",
  text: "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.",
  action: null,
});

const moonReturningPlanResponse = async () => Response.json({
  marker: "returning",
  text: "Chào mừng bạn quay lại",
  action: { routeId: "readings", label: "Xem lá số" },
});

const moonFreshTeaserPlanResponse = async () => Response.json({
  marker: "fresh_teaser",
  text: "Lá số của bạn đã sẵn sàng",
  action: { routeId: "readings", label: "Xem lá số" },
});

function harness(
  slug: "moon" | "andy" = "andy",
  content: unknown = null,
  extraLeaseFields: Record<string, unknown> = {},
) {
  const lease: Record<string, unknown> = {
    delivery_id: id,
    lease_token: leaseToken,
    app_slug: slug,
    app_version_id: id,
    pairwise_subject: subject,
    room_id: "!room:atumplatform.com",
    bot_user_id: `@app-${slug}:atumplatform.com`,
    person_user_id: "@person:atumplatform.com",
    content,
    ...extraLeaseFields,
  };
  // 0260 returns a private lease on claim but only host.work on authorize.
  const rpc = vi.fn<Rpc>(async (name, args) => {
    if (name === "app_bot_onboarding_first_value" && args.p_operation === "claim") return { ...lease };
    if (name === "prepare_app_onboarding_first_value_delivery") {
      lease.content = args.event_content;
      return true;
    }
    if (name === "app_bot_onboarding_first_value" && args.p_operation === "authorize") {
      return {
        delivery_id: id, lease_token: leaseToken, app_slug: slug, room_id: lease.room_id,
        bot_user_id: lease.bot_user_id, person_user_id: lease.person_user_id,
        content: lease.content, content_digest: "a".repeat(64), created_at: 1792440000000,
        ...("first_value_profile" in lease ? { first_value_profile: lease.first_value_profile } : {}),
      };
    }
    if (name === "settle_app_onboarding_first_value_delivery") return "retry_scheduled";
    throw new Error("unexpected RPC");
  });
  const resolve = vi.fn(async () => ({ kind: "remote", baseUrl: new URL(`https://${slug}.example`), token: "synthetic" })) as any;
  return { rpc, resolve, lease };
}

function hostFirstValueRequest(slug: string, body: Record<string, unknown>) {
  return new Request(`https://api.atumplatform.com/api/matrix/v1/app-bots/host/bots/${slug}/first-value`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${"T".repeat(43)}`,
      "x-atum-bot-host": hostId,
      "content-type": "application/json",
    },
    body: JSON.stringify(body),
  });
}

describe("first_value_profile resolution & v1.2 content parity", () => {
  it("derives teaser_v1 for moon and welcome_v1 for andy when first_value_profile is absent", () => {
    expect(resolveFirstValueProfile("moon", undefined)).toEqual({ ok: true, profile: "teaser_v1" });
    expect(resolveFirstValueProfile("andy", undefined)).toEqual({ ok: true, profile: "welcome_v1" });
  });

  it("accepts matching first_value_profile values", () => {
    expect(resolveFirstValueProfile("moon", "teaser_v1")).toEqual({ ok: true, profile: "teaser_v1" });
    expect(resolveFirstValueProfile("andy", "welcome_v1")).toEqual({ ok: true, profile: "welcome_v1" });
  });

  it("rejects mismatched slug/profile combinations with profile_mismatch", () => {
    expect(resolveFirstValueProfile("moon", "welcome_v1")).toEqual({ ok: false, error: "profile_mismatch" });
    expect(resolveFirstValueProfile("andy", "teaser_v1")).toEqual({ ok: false, error: "profile_mismatch" });
  });

  it.each([
    null,
    "",
    "unknown_v1",
    "teaser_v1 ",
    "TEASER_V1",
    "WELCOME_V1",
    APP_ONBOARDING_FIRST_VALUE_PROFILE,
    123,
    0,
    true,
    false,
    {},
    [],
  ])("rejects malformed/unknown/null first_value_profile (%j) without falling back to slug", rawProfile => {
    expect(resolveFirstValueProfile("moon", rawProfile)).toEqual({ ok: false, error: "profile_mismatch" });
    expect(resolveFirstValueProfile("andy", rawProfile)).toEqual({ ok: false, error: "profile_mismatch" });
  });

  it.each([
    ["moon", "teaser_v1", moonReturningPlanResponse, "returning"],
    ["moon", "teaser_v1", moonFreshTeaserPlanResponse, "fresh_teaser"],
    ["andy", "welcome_v1", andyPlanResponse, "welcome"],
  ] as const)("freezes identical v1.2 bytes with or without %s policy for %s (%s, %s)",
    async (slug, profile, fetchPlan, marker) => {
      const plan = await (await fetchPlan()).json();
      const expected = {
        msgtype: "m.text", body: plan.text,
        "com.atum.app_onboarding": {
          profile: "atum.app-onboarding-first-value/1", delivery_id: id, app_slug: slug, marker,
          actions: slug === "moon" ? [{ route_id: "readings", label: "Xem lá số" }] : [],
        },
      };
      for (const fields of [{}, { first_value_profile: profile }]) {
        const h = harness(slug, null, fields);
        const work = await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan });
        expect(JSON.stringify(h.rpc.mock.calls[1]?.[1].event_content)).toBe(JSON.stringify(expected));
        expect(work.content).toEqual(expected);
      }
    });
});

describe("provider content boundary", () => {
  it("maps Andy's actual GET plan to the native welcome marker without a send", async () => {
    const h = harness();
    const fetchPlan = vi.fn(async (url: URL | string, init?: RequestInit) => {
      expect(new URL(url).searchParams.get("user_id")).toBe(subject);
      expect(init?.method).toBe("GET"); expect(init?.body).toBeUndefined();
      expect(new Headers(init?.headers).get("atum-protocol-version")).toBe("0");
      expect(new Headers(init?.headers).get("authorization")).toBe("Bearer synthetic");
      return andyPlanResponse();
    });
    const result = await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan });
    expect(result.content["com.atum.app_onboarding"]).toMatchObject({ marker: "welcome", actions: [] });
    expect(h.rpc.mock.calls.map(([name]) => name)).toEqual(["app_bot_onboarding_first_value", "prepare_app_onboarding_first_value_delivery", "app_bot_onboarding_first_value"]);
  });

  it("maps Moon's actual planner shape and readings action", async () => {
    const h = harness("moon");
    const result = await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan: moonReturningPlanResponse });
    expect(result.content["com.atum.app_onboarding"]).toMatchObject({ marker: "returning", actions: [{ route_id: "readings", label: "Xem lá số" }] });
  });

  it("preserves exact behavior when first_value_profile is omitted or undefined alongside the lease envelope profile key", async () => {
    const moonOmitted = harness("moon", null, { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE });
    const moonRes = await prepareAppOnboardingFirstValue({}, { ...moonOmitted, fetchPlan: moonFreshTeaserPlanResponse });
    expect(moonRes.content["com.atum.app_onboarding"]).toMatchObject({
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
      app_slug: "moon",
      marker: "fresh_teaser",
      actions: [{ route_id: "readings", label: "Xem lá số" }],
    });

    const andyUndefined = harness("andy", null, {
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
      first_value_profile: undefined,
    });
    const andyRes = await prepareAppOnboardingFirstValue({}, { ...andyUndefined, fetchPlan: andyPlanResponse });
    expect(andyRes.content["com.atum.app_onboarding"]).toMatchObject({
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
      app_slug: "andy",
      marker: "welcome",
      actions: [],
    });
  });

  it("succeeds cleanly when first_value_profile is present and matches the slug", async () => {
    const moon = harness("moon", null, {
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
      first_value_profile: "teaser_v1",
    });
    const moonRes = await prepareAppOnboardingFirstValue({}, { ...moon, fetchPlan: moonReturningPlanResponse });
    expect(moonRes.content["com.atum.app_onboarding"]).toMatchObject({
      app_slug: "moon",
      marker: "returning",
      actions: [{ route_id: "readings", label: "Xem lá số" }],
    });
    expect(moon.rpc.mock.calls.map(([name]) => name)).toEqual([
      "app_bot_onboarding_first_value",
      "prepare_app_onboarding_first_value_delivery",
      "app_bot_onboarding_first_value",
    ]);

    const andy = harness("andy", null, {
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
      first_value_profile: "welcome_v1",
    });
    const andyRes = await prepareAppOnboardingFirstValue({}, { ...andy, fetchPlan: andyPlanResponse });
    expect(andyRes.content["com.atum.app_onboarding"]).toMatchObject({
      app_slug: "andy",
      marker: "welcome",
      actions: [],
    });
    expect(andy.rpc.mock.calls.map(([name]) => name)).toEqual([
      "app_bot_onboarding_first_value",
      "prepare_app_onboarding_first_value_delivery",
      "app_bot_onboarding_first_value",
    ]);
  });

  it.each([
    ["moon", "welcome_v1"],
    ["andy", "teaser_v1"],
  ] as const)("settles delivery as failed with profile_mismatch when %s receives %s", async (slug, badProfile) => {
    const h = harness(slug, null, {
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
      first_value_profile: badProfile,
    });
    const fetchPlan = vi.fn();

    expect(await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan })).toBeNull();
    expect(h.resolve).not.toHaveBeenCalled();
    expect(fetchPlan).not.toHaveBeenCalled();
    expect(h.rpc.mock.calls.map(([name]) => name)).toEqual([
      "app_bot_onboarding_first_value",
      "settle_app_onboarding_first_value_delivery",
    ]);
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", {
      target_delivery_id: id,
      target_lease_token: leaseToken,
      delivered: false,
      response_event_id: null,
      response_marker: null,
      response_digest: null,
      failure_error_code: "profile_mismatch",
      retry_after_seconds: 30,
    });
  });

  it.each([
    ["moon", null],
    ["andy", null],
    ["moon", ""],
    ["andy", ""],
    ["moon", "unknown_v1"],
    ["andy", "unknown_v1"],
    ["moon", 123],
    ["andy", 123],
    ["moon", true],
    ["andy", {}],
    ["moon", []],
    ["moon", APP_ONBOARDING_FIRST_VALUE_PROFILE],
  ] as const)("settles delivery as failed with profile_mismatch for %s with invalid first_value_profile=%j", async (slug, invalidProfile) => {
    const h = harness(slug, null, {
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
      first_value_profile: invalidProfile,
    });
    const fetchPlan = vi.fn();

    expect(await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan })).toBeNull();
    expect(h.resolve).not.toHaveBeenCalled();
    expect(fetchPlan).not.toHaveBeenCalled();
    expect(h.rpc.mock.calls.map(([name]) => name)).toEqual([
      "app_bot_onboarding_first_value",
      "settle_app_onboarding_first_value_delivery",
    ]);
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", {
      target_delivery_id: id,
      target_lease_token: leaseToken,
      delivered: false,
      response_event_id: null,
      response_marker: null,
      response_digest: null,
      failure_error_code: "profile_mismatch",
      retry_after_seconds: 30,
    });
  });

  it("never reuses the lease's existing profile key as first_value_profile", async () => {
    const h = harness("moon", null, {
      profile: "teaser_v1",
      first_value_profile: "welcome_v1",
    });
    const fetchPlan = vi.fn();

    expect(await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan })).toBeNull();
    expect(fetchPlan).not.toHaveBeenCalled();
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      delivered: false,
      failure_error_code: "profile_mismatch",
    }));
  });

  it.each([500, 200])("retries unavailable or invalid provider content (%i) without settling delivery", async status => {
    const h = harness();
    expect(await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan: async () => Response.json({ event: "fabricated" }, { status }) })).toBeNull();
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      delivered: false,
      failure_error_code: "provider_plan_unavailable",
    }));
  });

  it("reuses frozen content after host failure without calling the provider again", async () => {
    const content = {
      msgtype: "m.text",
      body: "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.",
      "com.atum.app_onboarding": { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE, delivery_id: id, app_slug: "andy", marker: "welcome", actions: [] },
    };
    const h = harness("andy", content, { first_value_profile: "welcome_v1" });
    const fetchPlan = vi.fn();
    const res = await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan });
    expect(res.content).toEqual(content);
    expect(fetchPlan).not.toHaveBeenCalled();
    expect(h.resolve).not.toHaveBeenCalled();
  });

  it("replays legacy Moon work without fetching or preparing another plan", async () => {
    const content = appOnboardingFirstValueContent("moon", id, await (await moonFreshTeaserPlanResponse()).json());
    const h = harness("moon", content, { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE });
    const result = await prepareAppOnboardingFirstValue({}, h);
    expect(result.content).toEqual(content);
    expect(h.resolve).not.toHaveBeenCalled();
    expect(h.rpc.mock.calls.map(([, args]) => args.p_operation)).toEqual(["claim", "authorize"]);
  });

  it("settles a bad projection before attempting to parse invalid frozen content", async () => {
    const h = harness("moon", { msgtype: "m.text" }, { first_value_profile: null });
    expect(await prepareAppOnboardingFirstValue({}, h)).toBeNull();
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      delivered: false, failure_error_code: "profile_mismatch",
    }));
  });

  it("settles with profile_mismatch when frozen content is present but first_value_profile mismatches", async () => {
    const content = {
      msgtype: "m.text",
      body: "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.",
      "com.atum.app_onboarding": { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE, delivery_id: id, app_slug: "andy", marker: "welcome", actions: [] },
    };
    const h = harness("andy", content, { first_value_profile: "teaser_v1" });
    const fetchPlan = vi.fn();

    expect(await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan })).toBeNull();
    expect(fetchPlan).not.toHaveBeenCalled();
    expect(h.resolve).not.toHaveBeenCalled();
    expect(h.rpc.mock.calls.map(([name]) => name)).toEqual([
      "app_bot_onboarding_first_value",
      "settle_app_onboarding_first_value_delivery",
    ]);
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      delivered: false,
      failure_error_code: "profile_mismatch",
    }));
  });

  it("settles with profile_mismatch when frozen content disagrees with the resolved profile", async () => {
    const wrongContent = {
      msgtype: "m.text",
      body: "Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.",
      "com.atum.app_onboarding": { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE, delivery_id: id, app_slug: "andy", marker: "welcome", actions: [] },
    };
    const h = harness("moon", wrongContent, { first_value_profile: "teaser_v1" });

    expect(await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan: vi.fn() })).toBeNull();
    expect(h.rpc.mock.calls.map(([name]) => name)).toEqual([
      "app_bot_onboarding_first_value",
      "settle_app_onboarding_first_value_delivery",
    ]);
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      delivered: false,
      failure_error_code: "profile_mismatch",
    }));
  });

  it("propagates SQL prepare profile_mismatch rejection into profile_mismatch failure settlement", async () => {
    const h = harness("moon", null, { first_value_profile: "teaser_v1" });
    h.rpc.mockImplementation(async (name: string) => {
      if (name === "app_bot_onboarding_first_value") return { ...h.lease };
      if (name === "prepare_app_onboarding_first_value_delivery") throw new Error("profile_mismatch");
      return "retry_scheduled";
    });

    expect(await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan: moonReturningPlanResponse })).toBeNull();
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      delivered: false,
      failure_error_code: "profile_mismatch",
    }));
  });

  it("settles with profile_mismatch if authorize returns a drifted first_value_profile", async () => {
    const h = harness("moon", null, { first_value_profile: "teaser_v1" });
    h.rpc.mockImplementation(async (name: string, args: any) => {
      if (name === "app_bot_onboarding_first_value" && args.p_operation === "claim") return { ...h.lease };
      if (name === "prepare_app_onboarding_first_value_delivery") return (h.lease.content = args.event_content, true);
      if (name === "app_bot_onboarding_first_value" && args.p_operation === "authorize") {
        return { ...h.lease, first_value_profile: "welcome_v1" };
      }
      return "retry_scheduled";
    });

    expect(await prepareAppOnboardingFirstValue({}, { ...h, fetchPlan: moonReturningPlanResponse })).toBeNull();
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      delivered: false,
      failure_error_code: "profile_mismatch",
    }));
  });

  it("rejects a different app's content on authorize even with a matching projected profile", async () => {
    const moon = appOnboardingFirstValueContent("moon", id, await (await moonReturningPlanResponse()).json());
    const andy = appOnboardingFirstValueContent("andy", id, await (await andyPlanResponse()).json());
    const h = harness("moon", moon, { first_value_profile: "teaser_v1" });
    h.rpc.mockResolvedValueOnce({ ...h.lease }).mockResolvedValueOnce({ ...h.lease, content: andy });
    expect(await prepareAppOnboardingFirstValue({}, h)).toBeNull();
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      delivered: false, failure_error_code: "profile_mismatch",
    }));
  });

  it("schedules lifecycle readiness after response and leaves publication to the host", async () => {
    let task!: () => Promise<void>; const deliverLifecycle = vi.fn(async () => []);
    appOnboardingDeliveryAfterResponse({ after: fn => { task = fn; }, createClient: () => ({ schema: () => ({ rpc: async () => ({ data: null, error: null }) }) }), deliver: deliverLifecycle })();
    expect(deliverLifecycle).not.toHaveBeenCalled(); await task(); expect(deliverLifecycle).toHaveBeenCalledOnce();
  });
});

describe("appBotsHost first-value route integration", () => {
  it("claims and authorizes cleanly for matching and absent first_value_profile through the host route", async () => {
    for (const [slug, extra, fetchPlan, expectedMarker] of [
      ["moon", { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE }, moonReturningPlanResponse, "returning"],
      ["moon", { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE, first_value_profile: "teaser_v1" }, moonFreshTeaserPlanResponse, "fresh_teaser"],
      ["andy", { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE }, andyPlanResponse, "welcome"],
      ["andy", { profile: APP_ONBOARDING_FIRST_VALUE_PROFILE, first_value_profile: "welcome_v1" }, andyPlanResponse, "welcome"],
    ] as const) {
      const h = harness(slug, null, extra);
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc: h.rpc,
        resolve: h.resolve,
        fetchPlan,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
      });

      const response = await handle(
        hostFirstValueRequest(slug, { instance: instanceId, operation: "claim" }),
        ["bots", slug, "first-value"],
      );
      expect(response.status).toBe(200);
      const body = await response.json();
      expect(body.delivery).not.toHaveProperty("first_value_profile");
      expect(body.delivery).not.toHaveProperty("pairwise_subject");
      expect(body.delivery.content["com.atum.app_onboarding"]).toMatchObject({
        profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
        app_slug: slug,
        marker: expectedMarker,
      });
    }
  });

  it.each([
    ["moon", "welcome_v1"],
    ["andy", "teaser_v1"],
    ["moon", null],
    ["andy", "unknown_v1"],
    ["moon", 123],
  ] as const)("returns 200 { delivery: null } and settles profile_mismatch through the host route for %s with %j", async (slug, badProfile) => {
    const h = harness(slug, null, {
      profile: APP_ONBOARDING_FIRST_VALUE_PROFILE,
      first_value_profile: badProfile,
    });
    const fetchPlan = vi.fn();
    const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc: h.rpc,
      resolve: h.resolve,
      fetchPlan,
      enabled: () => true,
      publicOrigin: () => "https://api.atumplatform.com",
      conversationKey: () => new Uint8Array(32).fill(1),
    });

    const response = await handle(
      hostFirstValueRequest(slug, { instance: instanceId, operation: "claim" }),
      ["bots", slug, "first-value"],
    );
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ delivery: null });
    expect(fetchPlan).not.toHaveBeenCalled();
    expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
      target_delivery_id: id,
      target_lease_token: leaseToken,
      delivered: false,
      failure_error_code: "profile_mismatch",
      retry_after_seconds: 30,
    }));
  });

  it.each([undefined, "teaser_v1", "welcome_v1", null, ""] as const)(
    "checks the server profile %j again on standalone pre-send authorization", async profile => {
      const content = appOnboardingFirstValueContent("moon", id, await (await moonReturningPlanResponse()).json());
      const h = harness("moon", content, profile === undefined ? {} : { first_value_profile: profile });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc: h.rpc, enabled: () => true, publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
      });
      const response = await handle(hostFirstValueRequest("moon", {
        instance: instanceId, operation: "authorize", delivery_id: id, lease_token: leaseToken,
      }), ["bots", "moon", "first-value"]);
      if (profile === undefined || profile === "teaser_v1") {
        expect(response.status).toBe(200);
        expect(await response.json()).toEqual({
          delivery_id: id, lease_token: leaseToken, app_slug: "moon", room_id: h.lease.room_id,
          bot_user_id: h.lease.bot_user_id, person_user_id: h.lease.person_user_id,
          content, content_digest: "a".repeat(64), created_at: 1792440000000,
        });
        expect(h.rpc).toHaveBeenCalledOnce();
      } else {
        expect(response.status).toBe(503);
        expect(await response.json()).toEqual({ error: "unavailable" });
        expect(h.rpc).toHaveBeenLastCalledWith("settle_app_onboarding_first_value_delivery", expect.objectContaining({
          target_delivery_id: id, target_lease_token: leaseToken, delivered: false, failure_error_code: "profile_mismatch",
        }));
      }
    },
  );

  it.each([
    { operation: "claim" },
    { operation: "authorize", delivery_id: id, lease_token: leaseToken },
    { operation: "settle", delivery_id: id, lease_token: leaseToken, event_id: "$event" },
  ])("rejects client-supplied first_value_profile on $operation with 400 invalid_request", async input => {
    const rpc = vi.fn<Rpc>();
    const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc,
      enabled: () => true,
      publicOrigin: () => "https://api.atumplatform.com",
      conversationKey: () => new Uint8Array(32).fill(1),
    });

    const response = await handle(
      hostFirstValueRequest("moon", {
        instance: instanceId,
        ...input,
        first_value_profile: "teaser_v1",
      }),
      ["bots", "moon", "first-value"],
    );
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_request" });
    expect(rpc).not.toHaveBeenCalled();
  });
});
