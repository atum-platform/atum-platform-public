// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { dispatchBotTurn } from "../app-bots/dispatch";
import { botEnvelope, botEnvelopeHash, botRequestHash, sha256, type BotTurnInput, type FrozenBotTurn } from "../app-bots/envelope";
import { appBotsHost, botApiAppBinding, botPolicy } from "../app-bots/host";
import { botRpcError } from "../app-bots/errors";
import {
  BOT_KNOWN_PROVIDER_CODES,
  BOT_OUTCOME_CODES,
  EMPTY_BOT_POLICY,
  botAction,
  botSafeRetry,
  legacyBotPolicy,
  type BotPolicy,
} from "../app-bots/outcomes";
import type { MasAuthority, Rpc } from "../matrix-authority";

const UUID = (tail: number) => `20000000-0000-4000-8000-${String(tail).padStart(12, "0")}`;
const HOST_ID = UUID(1);
const HOST_TOKEN = "p".repeat(43);
const SENDER = "@owner-policy:atumplatform.com";

function parseSse(stream: string): Array<{ event: string; data: Record<string, unknown> }> {
  return stream
    .trim()
    .split("\n\n")
    .filter(Boolean)
    .map((block) => {
      const lines = block.split("\n");
      const event = lines.find(line => line.startsWith("event: "))?.slice(7) ?? "";
      const rawData = lines.find(line => line.startsWith("data: "))?.slice(6) ?? "{}";
      return { event, data: JSON.parse(rawData) as Record<string, unknown> };
    });
}

function makeTurn(
  slug: string,
  roomKind: "direct" | "group" = "direct",
  overrides: Partial<Pick<FrozenBotTurn, "app_id" | "retrieval_enabled" | "dispatch_deadline">> = {},
) {
  const invocationKind = roomKind === "direct" ? "direct" : "mention";
  const input: BotTurnInput = {
    v: 1,
    instance: UUID(10),
    room_id: `!policy-${slug}-${roomKind}:atumplatform.com`,
    event_id: `$evt-${slug}-${roomKind}`,
    event_ts: 1_759_800_000_000,
    sender: SENDER,
    sender_device: "DEVICE1",
    room: { kind: roomKind, member_count: roomKind === "direct" ? 2 : 3 },
    invocation: { kind: invocationKind, text: "hello policy" },
    quote: null,
    request_hash: "",
  };
  input.request_hash = botRequestHash(slug, input);
  const base: Omit<FrozenBotTurn, "envelope_sha256"> = {
    turn_id: UUID(20),
    app_id: overrides.app_id ?? UUID(30),
    app_version_id: UUID(31),
    sender_principal: UUID(32),
    profile: roomKind === "direct" ? "atum.turn-memory/1" : "atum.turn-room/1",
    subject_id: `ps_${"a".repeat(43)}`,
    installation_id: UUID(33),
    authority: null,
    guest_consent_at: null,
    link_epoch: 1,
    locale: "vi",
    display_name: "Policy User",
    conversation_id: UUID(34),
    memory_context_id: roomKind === "direct" ? UUID(35) : null,
    room_kind: roomKind,
    invocation_kind: invocationKind,
    quote_source: null,
    quote_event_id: null,
    request_hash: input.request_hash,
    dispatch_deadline: overrides.dispatch_deadline ?? new Date(Date.now() + 120_000).toISOString(),
    retrieval_enabled: overrides.retrieval_enabled ?? false,
  };
  const frozen: FrozenBotTurn = {
    ...base,
    envelope_sha256: botEnvelopeHash(botEnvelope({ ...base, envelope_sha256: "" } as FrozenBotTurn, input)),
  };
  return { input, frozen };
}

function resolvedConfig(frozen: FrozenBotTurn) {
  return {
    kind: "remote" as const,
    baseUrl: new URL("https://provider.example"),
    token: "provider-token",
    appId: frozen.app_id,
    appVersionId: frozen.app_version_id,
    roomProfile: frozen.room_kind === "group" ? frozen.profile : null,
    registration: { ordinaryProfile: frozen.profile },
  };
}

function turnRequest(
  slug: string,
  body: unknown,
  auth: { host?: string; token?: string } = {},
) {
  return new Request(`https://api.atumplatform.com/api/matrix/v1/app-bots/host/bots/${slug}/turns`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${auth.token ?? HOST_TOKEN}`,
      "x-atum-bot-host": auth.host ?? HOST_ID,
      "content-type": "application/json",
      accept: "text/event-stream",
    },
    body: JSON.stringify(body),
  });
}

function botApiRequest(slug: string, route: string[], body: unknown) {
  return new Request(`https://api.atumplatform.com/api/matrix/v1/app-bots/host/bots/${slug}/bot-api/${route.join("/")}`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${HOST_TOKEN}`,
      "x-atum-bot-host": HOST_ID,
      "content-type": "application/json",
    },
    body: JSON.stringify(body),
  });
}

/** Exact pre-PR-1 reference implementations for exhaustive parity checking. */
function referenceBotSafeRetry(slug: string, code: string): boolean {
  return (slug === "moon" && code === "turn_busy") || (slug === "andy" && code === "busy");
}
function referenceCanonicalRetrieval(slug: string): boolean {
  return slug === "moon" || slug === "andy";
}
function referenceOpenSharedMemory(slug: string): boolean {
  return slug === "moon";
}
function referenceBotAction(code: string, slug: string, purchaseRoute = "chat") {
  if (slug === "skinexa") {
    if (code === "guest_limit_reached") return { kind: "connect_account", app: slug };
    if (code === "quota_unavailable") return { kind: "retry_later" };
    if (code === "busy") return { kind: "wait" };
    if (code === "outcome_unknown") return { kind: "acknowledge_unknown" };
  }
  return code === "needs_setup" ? { kind: "open_setup", app: slug }
    : code === "needs_intake" || code === "app_timeout" && slug === "moon"
      ? { kind: "open_app_route", app: slug, route_id: "chat" }
      : code === "allowance_exhausted" ? { kind: "open_app_route", app: slug, route_id: purchaseRoute }
        : code === "groups_unavailable" ? { kind: "open_bot_dm", app: slug } : null;
}

beforeEach(() => { vi.spyOn(console, "warn").mockImplementation(() => {}); });
afterEach(() => { vi.restoreAllMocks(); });

describe("A1 PR 1: split policy parsing from Bot API transport binding", () => {
  it("parses botPolicy when bot_id and transport_mode are null, while botApiAppBinding still throws 503", () => {
    const legacyEntry = {
      profile: "atum.app-bots-host/1",
      bots: [
        { slug: "moon", app_id: UUID(30), bot_id: null, transport_mode: null },
        {
          slug: "acme",
          app_id: UUID(31),
          bot_id: null,
          transport_mode: null,
          open_shared_memory: true,
          safe_retry_codes: ["busy"],
          canonical_retrieval: true,
          outcome_actions: { app_timeout: "open_app_route", guest_limit_reached: "connect_account" },
        },
      ],
    };

    expect(botPolicy(legacyEntry, "moon")).toEqual({
      open_shared_memory: true,
      safe_retry_codes: ["turn_busy"],
      canonical_retrieval: true,
      outcome_actions: { app_timeout: "open_app_route" },
    });
    expect(botPolicy(legacyEntry, "acme")).toEqual({
      open_shared_memory: true,
      safe_retry_codes: ["busy"],
      canonical_retrieval: true,
      outcome_actions: { app_timeout: "open_app_route", guest_limit_reached: "connect_account" },
    });

    expect(() => botApiAppBinding(legacyEntry, "moon")).toThrowError("unavailable");
    expect(() => botApiAppBinding(legacyEntry, "acme")).toThrowError("unavailable");
    try {
      botApiAppBinding(legacyEntry, "moon");
    } catch (error) {
      expect(error).toMatchObject({ status: 503, code: "unavailable" });
    }
  });

  it("runs a turn route cleanly for a bot with null bot_id and transport_mode while Bot API route returns 503", async () => {
    const { input, frozen } = makeTurn("moon", "direct");
    const rpc = vi.fn<Rpc>(async (name, args) => {
      if (name === "app_bot_host_bots") {
        return {
          profile: "atum.app-bots-host/1",
          bots: [{ slug: "moon", app_id: frozen.app_id, bot_id: null, transport_mode: null }],
        };
      }
      if (name === "app_bot_turn_begin") {
        return { turn_id: frozen.turn_id, state: "dispatching", outcome: null, grant: frozen };
      }
      if (name === "app_bot_turn_attempt_begin") return { attempt: 1 };
      if (name === "app_bot_turn_finish") return { outcome: args.p_outcome };
      return true;
    });
    const remote = vi.fn(async function* () {
      yield { event: "message.complete" as const, data: { message_id: frozen.turn_id, text: "Legacy turn ok" } };
    });
    const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc,
      enabled: () => true,
      publicOrigin: () => "https://api.atumplatform.com",
      conversationKey: () => new Uint8Array(32).fill(1),
      resolve: (async () => resolvedConfig(frozen)) as never,
      remote: remote as never,
    });

    const turnRes = await handle(turnRequest("moon", input), ["bots", "moon", "turns"]);
    expect(turnRes.status).toBe(200);
    const events = parseSse(await turnRes.text());
    expect(events).toEqual([
      { event: "accepted", data: { turn_id: frozen.turn_id, replay: false } },
      { event: "reply", data: { turn_id: frozen.turn_id, text: "Legacy turn ok", locale: "vi" } },
    ]);

    // An unusable cached transport is rechecked once and still strictly refused.
    const botApiRes = await handle(
      botApiRequest("moon", ["webhook", "claim"], { owner: "host-owner", limit: 1 }),
      ["bots", "moon", "bot-api", "webhook", "claim"],
    );
    expect(botApiRes.status).toBe(503);
    expect(await botApiRes.json()).toEqual({ error: "unavailable" });
    expect(rpc.mock.calls.filter(call => call[0] === "app_bot_host_bots")).toHaveLength(2);
  });

  it("caches raw app_bot_host_bots per host credential for 30s and isolates credentials", async () => {
    let clock = 1_760_000_000_000;
    const moonTurn = makeTurn("moon", "direct", { app_id: UUID(41) });
    const andyTurn = makeTurn("andy", "direct", { app_id: UUID(42) });
    const rpc = vi.fn<Rpc>(async (name) => {
      if (name === "app_bot_host_bots") {
        return {
          profile: "atum.app-bots-host/1",
          bots: [
            { slug: "moon", app_id: UUID(41), bot_id: null, transport_mode: null },
            { slug: "andy", app_id: UUID(42), bot_id: null, transport_mode: null },
          ],
        };
      }
      if (name === "app_bot_turn_begin") {
        return { turn_id: UUID(99), state: "refused", outcome: "app_timeout", grant: null, locale: "vi" };
      }
      throw new Error(`unexpected ${name}`);
    });
    const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc,
      now: () => clock,
      enabled: () => true,
      publicOrigin: () => "https://api.atumplatform.com",
      conversationKey: () => new Uint8Array(32).fill(1),
    });

    // First host credential fetches once and serves both moon and andy within 30s.
    const moonRes = await handle(turnRequest("moon", moonTurn.input), ["bots", "moon", "turns"]);
    expect(moonRes.status).toBe(200);
    expect(parseSse(await moonRes.text()).at(-1)).toEqual({
      event: "notice",
      data: { turn_id: UUID(99), code: "app_timeout", locale: "vi", action: { kind: "open_app_route", app: "moon", route_id: "chat" } },
    });

    clock += 10_000;
    const andyRes = await handle(turnRequest("andy", andyTurn.input), ["bots", "andy", "turns"]);
    expect(andyRes.status).toBe(200);
    expect(parseSse(await andyRes.text()).at(-1)).toEqual({
      event: "notice",
      data: { turn_id: UUID(99), code: "app_timeout", locale: "vi", action: null },
    });
    expect(rpc.mock.calls.filter(call => call[0] === "app_bot_host_bots")).toHaveLength(1);

    // Vary each component independently so dropping either part of the key fails.
    for (const auth of [{ host: UUID(999) }, { token: "q".repeat(43) }]) {
      const otherRes = await handle(turnRequest("moon", moonTurn.input, auth), ["bots", "moon", "turns"]);
      expect(otherRes.status).toBe(200);
      await otherRes.text();
    }
    expect(rpc.mock.calls.filter(call => call[0] === "app_bot_host_bots")).toHaveLength(3);

    // After TTL (30s) expires, the first host credential refreshes.
    clock += 20_000;
    await handle(turnRequest("moon", moonTurn.input), ["bots", "moon", "turns"]);
    expect(rpc.mock.calls.filter(call => call[0] === "app_bot_host_bots")).toHaveLength(4);
  });

  it("never accepts policy fields from the turn request body (client-trust invariant)", async () => {
    const { input } = makeTurn("skinexa", "direct");
    const rpc = vi.fn<Rpc>(async () => { throw new Error("must_not_reach_rpc"); });
    const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc,
      enabled: () => true,
      publicOrigin: () => "https://api.atumplatform.com",
      conversationKey: () => new Uint8Array(32).fill(1),
    });

    for (const spoof of [
      { ...input, policy: { open_shared_memory: true, safe_retry_codes: ["busy"], canonical_retrieval: true, outcome_actions: {} } },
      { ...input, outcome_actions: { app_timeout: "open_app_route" } },
      { ...input, safe_retry_codes: ["turn_busy"] },
      { ...input, canonical_retrieval: true },
      { ...input, open_shared_memory: true },
    ]) {
      const response = await handle(turnRequest("skinexa", spoof), ["bots", "skinexa", "turns"]);
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ error: "invalid_request" });
    }
    expect(rpc).not.toHaveBeenCalled();
  });
});

describe("A1 PR 1: full slug x outcome-code and retry-code parity matrix", () => {
  const SLUGS = ["moon", "andy", "skinexa", "acme"] as const;
  const EXTRA_NOTICE_CODES = [
    "unsupported_content",
    "message_too_long",
    "cannot_read",
    "notice_throttled",
    "already_published",
    "undeliverable",
  ] as const;
  const ALL_OUTCOME_CODES = [...BOT_OUTCOME_CODES, ...EXTRA_NOTICE_CODES] as const;
  const EXPLICIT_PROJECTIONS: Record<(typeof SLUGS)[number], BotPolicy> = {
    moon: {
      open_shared_memory: true,
      safe_retry_codes: ["turn_busy"],
      canonical_retrieval: true,
      outcome_actions: { app_timeout: "open_app_route" },
    },
    andy: {
      open_shared_memory: false,
      safe_retry_codes: ["busy"],
      canonical_retrieval: true,
      outcome_actions: {},
    },
    skinexa: {
      open_shared_memory: false,
      safe_retry_codes: [],
      canonical_retrieval: false,
      outcome_actions: {
        guest_limit_reached: "connect_account",
        quota_unavailable: "retry_later",
        busy: "wait",
        outcome_unknown: "acknowledge_unknown",
      },
    },
    acme: EMPTY_BOT_POLICY,
  };

  it("matches pre-PR-1 botAction byte-for-byte across all slugs, outcome codes, and purchase routes (old & new projections)", () => {
    for (const slug of SLUGS) {
      const oldProjection = {
        profile: "atum.app-bots-host/1",
        bots: [{ slug, app_id: UUID(50), bot_id: null, transport_mode: null }],
      };
      const newProjection = {
        profile: "atum.app-bots-host/1",
        bots: [{ slug, app_id: UUID(50), bot_id: null, transport_mode: null, ...EXPLICIT_PROJECTIONS[slug] }],
      };
      const policyFromOld = botPolicy(oldProjection, slug);
      const policyFromNew = botPolicy(newProjection, slug);

      expect(policyFromOld, `${slug} old==new`).toEqual(policyFromNew);
      expect(policyFromOld.open_shared_memory, `${slug} open_shared_memory`).toBe(referenceOpenSharedMemory(slug));
      expect(policyFromOld.canonical_retrieval, `${slug} canonical_retrieval`).toBe(referenceCanonicalRetrieval(slug));

      for (const code of ALL_OUTCOME_CODES) {
        for (const route of [undefined, "billing"]) {
          const expected = JSON.stringify(referenceBotAction(code, slug, route));
          for (const policy of [policyFromOld, policyFromNew]) {
            expect(JSON.stringify(botAction(code, slug, policy, route)), `${slug}/${code}/${route}`).toBe(expected);
          }
        }
      }
    }
  });

  it("matches pre-PR-1 botSafeRetry across all raw provider codes and keeps raw codes distinct from mapped outcomes", () => {
    const rawCodes = [
      ...BOT_KNOWN_PROVIDER_CODES,
      "deadline",
      "incomplete_turn",
      "malformed_provider_stream",
      "provider_timeout",
      "provider_transport_failed",
      "app_timeout",
      "outcome_unknown",
      "needs_setup",
      "rate_limited",
    ];
    for (const slug of SLUGS) {
      const oldPolicy = botPolicy({ profile: "atum.app-bots-host/1", bots: [{ slug, app_id: UUID(51) }] }, slug);
      const newPolicy = botPolicy({
        profile: "atum.app-bots-host/1",
        bots: [{ slug, app_id: UUID(51), ...EXPLICIT_PROJECTIONS[slug] }],
      }, slug);
      for (const code of rawCodes) {
        expect(botSafeRetry(oldPolicy, code), `${slug}/${code} old`).toBe(referenceBotSafeRetry(slug, code));
        expect(botSafeRetry(newPolicy, code), `${slug}/${code} new`).toBe(referenceBotSafeRetry(slug, code));
      }
    }
    // Explicit raw-vs-mapped distinction: both turn_busy and busy map to outcome "busy",
    // yet moon only retries raw "turn_busy" and andy only retries raw "busy".
    expect(botSafeRetry(legacyBotPolicy("moon"), "turn_busy")).toBe(true);
    expect(botSafeRetry(legacyBotPolicy("moon"), "busy")).toBe(false);
    expect(botSafeRetry(legacyBotPolicy("andy"), "busy")).toBe(true);
    expect(botSafeRetry(legacyBotPolicy("andy"), "turn_busy")).toBe(false);
  });

  it("ignores Object.prototype keys in legacyBotPolicy and botAction", () => {
    for (const key of ["toString", "constructor", "valueOf", "__proto__"]) {
      expect(legacyBotPolicy(key)).toEqual(EMPTY_BOT_POLICY);
      expect(botAction(key, "moon", legacyBotPolicy("moon"))).toBeNull();
    }
  });
});

describe("A1 PR 1: malformed and partial policy projections fail closed", () => {
  const validBot = {
    slug: "acme",
    app_id: UUID(60),
    open_shared_memory: false,
    safe_retry_codes: [] as string[],
    canonical_retrieval: false,
    outcome_actions: {},
  };

  function turnHandler(rpc: Rpc) {
    return appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc, enabled: () => true, publicOrigin: () => "https://api.atumplatform.com",
      conversationKey: () => new Uint8Array(32).fill(1),
    });
  }

  it.each(["missing", "partial"] as const)("refreshes a %s sibling entry cached by another slug", async (kind) => {
    const moon = { slug: "moon", app_id: UUID(61) };
    const partial = { slug: "acme", app_id: validBot.app_id, canonical_retrieval: true, safe_retry_codes: [] };
    let reads = 0;
    const handle = turnHandler(async name => {
      if (name === "app_bot_host_bots") return {
        profile: "atum.app-bots-host/1",
        bots: ++reads === 1 ? (kind === "missing" ? [moon] : [moon, partial]) : [moon, validBot],
      };
      if (name === "app_bot_turn_begin") return { state: "refused", outcome: "busy", grant: null };
      throw new Error(name);
    });
    for (const slug of ["moon", "acme", "acme"]) {
      const res = await handle(turnRequest(slug, makeTurn(slug).input), ["bots", slug, "turns"]);
      expect(res.status).toBe(200);
      expect(parseSse(await res.text()).at(-1)).toMatchObject({ event: "notice", data: { code: "busy" } });
    }
    expect(reads).toBe(2);
  });

  it("refreshes malformed policy after a successful transport lookup without changing the raw row", async () => {
    const raw = Object.freeze({ slug: "acme", app_id: validBot.app_id, bot_id: UUID(65),
      transport_mode: "legacy_turn", safe_retry_codes: Object.freeze(["busy"]) });
    let reads = 0;
    const handle = turnHandler(async name => {
      if (name === "app_bot_host_bots") return { profile: "atum.app-bots-host/1", bots: [++reads === 1 ? raw : validBot] };
      if (name === "app_bot_turn_begin") return { state: "refused", outcome: "busy", grant: null };
      throw new Error(name);
    });
    const transport = await handle(botApiRequest("acme", ["webhook", "claim"], {}),
      ["bots", "acme", "bot-api", "webhook", "claim"]);
    expect(transport.status).toBe(409);
    expect(await transport.json()).toEqual({ error: "bot_api_not_active" });
    const req = turnRequest("acme", makeTurn("acme").input);
    req.headers.set("x-atum-bot-policy", JSON.stringify({ outcome_actions: { busy: "wait" } }));
    const res = await handle(req, ["bots", "acme", "turns"]);
    expect(res.status).toBe(200);
    expect(parseSse(await res.text()).at(-1)?.data.action).toBeNull();
    expect(reads).toBe(2);
  });

  it("does not dispatch a grant under a cached policy from a previous app with the same slug", async () => {
    const { input, frozen } = makeTurn("acme");
    const remote = vi.fn();
    let reads = 0;
    const rpc = vi.fn<Rpc>(async name => {
      if (name === "app_bot_host_bots") return { profile: "atum.app-bots-host/1",
        bots: [{ ...validBot, app_id: ++reads === 1 ? validBot.app_id : frozen.app_id }] };
      if (name === "app_bot_turn_begin") return reads === 1 ? { state: "dispatching", outcome: null, grant: frozen }
        : { state: "refused", outcome: "busy", grant: null };
      throw new Error(name);
    });
    const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc, enabled: () => true, publicOrigin: () => null, conversationKey: () => new Uint8Array(32),
      resolve: (async () => resolvedConfig(frozen)) as never, remote: remote as never,
    });
    const res = await handle(turnRequest("acme", input), ["bots", "acme", "turns"]);
    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "unavailable" });
    expect(rpc.mock.calls.map(([name]) => name)).toEqual(["app_bot_host_bots", "app_bot_turn_begin"]);
    expect(remote).not.toHaveBeenCalled();
    const retry = await handle(turnRequest("acme", input), ["bots", "acme", "turns"]);
    expect(retry.status).toBe(200);
    expect(parseSse(await retry.text()).at(-1)?.data.code).toBe("busy");
    expect(reads).toBe(2);
  });

  it.each([
    ["app_bot_host_bots", "app_bot_unauthenticated", 401, "unauthenticated"],
    ["app_bot_host_bots", "unknown_rpc_error", 503, "unavailable"],
    ["app_bot_host_bots", "missing", 404, "unknown_bot"],
    ["app_bot_host_bots", "malformed", 503, "unavailable"],
    ["app_bot_host_bots", "partial", 503, "unavailable"],
    ["app_bot_host_bots", "unsafe_retry", 503, "unavailable"],
    ["app_bot_turn_begin", "bot_disabled", 403, "bot_disabled"],
    ["app_bot_turn_begin", "app_bot_unknown", 404, "unknown_bot"],
    ["app_bot_turn_begin", "lease_not_held", 409, "lease_not_held"],
    ["app_bot_turn_begin", "turn_conflict", 409, "turn_conflict"],
    ["app_bot_turn_begin", "rate_limited", 429, "rate_limited"],
  ] as const)("preserves %s / %s errors before streaming", async (stage, failure, status, code) => {
    const profile = "atum.app-bots-host/1";
    const rpc = vi.fn<Rpc>(async name => {
      if (name !== stage) return { profile, bots: [{ ...validBot, state: "disabled" }] };
      if (failure === "missing") return { profile, bots: [] };
      if (failure === "malformed") return { profile, bots: [null] };
      if (failure === "partial") return { profile, bots: [{ slug: "acme", app_id: UUID(60),
        open_shared_memory: true, canonical_retrieval: false }] };
      if (failure === "unsafe_retry") return { profile, bots: [{ ...validBot, safe_retry_codes: ["provider_timeout"] }] };
      throw botRpcError({ message: failure });
    });
    const handle = turnHandler(rpc);
    const res = await handle(turnRequest("acme", makeTurn("acme").input), ["bots", "acme", "turns"]);
    expect(res.status).toBe(status);
    expect(await res.json()).toMatchObject({ error: code });
    if (status === 429) expect(res.headers.get("retry-after")).toBe("60");
    expect(rpc.mock.calls.map(([name]) => name)).toEqual(stage === "app_bot_host_bots"
      ? ["app_bot_host_bots"] : ["app_bot_host_bots", "app_bot_turn_begin"]);
  });

  it("rejects bad profile, unknown/invalid/duplicate slug, and invalid app_id", () => {
    expect(() => botPolicy(null, "moon")).toThrowError("unavailable");
    expect(() => botPolicy({ profile: "wrong/1", bots: [] }, "moon")).toThrowError("unavailable");
    expect(() => botPolicy({ profile: "atum.app-bots-host/1", bots: "not-array" }, "moon")).toThrowError("unavailable");
    expect(() => botPolicy({ profile: "atum.app-bots-host/1", bots: [{ slug: "moon", app_id: "not-a-uuid" }] }, "moon"))
      .toThrowError("unavailable");
    expect(() => botPolicy({
      profile: "atum.app-bots-host/1",
      bots: [{ slug: "moon", app_id: UUID(60) }, { slug: "moon", app_id: UUID(61) }],
    }, "moon")).toThrowError("unavailable");

    for (const badSlug of ["missing", "", "UPPER", "has space"]) {
      try {
        botPolicy({ profile: "atum.app-bots-host/1", bots: [{ slug: "moon", app_id: UUID(60) }] }, badSlug);
        expect.unreachable(`expected 404 for ${badSlug}`);
      } catch (error) {
        expect(error).toMatchObject({ status: 404, code: "unknown_bot" });
      }
    }
  });

  it("rejects partial policy projections and malformed policy field types/values with 503", () => {
    const protoPolluted = JSON.parse('{"__proto__":"wait"}');
    const malformedBots: Array<[string, Record<string, unknown>]> = [
      ["present undefined", { slug: "moon", app_id: UUID(60), safe_retry_codes: undefined }],
      ["only open_shared_memory", { slug: "moon", app_id: UUID(60), open_shared_memory: true }],
      ["two keys", { slug: "moon", app_id: UUID(60), open_shared_memory: true, canonical_retrieval: true }],
      ["missing outcome_actions", { slug: "moon", app_id: UUID(60), open_shared_memory: true, safe_retry_codes: [], canonical_retrieval: true }],
      ["missing safe_retry_codes", { slug: "moon", app_id: UUID(60), open_shared_memory: true, canonical_retrieval: true, outcome_actions: {} }],
      ["all four null", { slug: "moon", app_id: UUID(60), open_shared_memory: null, safe_retry_codes: null, canonical_retrieval: null, outcome_actions: null }],
      ["non-boolean open_shared_memory", { ...validBot, open_shared_memory: "true" }],
      ["non-boolean canonical_retrieval", { ...validBot, canonical_retrieval: 1 }],
      ["non-array safe_retry_codes", { ...validBot, safe_retry_codes: "turn_busy" }],
      ["numeric retry code", { ...validBot, safe_retry_codes: [123] }],
      ["empty retry code", { ...validBot, safe_retry_codes: [""] }],
      ["uppercase retry code", { ...validBot, safe_retry_codes: ["TURN_BUSY"] }],
      ["retry code with space", { ...validBot, safe_retry_codes: ["turn busy"] }],
      ["retry code with colon", { ...validBot, safe_retry_codes: ["busy:turn_busy"] }],
      ...["custom_busy", "app_timeout", "outcome_unknown", "provider_timeout", "temporarily_unavailable",
        "malformed_provider_stream", "turn_failed", "deadline"].map((code): [string, Record<string, unknown>] =>
        [code, { ...validBot, safe_retry_codes: ["busy", code] }]),
      ["oversized safe_retry_codes", { ...validBot, safe_retry_codes: Array.from({ length: 65 }, (_, i) => `code_${i}`) }],
      ["null outcome_actions", { ...validBot, outcome_actions: null }],
      ["array outcome_actions", { ...validBot, outcome_actions: [] }],
      ["Date outcome_actions", { ...validBot, outcome_actions: new Date() }],
      ["unknown outcome code", { ...validBot, outcome_actions: { invented_outcome: "wait" } }],
      ["unknown action kind", { ...validBot, outcome_actions: { busy: "launch_rocket" } }],
      ["non-string action kind", { ...validBot, outcome_actions: { busy: 42 } }],
      ["proto key in outcome_actions", { ...validBot, outcome_actions: protoPolluted }],
      ["constructor key in outcome_actions", { ...validBot, outcome_actions: { constructor: "wait" } }],
    ];

    for (const [label, bot] of malformedBots) {
      try {
        botPolicy({ profile: "atum.app-bots-host/1", bots: [bot] }, String(bot.slug));
        expect.unreachable(`expected 503 for ${label}`);
      } catch (error) {
        expect(error, label).toMatchObject({ status: 503, code: "unavailable" });
      }
    }
  });

  it("fails closed with 503 before app_bot_turn_begin on malformed projection and does not poison cache", async () => {
    const { input } = makeTurn("acme", "direct", { app_id: UUID(60) });
    let returnValid = false;
    const rpc = vi.fn<Rpc>(async (name) => {
      if (name === "app_bot_host_bots") {
        return {
          profile: "atum.app-bots-host/1",
          bots: [returnValid
            ? validBot
            : { ...validBot, outcome_actions: { busy: "bogus_action" } }],
        };
      }
      if (name === "app_bot_turn_begin") {
        return { turn_id: UUID(61), state: "refused", outcome: "needs_setup", grant: null, locale: "vi" };
      }
      throw new Error(`unexpected ${name}`);
    });
    const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc,
      enabled: () => true,
      publicOrigin: () => "https://api.atumplatform.com",
      conversationKey: () => new Uint8Array(32).fill(1),
    });

    const bad = await handle(turnRequest("acme", input), ["bots", "acme", "turns"]);
    expect(bad.status).toBe(503);
    expect(await bad.json()).toEqual({ error: "unavailable" });
    expect(rpc.mock.calls.map(call => call[0])).toEqual(["app_bot_host_bots"]);

    // Once the SQL projection recovers, the next call succeeds immediately (error was not cached).
    returnValid = true;
    const ok = await handle(turnRequest("acme", input), ["bots", "acme", "turns"]);
    expect(ok.status).toBe(200);
    expect(parseSse(await ok.text()).at(-1)).toEqual({
      event: "notice",
      data: { turn_id: UUID(61), code: "needs_setup", locale: "vi", action: { kind: "open_setup", app: "acme" } },
    });
  });
});

describe("A1 PR 1: terminal SSE events across group silence, grantless notices, replay, old & new projections", () => {
  it("serializes grantless notices with policy-driven actions and keeps group/silent codes silent", async () => {
    const acmePolicy: BotPolicy = {
      open_shared_memory: false,
      safe_retry_codes: [],
      canonical_retrieval: false,
      outcome_actions: {
        guest_limit_reached: "connect_account",
        quota_unavailable: "retry_later",
        busy: "wait",
        outcome_unknown: "acknowledge_unknown",
        app_timeout: "open_app_route",
      },
    };
    const hostBots = {
      profile: "atum.app-bots-host/1",
      bots: [
        // Old projection (keys absent) for moon, andy, skinexa
        { slug: "moon", app_id: UUID(71), bot_id: null, transport_mode: null },
        { slug: "andy", app_id: UUID(72), bot_id: null, transport_mode: null },
        { slug: "skinexa", app_id: UUID(73), bot_id: null, transport_mode: null },
        // New projection for a fourth app with zero per-app code
        { slug: "acme", app_id: UUID(74), bot_id: null, transport_mode: null, ...acmePolicy },
      ],
    };

    const cases: Array<{
      slug: string;
      room: "direct" | "group";
      admitted: Record<string, unknown>;
      expected: { event: string; data: Record<string, unknown> };
    }> = [
      {
        slug: "skinexa",
        room: "direct",
        admitted: { turn_id: UUID(80), state: "refused", outcome: "guest_limit_reached", grant: null, locale: "en" },
        expected: {
          event: "notice",
          data: { turn_id: UUID(80), code: "guest_limit_reached", locale: "en", action: { kind: "connect_account", app: "skinexa" } },
        },
      },
      {
        slug: "moon",
        room: "direct",
        admitted: { turn_id: UUID(81), state: "reconciling", outcome: "app_timeout", grant: null, locale: "vi" },
        expected: {
          event: "notice",
          data: { turn_id: UUID(81), code: "app_timeout", locale: "vi", action: { kind: "open_app_route", app: "moon", route_id: "chat" } },
        },
      },
      {
        slug: "andy",
        room: "direct",
        admitted: { turn_id: UUID(82), state: "reconciling", outcome: "app_timeout", grant: null, locale: "vi" },
        expected: {
          event: "notice",
          data: { turn_id: UUID(82), code: "app_timeout", locale: "vi", action: null },
        },
      },
      {
        slug: "acme",
        room: "direct",
        admitted: { turn_id: UUID(83), state: "refused", outcome: "guest_limit_reached", grant: null, locale: "vi" },
        expected: {
          event: "notice",
          data: { turn_id: UUID(83), code: "guest_limit_reached", locale: "vi", action: { kind: "connect_account", app: "acme" } },
        },
      },
      {
        slug: "acme",
        room: "group",
        admitted: { turn_id: UUID(84), state: "refused", outcome: "guest_limit_reached", grant: null, locale: "vi" },
        expected: { event: "silent", data: { turn_id: UUID(84), code: "guest_limit_reached" } },
      },
      {
        slug: "moon",
        room: "direct",
        admitted: { turn_id: UUID(85), state: "published", outcome: "reply", grant: null, locale: "vi" },
        expected: { event: "silent", data: { turn_id: UUID(85), code: "already_published" } },
      },
      {
        slug: "moon",
        room: "direct",
        admitted: { turn_id: UUID(86), state: "refused", outcome: "superseded", grant: null, locale: "vi" },
        expected: { event: "silent", data: { turn_id: UUID(86), code: "superseded" } },
      },
    ];

    for (const c of cases) {
      const { input } = makeTurn(c.slug, c.room);
      const rpc = vi.fn<Rpc>(async (name) => {
        if (name === "app_bot_host_bots") return hostBots;
        if (name === "app_bot_turn_begin") return c.admitted;
        throw new Error(`unexpected ${name}`);
      });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
      });
      const res = await handle(turnRequest(c.slug, input), ["bots", c.slug, "turns"]);
      expect(res.status, `${c.slug}/${c.room}`).toBe(200);
      expect(parseSse(await res.text()).at(-1), `${c.slug}/${c.room}`).toEqual(c.expected);
    }
  });

  it("runs old-projection moon dispatch: retries raw turn_busy, refuses raw busy retry, and opens app route on app_timeout", async () => {
    // 1) Retries raw "turn_busy" and succeeds on attempt 2.
    {
      const { input, frozen } = makeTurn("moon", "direct");
      let attempt = 0;
      const rpc = vi.fn<Rpc>(async (name, args) => {
        if (name === "app_bot_host_bots") return { profile: "atum.app-bots-host/1", bots: [{ slug: "moon", app_id: frozen.app_id, bot_id: null, transport_mode: null }] };
        if (name === "app_bot_turn_begin") return { turn_id: frozen.turn_id, state: "dispatching", outcome: null, grant: frozen };
        if (name === "app_bot_turn_attempt_begin") return { attempt: ++attempt };
        if (name === "app_bot_turn_finish") return { outcome: args.p_outcome };
        return true;
      });
      const remote = vi.fn(async function* () {
        if (attempt === 1) yield { event: "error" as const, data: { code: "turn_busy" } };
        else yield { event: "message.complete" as const, data: { message_id: frozen.turn_id, text: "Recovered" } };
      });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
        resolve: (async () => resolvedConfig(frozen)) as never,
        remote: remote as never,
        wait: async () => {},
      });
      const res = await handle(turnRequest("moon", input), ["bots", "moon", "turns"]);
      expect(parseSse(await res.text()).at(-1)).toEqual({
        event: "reply",
        data: { turn_id: frozen.turn_id, text: "Recovered", locale: "vi" },
      });
      expect(attempt).toBe(2);
    }

    // 2) Does NOT retry raw "busy" on moon.
    {
      const { input, frozen } = makeTurn("moon", "direct");
      let attempt = 0;
      const rpc = vi.fn<Rpc>(async (name, args) => {
        if (name === "app_bot_host_bots") return { profile: "atum.app-bots-host/1", bots: [{ slug: "moon", app_id: frozen.app_id, bot_id: null, transport_mode: null }] };
        if (name === "app_bot_turn_begin") return { turn_id: frozen.turn_id, state: "dispatching", outcome: null, grant: frozen };
        if (name === "app_bot_turn_attempt_begin") return { attempt: ++attempt };
        if (name === "app_bot_turn_finish") return { outcome: args.p_outcome };
        return true;
      });
      const remote = vi.fn(async function* () {
        yield { event: "error" as const, data: { code: "busy" } };
      });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
        resolve: (async () => resolvedConfig(frozen)) as never,
        remote: remote as never,
        wait: async () => {},
      });
      const res = await handle(turnRequest("moon", input), ["bots", "moon", "turns"]);
      expect(parseSse(await res.text()).at(-1)).toEqual({
        event: "notice",
        data: { turn_id: frozen.turn_id, code: "busy", locale: "vi", action: null },
      });
      expect(attempt).toBe(1);
    }

    // 3) Old-projection moon maps deadline -> app_timeout with open_app_route action.
    {
      const { input, frozen } = makeTurn("moon", "direct", {
        dispatch_deadline: new Date(Date.now() - 1_000).toISOString(),
      });
      const rpc = vi.fn<Rpc>(async (name, args) => {
        if (name === "app_bot_host_bots") return { profile: "atum.app-bots-host/1", bots: [{ slug: "moon", app_id: frozen.app_id, bot_id: null, transport_mode: null }] };
        if (name === "app_bot_turn_begin") return { turn_id: frozen.turn_id, state: "dispatching", outcome: null, grant: frozen };
        if (name === "app_bot_turn_finish") return { outcome: args.p_outcome };
        return true;
      });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
      });
      const res = await handle(turnRequest("moon", input), ["bots", "moon", "turns"]);
      expect(parseSse(await res.text()).at(-1)).toEqual({
        event: "notice",
        data: {
          turn_id: frozen.turn_id,
          code: "app_timeout",
          locale: "vi",
          action: { kind: "open_app_route", app: "moon", route_id: "chat" },
        },
      });
    }
  });

  it("supports a synthetic fourth slug with custom policy (retry, replay, custom actions, group silence) with zero per-app code", async () => {
    const acmePolicy: BotPolicy = {
      open_shared_memory: true,
      safe_retry_codes: ["busy"],
      canonical_retrieval: true,
      outcome_actions: {
        app_timeout: "open_app_route",
        guest_limit_reached: "connect_account",
        busy: "wait",
        outcome_unknown: "acknowledge_unknown",
      },
    };
    const hostBotsFor = (appId: string) => ({
      profile: "atum.app-bots-host/1",
      bots: [{ slug: "acme", app_id: appId, bot_id: null, transport_mode: null, ...acmePolicy }],
    });

    // A) A fourth app can opt into the proven raw refusal "busy" without a slug branch.
    {
      const { input, frozen } = makeTurn("acme", "direct", { app_id: UUID(90) });
      let attempt = 0;
      const rpc = vi.fn<Rpc>(async (name, args) => {
        if (name === "app_bot_host_bots") return hostBotsFor(frozen.app_id);
        if (name === "app_bot_turn_begin") return { turn_id: frozen.turn_id, state: "dispatching", outcome: null, grant: frozen };
        if (name === "app_bot_turn_attempt_begin") return { attempt: ++attempt };
        if (name === "app_bot_turn_finish") return { outcome: args.p_outcome };
        return true;
      });
      const remote = vi.fn(async function* () {
        if (attempt === 1) yield { event: "error" as const, data: { code: "busy" } };
        else yield { event: "message.complete" as const, data: { message_id: frozen.turn_id, text: "Acme reply" } };
      });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
        resolve: (async () => resolvedConfig(frozen)) as never,
        remote: remote as never,
        wait: async () => {},
      });
      const res = await handle(turnRequest("acme", input), ["bots", "acme", "turns"]);
      expect(parseSse(await res.text())).toEqual([
        { event: "accepted", data: { turn_id: frozen.turn_id, replay: false } },
        { event: "reply", data: { turn_id: frozen.turn_id, text: "Acme reply", locale: "vi" } },
      ]);
      expect(attempt).toBe(2);
    }

    // B) Replay (canonical retrieval) succeeds when policy.canonical_retrieval AND frozen.retrieval_enabled are true.
    {
      const { input, frozen } = makeTurn("acme", "direct", { app_id: UUID(91), retrieval_enabled: true });
      const canonicalText = "Canonical Acme reply";
      const rpc = vi.fn<Rpc>(async (name) => {
        if (name === "app_bot_host_bots") return hostBotsFor(frozen.app_id);
        if (name === "app_bot_turn_begin") {
          return {
            turn_id: frozen.turn_id,
            state: "answered",
            outcome: "reply",
            replay: true,
            reply_sha256: sha256(canonicalText),
            grant: frozen,
          };
        }
        if (name === "app_bot_turn_attempt_begin") return { attempt: 1 };
        return true;
      });
      const remote = vi.fn(async function* () {
        yield { event: "message.complete" as const, data: { message_id: frozen.turn_id, text: canonicalText } };
      });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
        resolve: (async () => resolvedConfig(frozen)) as never,
        remote: remote as never,
      });
      const res = await handle(turnRequest("acme", input), ["bots", "acme", "turns"]);
      expect(parseSse(await res.text())).toEqual([
        { event: "accepted", data: { turn_id: frozen.turn_id, replay: true } },
        { event: "reply", data: { turn_id: frozen.turn_id, text: canonicalText, locale: "vi" } },
      ]);
    }

    // C) Custom declared outcome action on dispatched failure (deadline -> app_timeout -> open_app_route)
    //    and group silence on group failure.
    for (const roomKind of ["direct", "group"] as const) {
      const { input, frozen } = makeTurn("acme", roomKind, {
        app_id: UUID(92),
        dispatch_deadline: new Date(Date.now() - 1_000).toISOString(),
      });
      const rpc = vi.fn<Rpc>(async (name, args) => {
        if (name === "app_bot_host_bots") return hostBotsFor(frozen.app_id);
        if (name === "app_bot_turn_begin") return { turn_id: frozen.turn_id, state: "dispatching", outcome: null, grant: frozen };
        if (name === "app_bot_turn_finish") return { outcome: args.p_outcome };
        return true;
      });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
      });
      const res = await handle(turnRequest("acme", input), ["bots", "acme", "turns"]);
      expect(parseSse(await res.text()).at(-1)).toEqual({
        event: roomKind === "group" ? "silent" : "notice",
        data: {
          turn_id: frozen.turn_id,
          code: "app_timeout",
          locale: "vi",
          action: { kind: "open_app_route", app: "acme", route_id: "chat" },
        },
      });
    }

    // D) Null-attempt revocation refusal (dispatch.ts:86) threads policy through botAction.
    {
      const { input, frozen } = makeTurn("acme", "direct", { app_id: UUID(93) });
      const customSetupPolicy: BotPolicy = {
        ...acmePolicy,
        outcome_actions: { ...acmePolicy.outcome_actions, needs_setup: "connect_account" },
      };
      const rpc = vi.fn<Rpc>(async (name) => {
        if (name === "app_bot_host_bots") {
          return {
            profile: "atum.app-bots-host/1",
            bots: [{ slug: "acme", app_id: frozen.app_id, bot_id: null, transport_mode: null, ...customSetupPolicy }],
          };
        }
        if (name === "app_bot_turn_begin") return { turn_id: frozen.turn_id, state: "dispatching", outcome: null, grant: frozen };
        if (name === "app_bot_turn_attempt_begin") return { attempt: null, state: "refused", outcome: "needs_setup" };
        throw new Error(`unexpected ${name}`);
      });
      const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
        rpc,
        enabled: () => true,
        publicOrigin: () => "https://api.atumplatform.com",
        conversationKey: () => new Uint8Array(32).fill(1),
        resolve: (async () => resolvedConfig(frozen)) as never,
      });
      const res = await handle(turnRequest("acme", input), ["bots", "acme", "turns"]);
      expect(parseSse(await res.text()).at(-1)).toEqual({
        event: "notice",
        data: {
          turn_id: frozen.turn_id,
          code: "needs_setup",
          locale: "vi",
          action: { kind: "connect_account", app: "acme" },
        },
      });
    }
  });

  it("enforces both policy.canonical_retrieval AND frozen.retrieval_enabled on replay (dispatch.ts:65)", async () => {
    for (const [label, canonicalRetrieval, retrievalEnabled] of [
      ["policy false, frozen true", false, true],
      ["policy true, frozen false", true, false],
      ["policy false, frozen false", false, false],
    ] as const) {
      const { input, frozen } = makeTurn("acme", "direct", { retrieval_enabled: retrievalEnabled });
      const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
      const rpc = vi.fn<Rpc>(async (name, args) => {
        calls.push({ name, args });
        return true;
      });
      const remote = vi.fn();
      const policy: BotPolicy = { ...EMPTY_BOT_POLICY, canonical_retrieval: canonicalRetrieval };
      const terminal = await dispatchBotTurn(
        { host: HOST_ID, digest: "a".repeat(64), slug: "acme", instance: input.instance, policy },
        frozen,
        input,
        { code: "reply", reply_sha256: sha256("x") },
        new AbortController().signal,
        { rpc, resolve: (async () => resolvedConfig(frozen)) as never, remote: remote as never },
      );
      expect(terminal, label).toEqual({
        event: "silent",
        data: { turn_id: frozen.turn_id, code: "undeliverable" },
      });
      expect(remote, label).not.toHaveBeenCalled();
      expect(calls, label).toEqual([
        {
          name: "app_bot_turn_published",
          args: expect.objectContaining({ p_undeliverable: "replay_unavailable", p_event_ids: null }),
        },
      ]);
    }
  });
});
