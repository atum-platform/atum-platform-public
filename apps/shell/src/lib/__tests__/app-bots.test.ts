// @vitest-environment node
import { createServer } from "node:http";
import { once } from "node:events";
import { createHash } from "node:crypto";
import { afterEach, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
const intake = vi.hoisted(() => ({
  read: vi.fn(async () => ({ complete: false, missing: ["dob"], fields: [{ name: "dob", type: "date" }] })),
  submit: vi.fn(async () => ({ complete: true, missing: [], fields: [] })),
}));
vi.mock("../app-intake", () => ({
  AppIntakeError: class AppIntakeError extends Error {
    constructor(readonly status: number, readonly field: string | null = null) { super(`app_intake_${status}`); }
  },
  requireLegacyAppIntake: async () => [],
  readAppIntake: intake.read,
  submitAppIntake: intake.submit,
}));
import { AsyncLocalStorage } from "node:async_hooks";
import type { AppRouteRouteHandlerContext, AppRouteUserlandModule } from "next/dist/server/route-modules/app-route/module";
import { appBotsHost, hostBotCatalog } from "../app-bots/host";
import { AppBotError, botBody, botCredentials, parseBotTurn } from "../app-bots/input";
import { botEnvelope, botEnvelopeHash, botRequestHash, botUuid8, sha256, type BotTurnInput, type FrozenBotTurn } from "../app-bots/envelope";
import { botReplyParts } from "../app-bots/reply";
import { botAction, botOutcome, legacyBotPolicy } from "../app-bots/outcomes";
import { appBotsUser } from "../app-bots/user";
import { matrixDomainHandler, type MasAuthority, type Rpc } from "../matrix-authority";
import { BotApiHttpError } from "../bot-api/errors";
import { panelContextSurface, type PanelContextSurface, type PanelContextSurfaceResolver } from "../bot-api/panel-context";
import { readFileSync } from "node:fs";

const id = (n: number) => `10000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const sender = "@user-0123456789abcdef0123456789abcdef:atumplatform.com";
const input: BotTurnInput = { v: 1, instance: id(1), room_id: "!RoomExample:atumplatform.com", event_id: "$EventExample",
  event_ts: 1759800000000, sender, sender_device: "ATUMDESKTOP1", room: { kind: "direct", member_count: 2 },
  invocation: { kind: "direct", text: "What should I do today?" }, quote: null,
  request_hash: "ccd8a95d8ca61d9c2906282bfe8ffd27acdbf0477500a353c8e0689ad14076a8" };
const frozen: FrozenBotTurn = { turn_id: "7d0f8a52-3c1e-4b8e-9a51-2f6a9d1c0b77",
  app_id: "00000000-0000-4000-8000-000000000002", app_version_id: id(3), sender_principal: id(4),
  profile: "atum.turn-memory/1", subject_id: "ps_fixture1", installation_id: "5a1f0c2e-9b7d-4e3a-8c61-2d4f7b9e0a13",
  authority: null, guest_consent_at: null, link_epoch: 1, locale: "vi", display_name: "Người dùng Atum", conversation_id: "f239398d-7d67-8200-b97c-3bb555b2d484",
  memory_context_id: "00e1ac95-4e7c-8a1b-9035-abc85ebf9b61", room_kind: "direct", invocation_kind: "direct",
  quote_source: null, quote_event_id: null, request_hash: input.request_hash,
  envelope_sha256: "6819cb28f7f6472798c5312e664fe77606c8bd769b521dd143f82b35ffd2a33c",
  dispatch_deadline: new Date(Date.now() + 285000).toISOString(), retrieval_enabled: false };
const headers = { authorization: `Bearer ${"a".repeat(43)}`, "x-atum-bot-host": id(2),
  "content-type": "application/json", accept: "text/event-stream" };
const request = (body: unknown, extra: Record<string, string> = {}) => new Request("https://api.atumplatform.com/api/matrix/v1/app-bots/host/bots/moon/turns",
  { method: "POST", headers: { ...headers, ...extra }, body: JSON.stringify(body) });
const cleanups: Array<() => Promise<void>> = [];
afterEach(async () => { await Promise.all(cleanups.splice(0).map(fn => fn())); vi.clearAllMocks(); vi.restoreAllMocks(); vi.unstubAllEnvs(); });

it("matches the independently frozen request, UUIDv8 and metadata vectors", () => {
  expect(botRequestHash("moon", input)).toBe(input.request_hash);
  expect(botEnvelopeHash(botEnvelope(frozen, input))).toBe(frozen.envelope_sha256);
  const principal = "5a1f0c2e-9b7d-4e3a-8c61-2d4f7b9e0a13";
  expect(botUuid8(new Uint8Array(32).fill(1), `atum.app-bot.dm/1\n${frozen.app_id}\n${principal}`)).toBe(frozen.conversation_id);
  expect(botUuid8(new Uint8Array(32).fill(1), `atum.app-bot.memory/1\n${frozen.turn_id}`)).toBe(frozen.memory_context_id);
  const group: BotTurnInput = { ...input, room_id: "!GroupExample:atumplatform.com", event_id: "$ReplyExample",
    room: { kind: "group", member_count: 3 }, invocation: { kind: "reply", text: "Có thể giải thích thêm không?" },
    quote: { source: "bot", event_id: "$MoonAnswer", text: "Tuần này hợp để bắt đầu việc mới." } };
  expect(botRequestHash("moon", group)).toBe("d008767c2ee29432b7991628298a9fdd2e616818306eaaeffefefced20bf70ca");
});
it("serializes guest v2 authority without leaking its consent generation to the provider", () => {
  const guest: FrozenBotTurn = {
    ...frozen,
    turn_id: "33333333-3333-4333-8333-333333333333",
    app_id: "337ead93-5add-4977-b4c9-88a6cdc531bc",
    profile: "atum.turn-memory/2",
    subject_id: "ps_SkinexaFixture_0123456789ABCDEFG",
    installation_id: "22222222-2222-4222-8222-222222222222",
    authority: "guest",
    guest_consent_at: "2026-10-20T03:04:05.123456Z",
    link_epoch: null,
    conversation_id: "8b9e181b-8923-8ff5-8fff-debaafdbda55",
    memory_context_id: "44444444-4444-4444-8444-444444444444",
    envelope_sha256: "01cd5690cdea1273d60e0f275214eb12247df739c698b6c74ec2a47a2f4a0c0a",
  };
  const envelope = botEnvelope(guest, input);
  expect(envelope.subject).toMatchObject({ authority: "guest" });
  expect(envelope.subject).not.toHaveProperty("link_epoch");
  expect(JSON.stringify(envelope)).not.toContain("guest_consent_at");
  expect(JSON.stringify(envelope)).not.toContain("2026-10-20T03:04:05.123456Z");
  expect(botEnvelopeHash(envelope)).toBe(guest.envelope_sha256);
});
it("applies raw UTF-16 limits and rejects surrogates/forged authority before dispatch", async () => {
  expect(parseBotTurn("moon", input)).toEqual(input);
  for (const text of ["x".repeat(20001), "\ud800", "\udc00"]) {
    const bad = { ...input, invocation: { kind: "direct" as const, text } };
    bad.request_hash = botRequestHash("moon", bad);
    expect(() => parseBotTurn("moon", bad)).toThrow("invalid_request");
  }
  expect(() => parseBotTurn("moon", { ...input, payer: id(10) })).toThrow("invalid_request");
  expect(() => parseBotTurn("moon", { ...input, room: { kind: "group", member_count: 3 } })).toThrow("invalid_request");
  for (const name of ["origin", "cookie", "x-atum-principal"]) expect(() => botCredentials(request(input, { [name]: "fixture" }))).toThrow("unauthenticated");
  const oversized = request({ text: "x".repeat(16384) });
  await expect(botBody(oversized, 16384)).rejects.toThrow("invalid_request");
  await expect(botBody(new Request("https://example.test", { method: "POST", headers: { "content-type": "application/json" }, body: new Uint8Array([0x22, 0xff, 0x22]) }), 16384)).rejects.toThrow("invalid_request");
});
it("splits replies without losing bytes or splitting astral characters", () => {
  for (const text of ["x".repeat(16000), "🙂".repeat(8000), "a".repeat(5000) + "\n\n" + "b".repeat(6001)]) {
    const parts = botReplyParts(text);
    expect(parts.join("")).toBe(text);
    expect(parts.length).toBeLessThanOrEqual(4);
    expect(parts.every(part => Array.from(part).length <= 6000)).toBe(true);
  }
  for (const prefix of ["\n\n", "\n", " ", "\t", "\u2003"]) {
    const parts = botReplyParts(prefix + "x".repeat(6001));
    expect(parts[0]).toBe(prefix);
    expect(parts.join("")).toBe(prefix + "x".repeat(6001));
  }
});
it("binds consent, revoke and private outcomes only to the authenticated person", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const rpc = vi.fn<Rpc>(async name => name === "app_bot_turn_outcome"
    ? {profile: "atum.app-bot-outcome/1", state: "pending", code: null, action: null, locale: "vi"}
    : {profile: "atum.app-bot-status/1", bot: null, consent: "required", link: {state: "never_linked"}, room_id: null});
  const handle = appBotsUser(rpc, {enabled: () => true, appId: () => frozen.app_id,
    publicOrigin: () => "https://api.atumplatform.com", budget: async () => {}});
  const consent = {kind: "app-bot" as const, slug: "moon", action: "consent" as const};
  await handle(owner, request({disclosure_version: 1, locale: "vi"}), consent, "desktop");
  expect(rpc.mock.calls[0]).toEqual(["app_bot_consent", {p_principal: owner.principal, p_slug: "moon",
    p_version: 1, p_locale: "vi", p_accepted_via: "desktop"}]);
  for (const locale of ["en", "ja", "zh", "zh-hant"] as const) {
    await handle(owner, request({disclosure_version: 1, locale}), consent, "ios");
    expect(rpc.mock.calls.at(-1)).toEqual(["app_bot_consent", {p_principal: owner.principal, p_slug: "moon",
      p_version: 1, p_locale: locale, p_accepted_via: "ios"}]);
  }
  await expect(handle(owner, request({disclosure_version: 1, locale: "vi", principal: id(41)}), consent, "desktop")).rejects.toMatchObject({status: 400});
  await expect(handle(owner, request({disclosure_version: 1, locale: "vi", accepted_via: "ios"}), consent, "desktop"))
    .rejects.toMatchObject({status: 400});
  await expect(handle(owner, request({disclosure_version: 1, locale: "fr"}), consent, "ios"))
    .rejects.toMatchObject({status: 400});
  await handle(owner, new Request("https://api.atum.test", {method: "DELETE"}), consent, "desktop");
  expect(rpc.mock.calls.map(call => call[0])).toEqual([
    "app_bot_consent", "app_bot_consent", "app_bot_consent", "app_bot_consent", "app_bot_consent",
    "app_bot_consent_revoke", "app_bot_status",
  ]);
  await handle(owner, request({room_id: input.room_id, event_id: input.event_id}), {...consent, action: "outcome"}, "desktop");
  expect(rpc.mock.calls.at(-1)).toEqual(["app_bot_turn_outcome", {p_principal: owner.principal, p_slug: "moon", p_room: input.room_id, p_event: input.event_id}]);
  await expect(handle(owner, request({room_id: input.room_id, event_id: input.event_id, payer: id(41)}), {...consent, action: "outcome"}, "desktop")).rejects.toMatchObject({status: 400});
});
it("emits the canonical room or explicit null and refuses an incompatible status envelope", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const status = {kind: "app-bot" as const, slug: "moon", action: "status" as const};
  const get = new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot");
  const base = {profile: "atum.app-bot-status/1", bot: null, consent: {state: "required"}, link: {state: "never_linked"}};
  const handle = (envelope: Record<string, unknown>) => appBotsUser(vi.fn<Rpc>(async () => envelope), {
    enabled: () => true, appId: () => frozen.app_id,
    publicOrigin: () => "https://api.atumplatform.com", budget: async () => {}});
  const mapped = await handle({...base, room_id: "!moonCanonicalRoom:atum.example"})(owner, get, status, "desktop");
  expect(mapped.status).toBe(200);
  expect((await mapped.json()).room_id).toBe("!moonCanonicalRoom:atum.example");
  const unmapped = await handle({...base, room_id: null})(owner, get, status, "desktop");
  expect(unmapped.status).toBe(200);
  expect((await unmapped.json()).room_id).toBeNull();
  for (const envelope of [
    {...base},
    {...base, room_id: "room:atum.example"},
    {...base, room_id: "!ab"},
    {...base, room_id: `!${"a".repeat(1022)}:b`},
  ]) await expect(handle(envelope)(owner, get, status, "desktop")).rejects.toMatchObject({status: 503});
  // The other half of the frozen request direction: the status read carries no
  // query identity (a GET body cannot exist in this transport at all).
  await expect(handle({...base, room_id: null})(owner,
    new Request(`https://api.atum.test/api/matrix/v1/apps/moon/bot?ownerPrincipal=${id(40)}`), status, "desktop"))
    .rejects.toMatchObject({status: 400});
});
it("starts a database-catalog app with no compiled slug entry and commits only after room verification", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const appId = vi.fn(() => null);
  const verifyStartRoom = vi.fn(async () => true);
  const rpc = vi.fn<Rpc>(async (name, args) => {
    if (name !== "app_bot_start") throw new Error(`unexpected RPC ${name}`);
    return args.p_room === null
      ? { state: "create", botUserId: "@app-acme:atumplatform.com" }
      : { state: "ready", roomId: args.p_room, botUserId: "@app-acme:atumplatform.com" };
  });
  const handle = appBotsUser(rpc, { enabled: () => true, appId, publicOrigin: () => null,
    verifyStartRoom, budget: async () => {} });
  const resource = { kind: "app-bot" as const, slug: "acme", action: "start" as const };
  const requestId = id(70);

  const create = await handle(owner, request({ requestId }), resource, "desktop");
  expect(await create.json()).toEqual({ state: "create", botUserId: "@app-acme:atumplatform.com" });
  expect(appId).not.toHaveBeenCalled();
  expect(verifyStartRoom).not.toHaveBeenCalled();

  const ready = await handle(owner, request({ requestId, appVersion: "4.2.0", roomId: input.room_id }), resource, "ios");
  expect(await ready.json()).toEqual({ state: "ready", roomId: input.room_id,
    botUserId: "@app-acme:atumplatform.com" });
  expect(verifyStartRoom).toHaveBeenCalledWith(owner, input.room_id, "@app-acme:atumplatform.com");
  expect(rpc.mock.calls.slice(-2)).toEqual([
    ["app_bot_start", { p_principal: owner.principal, p_slug: "acme", p_request: requestId, p_room: null }],
    ["app_bot_start", { p_principal: owner.principal, p_slug: "acme", p_request: requestId,
      p_room: input.room_id, p_replace_room: null }],
  ]);
  expect(appId).not.toHaveBeenCalled();
});
it("refuses a candidate that fails server-side room verification before canonical recording", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const rpc = vi.fn<Rpc>(async () => ({ state: "create", botUserId: "@app-acme:atumplatform.com" }));
  const verifyStartRoom = vi.fn(async () => false);
  const handle = appBotsUser(rpc, { enabled: () => true, appId: () => null, publicOrigin: () => null,
    verifyStartRoom, budget: async () => {} });
  await expect(handle(owner, request({ requestId: id(71), roomId: input.room_id }),
    { kind: "app-bot", slug: "acme", action: "start" }, "desktop")).rejects.toMatchObject({ status: 403 });
  expect(rpc).toHaveBeenCalledTimes(1);
  expect(verifyStartRoom).toHaveBeenCalledTimes(1);
});
it("keeps a verified canonical winner and skips candidate proof and commit", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const canonical = "!canonical:atumplatform.com";
  const candidate = "!candidate:atumplatform.com";
  const rpc = vi.fn<Rpc>(async () => ({ state: "ready", roomId: canonical,
    botUserId: "@app-acme:atumplatform.com" }));
  const verifyStartRoom = vi.fn(async () => true);
  const handle = appBotsUser(rpc, { enabled: () => true, appId: () => null, publicOrigin: () => null,
    verifyStartRoom, budget: async () => {} });
  const resource = { kind: "app-bot" as const, slug: "acme", action: "start" as const };
  const same = await handle(owner, request({ requestId: id(73), roomId: canonical }), resource, "desktop");
  expect(await same.json()).toMatchObject({ state: "ready", roomId: canonical });
  expect(verifyStartRoom).not.toHaveBeenCalled();
  const different = await handle(owner, request({ requestId: id(74), roomId: candidate }), resource, "desktop");
  expect(await different.json()).toMatchObject({ state: "ready", roomId: canonical });
  expect(verifyStartRoom).toHaveBeenCalledOnce();
  expect(verifyStartRoom).toHaveBeenCalledWith(owner, canonical, "@app-acme:atumplatform.com");
  expect(rpc).toHaveBeenCalledTimes(2);
});
it("replaces a dead canonical room only after both point-in-time proofs", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const canonical = "!dead:atumplatform.com";
  const candidate = "!replacement:atumplatform.com";
  const rpc = vi.fn<Rpc>(async (_name, args) => args.p_room === null
    ? { state: "ready", roomId: canonical, botUserId: "@app-acme:atumplatform.com" }
    : { state: "ready", roomId: candidate, botUserId: "@app-acme:atumplatform.com" });
  const verifyStartRoom = vi.fn(async (_owner, roomId) => roomId === candidate);
  const handle = appBotsUser(rpc, { enabled: () => true, appId: () => null, publicOrigin: () => null,
    verifyStartRoom, budget: async () => {} });
  const response = await handle(owner, request({ requestId: id(75), roomId: candidate }),
    { kind: "app-bot", slug: "acme", action: "start" }, "ios");
  expect(await response.json()).toEqual({ state: "ready", roomId: candidate,
    botUserId: "@app-acme:atumplatform.com" });
  expect(verifyStartRoom.mock.calls.map(call => call[1])).toEqual([canonical, candidate]);
  expect(rpc.mock.calls.at(-1)).toEqual(["app_bot_start", {
    p_principal: owner.principal, p_slug: "acme", p_request: id(75), p_room: candidate,
    p_replace_room: canonical,
  }]);
});
it("answers 403 on the native route when Synapse room verification fails", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const calls: string[] = [];
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "matrix_resolve_principal") return owner;
    if (name === "app_bot_start" && args.p_room === null) {
      return { state: "create", botUserId: "@app-acme:atumplatform.com" };
    }
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas = {
    introspect: async () => ({ active: true, client_id: "native", token_type: "access_token",
      sub: owner.subject, scope: "openid", exp: Date.now() / 1000 + 60, nbf: Date.now() / 1000 - 1, iss: owner.issuer }),
    session: async () => null,
    userStatus: async () => "active" as const,
    agentUser: async () => ({ id: "unused", matrixUser: "@unused:atumplatform.com" }),
  } satisfies MasAuthority;
  const appBots = appBotsUser(rpc, { enabled: () => true, appId: () => null, publicOrigin: () => null,
    verifyStartRoom: async () => false, budget: async () => {} });
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: "native" }, mas, rpc,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    undefined, undefined, undefined, undefined, undefined, appBots);
  const response = await handle(new Request("https://api.atum.test/api/matrix/v1/apps/acme/bot/start", {
    method: "POST",
    headers: { authorization: "Bearer native-token", "content-type": "application/json" },
    body: JSON.stringify({ requestId: id(72), roomId: input.room_id }),
  }), { kind: "app-bot", slug: "acme", action: "start" });
  expect(response.status).toBe(403);
  expect(await response.json()).toEqual({ error: "matrix_403" });
  expect(calls).toEqual(["matrix_resolve_principal", "app_bot_start"]);
});
it("authorizes intake again at the MAS boundary and sends only the settled pairwise subject upstream", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const subject = `ps_${"a".repeat(43)}`;
  const rpc = vi.fn<Rpc>(async name => name === "app_bot_status"
    ? { profile: "atum.app-bot-status/1", bot: { state: "active" },
      consent: { state: "accepted", disclosure_version: 1, locale: "en" },
      link: { state: "linked", ready: true, available: true }, room_id: null }
    : name === "matrix_app_connection_state"
      ? { state: "linked", readiness: "ready", available: true, pairwise_subject: subject,
        installation_id: id(47), link_epoch: 1 }
      : null);
  const handle = appBotsUser(rpc, { enabled: () => true, appId: () => frozen.app_id,
    publicOrigin: () => "https://api.atumplatform.com", budget: async () => {} });
  const resource = { kind: "app-bot" as const, slug: "moon", action: "intake" as const };

  const read = await handle(owner, new Request("https://api.atum.test/apps/moon/bot/intake"), resource, "desktop");
  expect(read.status).toBe(200);
  expect(intake.read).toHaveBeenLastCalledWith("moon", subject, "en", []);

  const submitted = await handle(owner, new Request("https://api.atum.test/apps/moon/bot/intake", {
    method: "POST", headers: { "content-type": "application/json; charset=utf-8" }, body: JSON.stringify({ dob: "1990-01-01" }),
  }), resource, "desktop");
  expect(submitted.status).toBe(200);
  expect(intake.submit).toHaveBeenLastCalledWith("moon", subject, "en", { dob: "1990-01-01" }, []);
  expect(rpc.mock.calls.map(call => call[0])).toEqual([
    "app_bot_status", "matrix_app_connection_state", "app_bot_status", "matrix_app_connection_state",
  ]);
});
it("refuses intake before the provider when consent or the current Matrix link is not ready", async () => {
  const owner = {issuer: "https://mas.test/", subject: "private-mas", principal: id(40)};
  const rpc = vi.fn<Rpc>(async () => ({ profile: "atum.app-bot-status/1", bot: { state: "active" },
    consent: { state: "required", disclosure_version: 1, locale: null },
    link: { state: "linked", ready: true, available: true } }));
  const handle = appBotsUser(rpc, { enabled: () => true, appId: () => frozen.app_id,
    publicOrigin: () => "https://api.atumplatform.com", budget: async () => {} });
  await expect(handle(owner, new Request("https://api.atum.test/apps/moon/bot/intake"),
    { kind: "app-bot", slug: "moon", action: "intake" }, "desktop")).rejects.toMatchObject({ status: 403 });
  expect(intake.read).not.toHaveBeenCalled();

  rpc.mockImplementation(async name => name === "app_bot_status"
    ? { profile: "atum.app-bot-status/1", bot: { state: "active" },
      consent: { state: "accepted", disclosure_version: 1, locale: "en" },
      link: { state: "linked", ready: true, available: true }, room_id: null }
    : { state: "linked", readiness: "ready", available: true,
      pairwise_subject: `ps_${"b".repeat(43)}`, installation_id: id(47), link_epoch: 0 });
  await expect(handle(owner, new Request("https://api.atum.test/apps/moon/bot/intake"),
    { kind: "app-bot", slug: "moon", action: "intake" }, "desktop")).rejects.toMatchObject({ status: 403 });
  expect(intake.read).not.toHaveBeenCalled();
});
it("keeps provider failures private in groups and impossible profile codes unknown", () => {
  expect(botOutcome("no_balance", "group")).toMatchObject({ kind: "silent", code: "allowance_exhausted", unknown: false });
  expect(botOutcome("intake_required", "group")).toMatchObject({ kind: "silent", code: "outcome_unknown", unknown: true });
  expect(botOutcome("provider_timeout", "direct")).toMatchObject({ code: "outcome_unknown", unknown: true });
});
it("maps Skinexa guest receipt outcomes to the frozen honest actions", () => {
  const skinexa = legacyBotPolicy("skinexa");
  const moon = legacyBotPolicy("moon");
  expect(botOutcome("guest_limit_reached", "direct")).toMatchObject({ code: "guest_limit_reached", unknown: false });
  expect(botAction("guest_limit_reached", "skinexa", skinexa)).toEqual({ kind: "connect_account", app: "skinexa" });
  expect(botAction("quota_unavailable", "skinexa", skinexa)).toEqual({ kind: "retry_later" });
  expect(botAction("busy", "skinexa", skinexa)).toEqual({ kind: "wait" });
  expect(botAction("outcome_unknown", "skinexa", skinexa)).toEqual({ kind: "acknowledge_unknown" });
  expect(botAction("outcome_unknown", "moon", moon)).toBeNull();
});

async function fixture(providerBody: string, grant = frozen) {
  const received: unknown[] = [];
  const server = createServer(async (req, res) => {
    const chunks: Buffer[] = [];
    for await (const chunk of req) chunks.push(Buffer.from(chunk));
    received.push(JSON.parse(Buffer.concat(chunks).toString("utf8")));
    res.writeHead(200, { "content-type": "text/event-stream", "atum-protocol-version": "0" });
    res.end(providerBody);
  });
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  cleanups.push(() => new Promise(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); if (!address || typeof address === "string") throw Error("address");
  const rpc = vi.fn<Rpc>(async (name, args) => {
    if (name === "app_bot_host_bots") return { profile: "atum.app-bots-host/1", bots: [
      { slug: "moon", app_id: grant.app_id, bot_id: null, transport_mode: null },
    ] };
    if (name === "app_bot_turn_begin") return { turn_id: grant.turn_id, state: "dispatching", outcome: null, grant };
    if (name === "app_bot_turn_attempt_begin") return { attempt: 1 };
    if (name === "app_bot_turn_finish") return { outcome: args.p_outcome };
    return true;
  });
  const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
    rpc, enabled: () => true, publicOrigin: () => "https://api.atumplatform.com", conversationKey: () => new Uint8Array(32).fill(1),
    resolve: vi.fn(async () => ({ kind: "remote", baseUrl: new URL(`http://127.0.0.1:${address.port}`),
      token: "fixture-provider", appId: grant.app_id, appVersionId: grant.app_version_id,
      roomProfile: "atum.turn-room/1", registration: { ordinaryProfile: "atum.turn-memory/1" } })) as any,
  });
  return { received, rpc, handle };
}
const frame = (event: string, data: unknown) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
it("runs the real HTTP provider transport from the frozen grant and records hashes before emitting reply", async () => {
  const { handle, rpc, received } = await fixture(frame("message.complete", { message_id: frozen.turn_id, text: "Canonical answer 🙂" }));
  const response = await handle(request(input), ["bots", "moon", "turns"]);
  const stream = await response.text();
  expect(response.status).toBe(200);
  expect(stream).toContain("event: accepted");
  expect(stream).toContain("event: reply");
  expect(received).toEqual([botEnvelope(frozen, input)]);
  const outbound = JSON.stringify(received);
  for (const secret of [input.room_id, input.event_id, sender, input.sender_device, headers.authorization]) expect(outbound).not.toContain(secret);
  expect(rpc.mock.calls.find(call => call[0] === "app_bot_turn_finish")?.[1]).toMatchObject({ p_outcome: "reply",
    p_reply_sha256: sha256("Canonical answer 🙂"), p_part_sha256s: [sha256("Canonical answer 🙂")] });
});
it("a malformed/duplicate terminal stream reconciles without a reply or another provider attempt", async () => {
  const text = frame("message.complete", { message_id: frozen.turn_id, text: "one" }) + frame("message.complete", { message_id: frozen.turn_id, text: "two" });
  const { handle, rpc, received } = await fixture(text);
  const stream = await (await handle(request(input), ["bots", "moon", "turns"])).text();
  expect(stream).toContain('"code":"outcome_unknown"'); expect(stream).not.toContain("event: reply");
  expect(received).toHaveLength(1);
  expect(rpc.mock.calls.find(call => call[0] === "app_bot_turn_attempt_finish")?.[1]).toMatchObject({ p_outcome: "unknown" });
});
it("never forwards MAS custody through host catalog and filters unpublished device keys", () => {
  const result = hostBotCatalog({ profile: "atum.app-bots-host/1", bots: [{ slug: "moon", avatar: { url: "/specialists/moon-bot.png", sha256: "a".repeat(64) },
    guest_enabled: true, direct_profile: "atum.turn-memory/2",
    transport_mode: "bot_api", bot_id: frozen.app_id,
    issuer: "PRIVATE_ISSUER", mas_user: "PRIVATE_USER", session_id: "PRIVATE_SESSION", session_operation_id: "PRIVATE_OPERATION",
    devices: [{ published_at: null }, { generation: 1, device_id: "D1", ed25519: "e", curve25519: "c", published_at: "2026-10-05T00:00:00Z", retired_at: null }] }] }, "https://api.atumplatform.com");
  expect(JSON.stringify(result)).not.toMatch(/PRIVATE_|session_id|mas_user/);
  expect(result.bots[0].devices).toHaveLength(1);
  expect(result.bots[0]).toMatchObject({ guest_enabled: true, direct_profile: "atum.turn-memory/2",
    transport_mode: "bot_api", bot_id: frozen.app_id });
  expect(result.bots[0].devices[0].published_at).toBe(1791158400000);
});

function botApiBridgeFixture(catalogSlug = "moon", options: { panelContextSurface?: PanelContextSurfaceResolver; transportMode?: string; appId?: string } = {}) {
  const bytes = Uint8Array.from([0xff, 0xd8, 0xff, 0xd9]);
  const digest = createHash("sha256").update(bytes).digest("hex");
  const objects = new Map<string, { bytes: Uint8Array; contentType: "image/jpeg" | "image/png" | "image/webp" }>();
  objects.set("bot-api-objects/outbound.jpg", { bytes, contentType: "image/jpeg" });
  const leaseBase = { outbound_id: id(301), app_id: frozen.app_id, bot_id: frozen.app_id,
    chat_id: 101, admitted_room_ref: "!room:atumplatform.com", matrix_transaction_id: "atum-bot-0123456789abcdef",
    device_generation: 1, lease_owner: "host-owner", lease_fence: 1,
    lease_expires_at: "2026-10-26T14:00:30.000Z" };
  const rpc = vi.fn<Rpc>(async (name, args) => {
    if (name === "app_bot_host_bots") return { profile: "atum.app-bots-host/1", bots: [{
      slug: catalogSlug, app_id: options.appId ?? frozen.app_id, bot_id: options.appId ?? frozen.app_id, transport_mode: options.transportMode ?? "bot_api",
    }] };
    if (name === "bot_api_ingress_admit") return {
      admission_id: id(302), app_id: frozen.app_id, bot_id: frozen.app_id, mode: "bot_api", duplicate: false,
      update: { update_id: 7, message: { message_id: 1, date: 1792994400,
        chat: { id: 101, type: "private", first_name: "Ada" },
        from: { id: 101, is_bot: false, first_name: "Ada" },
        photo: [{ file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef",
          width: 1, height: 1, file_size: 4 }] } },
    };
    if (name === "bot_api_webhook_claim") return [{ delivery_id: id(303), app_id: frozen.app_id,
      bot_id: frozen.app_id, chat_id: 101, update_id: 7, config_epoch: 2, lease_owner: "host-owner",
      lease_fence: 1, lease_expires_at: "2026-10-26T14:00:30.000Z", attempt: 1,
      endpoint: "https://moon.example/hook", allowed_hosts: ["moon.example"], secret_token: "secret",
      exact_body: "{\"update_id\":7}", exact_body_sha256: "a".repeat(64) }];
    if (name === "bot_api_webhook_complete") return { state: "accepted", update_id: 7 };
    if (name === "bot_api_outbound_claim") return [
      { ...leaseBase, method: "sendMessage", request: { text: "Hello", rendered: {
        body: "Hello", formattedBody: "<strong>Hello</strong>" } }, message: { message_id: 10,
        date: 1792994401, chat: { id: 101, type: "private", first_name: "Ada" },
        from: { id: 202, is_bot: true, first_name: "Moon" }, text: "Hello" } },
      { ...leaseBase, outbound_id: id(304), matrix_transaction_id: "atum-bot-fedcba9876543210",
        method: "sendPhoto", request: { caption: "Receipt", rendered_caption: {
          body: "Receipt", formattedBody: "<em>Receipt</em>" }, photo_sizes: [{
          object_ref: "bot-api-objects/outbound.jpg", sha256: digest, mime: "image/jpeg",
          width: 1, height: 1, size: 4 }] }, message: { message_id: 11, date: 1792994402,
          chat: { id: 101, type: "private", first_name: "Ada" },
          from: { id: 202, is_bot: true, first_name: "Moon" }, photo: [{
            file_id: "file_abcdefghijklmnop", file_unique_id: "fu_abcdefghijklmnop", width: 1,
            height: 1, file_size: 4 }], caption: "Receipt" } },
    ];
    if (name === "bot_api_outbound_publish") return { state: args.p_outcome,
      ...(args.p_outcome === "confirmed" ? { message_id: 10 } : {}) };
    throw new Error(`unexpected ${name} ${JSON.stringify(args)}`);
  });
  const botApiObjects = {
    upload: vi.fn(async (path: string, value: Uint8Array, contentType: "image/jpeg" | "image/png" | "image/webp") => {
      objects.set(path, { bytes: value, contentType });
    }),
    delete: vi.fn(async (path: string) => { objects.delete(path); }),
    download: vi.fn(async (path: string) => {
      const value = objects.get(path); if (!value) throw new BotApiHttpError(404, "Not Found");
      return { ...value, fileName: path.split("/").at(-1) ?? "photo" };
    }),
    signUrl: vi.fn(async (path: string, expiresIn: number) =>
      `https://storage.example.test/${path}?expires=${expiresIn}&token=signed`),
    signUploadUrl: vi.fn(async (path: string) =>
      `https://storage.example.test/upload/${path}?token=signed`),
  };
  const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
    rpc, enabled: () => true, publicOrigin: () => "https://api.atumplatform.com",
    conversationKey: () => null, botApiObjects, now: () => 1792994400000,
    ...(options.panelContextSurface ? { panelContextSurface: options.panelContextSurface } : {}),
  });
  const bridge = (path: string[], body: unknown, includeAuth = true, extraHeaders: Record<string, string> = {}) => handle(new Request(
    `https://api.atumplatform.com/api/matrix/v1/app-bots/host/${path.join("/")}`,
    { method: "POST", headers: { "content-type": "application/json",
      ...(includeAuth ? { authorization: `Bearer ${"a".repeat(43)}`, "x-atum-bot-host": id(2) } : {}), ...extraHeaders },
    body: JSON.stringify(body) }), path);
  return { bridge, bytes, digest, handle, rpc, botApiObjects };
}

function ingressBridgeBody(f: ReturnType<typeof botApiBridgeFixture>, objectRef: string) {
  return {
    room_ref: "!room:atumplatform.com", event_ref: "$photo", source_kind: "message",
    admitted_room_ref: "!room:atumplatform.com", draft: { sender_principal_ref: id(310),
      display_name: "Ada", timestamp: 1792994400, kind: "photo", caption: "Receipt" },
    photo: [{ object_ref: objectRef, mime: "image/jpeg",
      width: 1, height: 1, size: 4, sha256: f.digest }],
  };
}

async function uploadIngressPhoto(f: ReturnType<typeof botApiBridgeFixture>) {
  const response = await f.bridge(["bots", "moon", "bot-api", "ingress", "photo-upload"], {
    mime: "image/jpeg", size: f.bytes.byteLength, sha256: f.digest,
  });
  expect(response.status).toBe(200);
  const upload = await response.json() as { upload_url: string; object_ref: string; expires_at: string };
  await f.botApiObjects.upload(upload.object_ref, f.bytes, "image/jpeg");
  f.botApiObjects.upload.mockClear();
  return upload;
}

it("routes all six Bot API host operations with direct ingress upload and signed outbound media", async () => {
  const f = botApiBridgeFixture();
  const upload = await uploadIngressPhoto(f);
  expect(upload).toMatchObject({
    upload_url: expect.stringMatching(/^https:\/\/storage\.example\.test\/upload\/bot-api-ingress\//u),
    object_ref: expect.stringMatching(new RegExp(`^bot-api-ingress/${frozen.app_id}/1792995000_`, "u")),
    expires_at: "2026-10-26T06:10:00.000Z",
  });
  expect(f.botApiObjects.signUploadUrl).toHaveBeenCalledWith(upload.object_ref);
  const ingress = await f.bridge(["bots", "moon", "bot-api", "ingress", "admit"],
    ingressBridgeBody(f, upload.object_ref));
  expect(await ingress.json()).toEqual({ duplicate: false, update_id: 7 });
  expect(f.botApiObjects.upload).not.toHaveBeenCalled();
  expect(f.botApiObjects.download).toHaveBeenCalledWith(upload.object_ref);
  expect(f.rpc.mock.calls.find(call => call[0] === "bot_api_ingress_admit")?.[1]).toMatchObject({
    p_app: frozen.app_id, p_draft: { display_name: "Ada", photo: [{ object_ref: upload.object_ref,
      sha256: f.digest }] },
  });

  const webhookClaim = await f.bridge(["bots", "moon", "bot-api", "webhook", "claim"],
    { owner: "host-owner", limit: 8 });
  expect((await webhookClaim.json())[0]).toMatchObject({ endpoint: "https://moon.example/hook",
    allowed_hosts: ["moon.example"], exact_body: "{\"update_id\":7}" });
  const webhookComplete = await f.bridge(["bots", "moon", "bot-api", "webhook", "complete"], {
    delivery_id: id(303), lease_owner: "host-owner", lease_fence: 1, config_epoch: 2,
    outcome: "accepted", http_status: 204,
  });
  expect(await webhookComplete.json()).toEqual({ state: "accepted", update_id: 7 });

  const outboundClaim = await f.bridge(["bots", "moon", "bot-api", "outbound", "claim"],
    { owner: "host-owner", limit: 2 });
  const outbound = await outboundClaim.json();
  expect(outbound[0].request).toMatchObject({ body: "Hello", formatted_body: "<strong>Hello</strong>" });
  expect(outbound[1].request).toMatchObject({ body: "Receipt", formatted_body: "<em>Receipt</em>",
    photo: { url: "https://storage.example.test/bot-api-objects/outbound.jpg?expires=600&token=signed",
      mime_type: "image/jpeg", file_ref: "mref_abcdefghijklmnop", width: 1, height: 1,
      sha256: f.digest, size: 4 } });
  expect(outbound[1].request.photo).not.toHaveProperty("bytes_base64");
  const outboundComplete = await f.bridge(["bots", "moon", "bot-api", "outbound", "complete"], {
    bot_id: frozen.app_id, outbound_id: id(301), lease_owner: "host-owner", lease_fence: 1,
    outcome: "confirmed", matrix_event_ref: "$published",
  });
  expect(await outboundComplete.json()).toEqual({ state: "confirmed", message_id: 10 });
  expect(f.rpc.mock.calls.filter(call => call[0] === "app_bot_host_bots")).toHaveLength(1);
});

it("passes a confirmed typing completion without an event ref through to SQL as null", async () => {
  // sendChatAction has no Matrix timeline event; 0626 makes SQL accept confirmed+null for it.
  const f = botApiBridgeFixture();
  const response = await f.bridge(["bots", "moon", "bot-api", "outbound", "complete"], {
    bot_id: frozen.app_id, outbound_id: id(305), lease_owner: "host-owner", lease_fence: 1,
    outcome: "confirmed",
  });
  expect(response.status).toBe(200);
  expect(f.rpc.mock.calls).toContainEqual(["bot_api_outbound_publish", expect.objectContaining({
    p_outbound: id(305), p_outcome: "confirmed", p_matrix_event_ref: null,
  })]);
});

it("passes the 0628 seen refs of an admitted user message through the webhook claim", async () => {
  const f = botApiBridgeFixture();
  const base = f.rpc.getMockImplementation()!;
  f.rpc.mockImplementation(async (name, args) => {
    const value = await base(name, args);
    return name === "bot_api_webhook_claim"
      ? [{ ...(value as Record<string, unknown>[])[0], read_room_ref: "!room:atumplatform.com", read_event_ref: "$asked" }]
      : value;
  });
  const response = await f.bridge(["bots", "moon", "bot-api", "webhook", "claim"], { owner: "host-owner", limit: 8 });
  expect(response.status).toBe(200);
  expect((await response.json())[0]).toMatchObject({ read_room_ref: "!room:atumplatform.com", read_event_ref: "$asked" });
});

it("bridges a chips wake signal lease unchanged and confirms it without an event ref", async () => {
  // 0628: the chips revision trigger enqueues `chatChipsSignal`; it has no message and no event ref.
  const f = botApiBridgeFixture();
  const base = f.rpc.getMockImplementation()!;
  f.rpc.mockImplementation(async (name, args) => name === "bot_api_outbound_claim"
    ? [{ outbound_id: id(306), app_id: frozen.app_id, bot_id: frozen.app_id, chat_id: 101,
      admitted_room_ref: "!room:atumplatform.com", method: "chatChipsSignal", request: { revision: 4 },
      matrix_transaction_id: "atum-bot-0123456789abcdef", device_generation: 1, lease_owner: "host-owner",
      lease_fence: 1, lease_expires_at: "2026-10-26T14:00:30.000Z" }]
    : base(name, args));
  const claim = await f.bridge(["bots", "moon", "bot-api", "outbound", "claim"], { owner: "host-owner", limit: 2 });
  expect(claim.status).toBe(200);
  const leases = await claim.json();
  expect(leases).toHaveLength(1);
  expect(leases[0]).toMatchObject({ method: "chatChipsSignal", request: { revision: 4 } });
  expect(leases[0]).not.toHaveProperty("message");
  const complete = await f.bridge(["bots", "moon", "bot-api", "outbound", "complete"], {
    bot_id: frozen.app_id, outbound_id: id(306), lease_owner: "host-owner", lease_fence: 1, outcome: "confirmed",
  });
  expect(complete.status).toBe(200);
  expect(f.rpc.mock.calls).toContainEqual(["bot_api_outbound_publish", expect.objectContaining({
    p_outbound: id(306), p_outcome: "confirmed", p_matrix_event_ref: null,
  })]);
});

it.each(["missing", "sha mismatch"])("fails a deterministically unhydratable outbound photo immediately: %s", async (failure) => {
  const f = botApiBridgeFixture();
  if (failure === "missing") {
    f.botApiObjects.download.mockRejectedValueOnce(new BotApiHttpError(404, "Not Found"));
  } else {
    f.botApiObjects.download.mockResolvedValueOnce({ bytes: Uint8Array.from([0xff, 0xd8, 0xff, 0x00]),
      contentType: "image/jpeg", fileName: "outbound.jpg" });
  }
  const response = await f.bridge(["bots", "moon", "bot-api", "outbound", "claim"],
    { owner: "host-owner", limit: 2 });
  expect(response.status).toBe(200);
  expect(await response.json()).toHaveLength(1);
  expect(f.rpc.mock.calls).toContainEqual(["bot_api_outbound_publish", expect.objectContaining({
    p_outbound: id(304), p_outcome: "failed", p_matrix_event_ref: null,
  })]);
});

it("keeps an outbound photo leased when signed-URL creation fails transiently", async () => {
  const f = botApiBridgeFixture();
  f.botApiObjects.signUrl.mockRejectedValueOnce(new Error("storage_unavailable"));
  const response = await f.bridge(["bots", "moon", "bot-api", "outbound", "claim"],
    { owner: "host-owner", limit: 2 });
  expect(response.status).toBe(503);
  expect(f.rpc.mock.calls.find(call => call[0] === "bot_api_outbound_publish")).toBeUndefined();
});

it("deletes a directly uploaded ingress object only after a definitive SQL rejection", async () => {
  const rejected = botApiBridgeFixture();
  const rejectedUpload = await uploadIngressPhoto(rejected);
  const rejectedRpc = rejected.rpc.getMockImplementation()!;
  rejected.rpc.mockImplementation(async (name, args) => {
    if (name === "bot_api_ingress_admit") throw new AppBotError(400, "invalid_request");
    return rejectedRpc(name, args);
  });
  const refused = await rejected.bridge(["bots", "moon", "bot-api", "ingress", "admit"],
    ingressBridgeBody(rejected, rejectedUpload.object_ref));
  expect(refused.status).toBe(400);
  expect(rejected.botApiObjects.delete).toHaveBeenCalledOnce();

  const ambiguous = botApiBridgeFixture();
  const ambiguousUpload = await uploadIngressPhoto(ambiguous);
  const ambiguousRpc = ambiguous.rpc.getMockImplementation()!;
  ambiguous.rpc.mockImplementation(async (name, args) => {
    if (name === "bot_api_ingress_admit") throw new Error("transport_lost");
    return ambiguousRpc(name, args);
  });
  const unavailable = await ambiguous.bridge(["bots", "moon", "bot-api", "ingress", "admit"],
    ingressBridgeBody(ambiguous, ambiguousUpload.object_ref));
  expect(unavailable.status).toBe(503);
  expect(ambiguous.botApiObjects.delete).not.toHaveBeenCalled();
});

it("rejects ingress bodies above 64 KiB with an explicit 413", async () => {
  const f = botApiBridgeFixture();
  const response = await f.bridge(["bots", "moon", "bot-api", "ingress", "admit"], {}, true,
    { "content-length": String(64 * 1024 + 1) });
  expect(response.status).toBe(413);
  expect(await response.json()).toEqual({ error: "request_too_large" });
  expect(f.botApiObjects.upload).not.toHaveBeenCalled();
});

it("refuses inline or expired ingress photos before SQL admission", async () => {
  const f = botApiBridgeFixture();
  const upload = await uploadIngressPhoto(f);
  const inline = ingressBridgeBody(f, upload.object_ref);
  Object.assign(inline.photo[0]!, { bytes_base64: Buffer.from(f.bytes).toString("base64") });
  expect((await f.bridge(["bots", "moon", "bot-api", "ingress", "admit"], inline)).status).toBe(400);

  const expiredRef = `bot-api-ingress/${frozen.app_id}/1792994399_4_${f.digest}_${"x".repeat(32)}.jpg`;
  await f.botApiObjects.upload(expiredRef, f.bytes, "image/jpeg");
  const expired = await f.bridge(["bots", "moon", "bot-api", "ingress", "admit"],
    ingressBridgeBody(f, expiredRef));
  expect(expired.status).toBe(400);
  expect(f.rpc.mock.calls.find(call => call[0] === "bot_api_ingress_admit")).toBeUndefined();
  expect(f.botApiObjects.delete).toHaveBeenCalledWith(expiredRef);
});

it.each(["missing", "sha mismatch"])("refuses a direct ingress object that fails verification: %s", async (failure) => {
  const f = botApiBridgeFixture();
  const upload = await uploadIngressPhoto(f);
  if (failure === "missing") {
    f.botApiObjects.download.mockRejectedValueOnce(new BotApiHttpError(404, "Not Found"));
  } else {
    f.botApiObjects.download.mockResolvedValueOnce({ bytes: Uint8Array.from([0xff, 0xd8, 0xff, 0x00]),
      contentType: "image/jpeg", fileName: "ingress.jpg" });
  }
  const response = await f.bridge(["bots", "moon", "bot-api", "ingress", "admit"],
    ingressBridgeBody(f, upload.object_ref));
  expect(response.status).toBe(400);
  expect(f.rpc.mock.calls.find(call => call[0] === "bot_api_ingress_admit")).toBeUndefined();
  expect(f.botApiObjects.delete).toHaveBeenCalledWith(upload.object_ref);
});

it("rejects a cross-app ingress object without reading or deleting it", async () => {
  const f = botApiBridgeFixture();
  const foreignRef = `bot-api-ingress/${id(999)}/1792995000_4_${f.digest}_${"x".repeat(32)}.jpg`;
  const response = await f.bridge(["bots", "moon", "bot-api", "ingress", "admit"],
    ingressBridgeBody(f, foreignRef));
  expect(response.status).toBe(400);
  expect(f.botApiObjects.download).not.toHaveBeenCalled();
  expect(f.botApiObjects.delete).not.toHaveBeenCalled();
});

it("authenticates the host and derives Bot API ownership only from the catalog slug", async () => {
  const unauthenticated = botApiBridgeFixture();
  expect((await unauthenticated.bridge(["bots", "moon", "bot-api", "webhook", "claim"],
    { owner: "host-owner", limit: 1 }, false)).status).toBe(401);
  expect(unauthenticated.rpc).not.toHaveBeenCalled();

  const wrongSlug = botApiBridgeFixture("andy");
  expect((await wrongSlug.bridge(["bots", "moon", "bot-api", "webhook", "claim"],
    { owner: "host-owner", limit: 1 })).status).toBe(404);
  expect(wrongSlug.rpc.mock.calls.map(call => call[0])).toEqual(["app_bot_host_bots"]);

  const spoof = botApiBridgeFixture();
  expect((await spoof.bridge(["bots", "moon", "bot-api", "webhook", "claim"],
    { owner: "host-owner", limit: 1, app_id: id(999) })).status).toBe(400);
  expect(spoof.rpc.mock.calls.map(call => call[0])).toEqual(["app_bot_host_bots"]);
});

const PANEL_ADMIT = ["bots", "moon", "bot-api", "ingress", "admit"];
const moonSurface = () => panelContextSurface({ appId: frozen.app_id, appVersionId: id(3), panelRouteIds: ["library", "readings"],
  routes: [{ id: "chat", path: "/chat", placements: ["menu"] }, { id: "library", path: "/thu-vien", placements: ["menu"] },
    { id: "readings", path: "/readings", placements: ["menu"] }], excludedRouteIds: [], launchPath: "/atum/launch" });
const panelContext = { surface: "panel", route_id: "library", path: "/thu-vien" };
const textAdmit = (draft: Record<string, unknown> = {}, body: Record<string, unknown> = {}) => ({
  room_ref: "!room:atumplatform.com", event_ref: "$text", source_kind: "message", admitted_room_ref: "!room:atumplatform.com",
  draft: { sender_principal_ref: id(310), display_name: "Ada", timestamp: 1792994400, kind: "text", text: "Hello", ...draft }, ...body });
const admittedDraft = (f: ReturnType<typeof botApiBridgeFixture>) =>
  f.rpc.mock.calls.find(call => call[0] === "bot_api_ingress_admit")?.[1].p_draft as Record<string, unknown> | undefined;
function panelContextFixture(resolver: () => Promise<PanelContextSurface | null> = async () => moonSurface(), grant = frozen.app_id) {
  vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", grant);
  const lookup = vi.fn<PanelContextSurfaceResolver>(resolver);
  return { f: botApiBridgeFixture("moon", { panelContextSurface: lookup }), lookup };
}

it("announces panel-context parser support on the host catalog, whoever is granted", async () => {
  vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", "");
  const f = botApiBridgeFixture();
  f.rpc.mockResolvedValueOnce({ profile: "atum.app-bots-host/1", bots: [{ slug: "moon", app_id: frozen.app_id, bot_id: frozen.app_id,
    avatar: { url: "/specialists/moon-bot.png", sha256: "a".repeat(64) }, transport_mode: "bot_api", devices: [] }] });
  const response = await f.handle(new Request("https://api.atumplatform.com/api/matrix/v1/app-bots/host/bots",
    { headers: { authorization: headers.authorization, "x-atum-bot-host": id(2) } }), ["bots"]);
  expect(response.status).toBe(200);
  expect(response.headers.get("Atum-Panel-Context-Profile")).toBe("atum.panel-context/1");
  expect(JSON.stringify(await response.json())).not.toContain("panel_context");
});

it("passes a granted text and photo context to SQL after checking the registered pages", async () => {
  const { f, lookup } = panelContextFixture();
  expect((await f.bridge(PANEL_ADMIT, textAdmit({ panel_context: panelContext }))).status).toBe(200);
  expect(admittedDraft(f)).toEqual({ ...textAdmit().draft, panel_context: panelContext });
  expect(lookup.mock.calls).toEqual([["moon", frozen.app_id]]);

  const photo = panelContextFixture().f;
  const upload = await uploadIngressPhoto(photo);
  const body = ingressBridgeBody(photo, upload.object_ref);
  expect((await photo.bridge(PANEL_ADMIT, { ...body, draft: { ...body.draft, panel_context: panelContext } })).status).toBe(200);
  expect(admittedDraft(photo)).toMatchObject({ kind: "photo", panel_context: panelContext, photo: [{ object_ref: upload.object_ref }] });
});

it("turns the frozen host request into the frozen SQL draft", async () => {
  const pack = (name: string) => JSON.parse(readFileSync(`../../spec/bot-api/v1.7/fixtures/${name}.json`, "utf8"));
  const andy = "00000000-0000-4000-8000-000000000003";
  vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", andy);
  const f = botApiBridgeFixture("andy", { appId: andy, panelContextSurface: async () => panelContextSurface({ appId: andy, appVersionId: id(3),
    routes: [{ id: "chat", path: "/chat", placements: ["menu"] }, { id: "reports", path: "/bao-cao", placements: ["menu"] }],
    panelRouteIds: ["reports"], excludedRouteIds: [], launchPath: null }) });
  await f.bridge(["bots", "andy", "bot-api", "ingress", "admit"], pack("host.admit"));
  expect(admittedDraft(f)).toEqual(pack("sql.draft"));
});

it.each<[string, Record<string, unknown>, Record<string, unknown>, string, number]>([
  ["ungranted", { panel_context: panelContext }, {}, "", 0],
  ["granted elsewhere", { panel_context: panelContext }, {}, "00000000-0000-4000-8000-000000000003", 0],
  ["malformed", { panel_context: { ...panelContext, app_id: "x" } }, {}, frozen.app_id, 0],
  ["not an object", { panel_context: "library" }, {}, frozen.app_id, 0],
  ["null", { panel_context: null }, {}, frozen.app_id, 0],
  ["for an unregistered page", { panel_context: { surface: "panel", route_id: "billing" } }, {}, frozen.app_id, 1],
  ["for an unreviewed detail", { panel_context: { ...panelContext, path: "/thu-vien/secret" } }, {}, frozen.app_id, 1],
])("admits the message without a context that is %s", async (_name, draft, body, grant, lookups) => {
  const { f, lookup } = panelContextFixture(undefined, grant);
  expect((await f.bridge(PANEL_ADMIT, textAdmit(draft, body))).status).toBe(200);
  expect(admittedDraft(f)).toEqual(textAdmit().draft);
  expect(lookup).toHaveBeenCalledTimes(lookups);
});

it("drops the context from a start and an unmatched room, and never looks up an absent one", async () => {
  const start = panelContextFixture();
  const { text: _text, ...startDraft } = textAdmit({ kind: "start" }).draft as Record<string, unknown>;
  await start.f.bridge(PANEL_ADMIT, { ...textAdmit(), draft: { ...startDraft, panel_context: panelContext } });
  expect(admittedDraft(start.f) ?? {}).not.toHaveProperty("panel_context");
  for (const text of ["/start", " /START join", "/start@moon payload"]) {
    const typed = panelContextFixture();
    expect((await typed.f.bridge(PANEL_ADMIT, textAdmit({ text, panel_context: panelContext }))).status).toBe(200);
    expect(admittedDraft(typed.f)).toEqual(textAdmit({ text }).draft);
    expect(typed.lookup).not.toHaveBeenCalled();
  }
  const room = panelContextFixture();
  await room.f.bridge(PANEL_ADMIT, textAdmit({ panel_context: panelContext }, { admitted_room_ref: "!other:atumplatform.com" }));
  expect(admittedDraft(room.f) ?? {}).not.toHaveProperty("panel_context");
  const absent = panelContextFixture();
  expect((await absent.f.bridge(PANEL_ADMIT, textAdmit())).status).toBe(200);
  for (const { lookup } of [start, room, absent]) expect(lookup).not.toHaveBeenCalled();
});

it("admits the message when the page lookup throws or never answers", async () => {
  const failed = panelContextFixture(async () => { throw new Error("database down"); });
  expect((await failed.f.bridge(PANEL_ADMIT, textAdmit({ panel_context: panelContext }))).status).toBe(200);
  expect(admittedDraft(failed.f)).toEqual(textAdmit().draft);
  const hung = panelContextFixture(() => new Promise(() => {}));
  const started = Date.now();
  expect((await hung.f.bridge(PANEL_ADMIT, textAdmit({ panel_context: panelContext }))).status).toBe(200);
  expect(Date.now() - started).toBeLessThan(4_000);
  expect(admittedDraft(hung.f)).toEqual(textAdmit().draft);
});

it("still refuses every other unknown or invalid ingress field", async () => {
  for (const body of [textAdmit({ panel_context: panelContext, app_id: "x" }), textAdmit({ panel_context: panelContext }, { panel_context: panelContext }),
    textAdmit({ panel_context: panelContext, text: 7 })]) {
    const { f, lookup } = panelContextFixture();
    expect((await f.bridge(PANEL_ADMIT, body)).status).toBe(400);
    expect(admittedDraft(f)).toBeUndefined(); expect(lookup).not.toHaveBeenCalled();
  }
});

it("never lets a legacy bot carry a context", async () => {
  vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", frozen.app_id);
  const lookup = vi.fn<PanelContextSurfaceResolver>(async () => moonSurface());
  const f = botApiBridgeFixture("moon", { transportMode: "legacy_turn", panelContextSurface: lookup });
  await f.bridge(PANEL_ADMIT, textAdmit({ panel_context: panelContext }));
  expect(lookup).not.toHaveBeenCalled();
  expect(admittedDraft(f) ?? {}).not.toHaveProperty("panel_context");
});

function sessionFixture(options: { state?: string; status?: string; listFails?: boolean; providerFails?: boolean;
  finishFails?: boolean; leaseExpires?: number; recorded?: string | null; sessions?: Array<{ id: string; humanName: string; scope: string }> } = {}) {
  const calls: string[] = [];
  let binding = { issuer: "https://mas.test/", mas_user: "MasBot", user_id: "@app-moon:atumplatform.com",
    device_id: "ATUM_APP_BOT_MOON_1", device_generation: 1, session_state: options.state ?? "live",
    session_id: options.recorded ?? null, session_operation_id: id(20), session_begun_at: new Date().toISOString(),
    lease_expires_at: options.leaseExpires ?? Date.now() + 90000 };
  const rpc = vi.fn<Rpc>(async (name, args) => {
    calls.push(name);
    if (name === "app_bot_session_binding") return { ...binding };
    if (name === "app_bot_session_begin") {
      binding.session_operation_id = id(21);
      return { ...binding, operation_id: id(21) };
    }
    if (name === "app_bot_session_reconcile") {
      if (args.p_absent !== true) throw Error("list_did_not_prove_absence");
      binding = { ...binding, session_state: "none", session_id: null }; return true;
    }
    if (name === "app_bot_session_finish" && options.finishFails) throw Error("lost_finish");
    return true;
  });
  const mas = { userStatus: vi.fn(async () => { calls.push("mas.status"); return options.status ?? "active"; }),
    personalSessions: vi.fn(async () => { calls.push("mas.list"); if (options.listFails) throw Error("lost_list"); return options.sessions ?? []; }),
    session: vi.fn(async (operation: string, value: any) => {
      calls.push(`mas.${operation}:${value.sessionId ?? "new"}`);
      if (operation === "revoke") return null;
      if (options.providerFails) throw Error("lost_create");
      return { data: { id: "SessionNew", attributes: { access_token: "fixture-bot-token", expires_at: new Date(Date.now() + 3600000).toISOString() } } };
    }),
  } as unknown as MasAuthority;
  const handle = appBotsHost({ issuer: binding.issuer }, mas, { rpc, enabled: () => true,
    publicOrigin: () => "https://api.atumplatform.com", conversationKey: () => null });
  const run = () => handle(request({ instance: input.instance, operation: "create", device_generation: 1 }), ["bots", "moon", "session"]);
  return { calls, rpc, mas, run };
}
it("checks MAS status before consuming a create fence", async () => {
  const blocked = sessionFixture({ status: "locked" });
  expect((await blocked.run()).status).toBe(403);
  expect(blocked.calls).toEqual(["app_bot_session_binding", "mas.status"]);
  const ready = sessionFixture();
  const response = await ready.run();
  expect(response.status).toBe(200);
  expect(ready.calls.slice(0, 5)).toEqual(["app_bot_session_binding", "mas.status", "app_bot_session_begin", "app_bot_session_binding", "mas.create:new"]);
});
it("does not mint or revoke a MAS session when the writer lease cannot cover the bounded mutation", async () => {
  const expiring = sessionFixture({ leaseExpires: Date.now() + 5000 });
  expect((await expiring.run()).status).toBe(503);
  expect(expiring.calls).not.toContain("mas.create:new");
  const reconciling = sessionFixture({ state: "reconciling", leaseExpires: Date.now() + 5000,
    sessions: [{ id: "Unknown", humanName: `Atum app bot moon g1 op ${id(20)}`, scope: "" }] });
  expect((await reconciling.run()).status).toBe(503);
  expect(reconciling.calls).not.toContain("mas.revoke:Unknown");
});
it("reconciles an unknown create by operation/device scope and refuses a lost list", async () => {
  const ready = sessionFixture({ state: "reconciling", recorded: "Current", sessions: [
    { id: "Unknown", humanName: `Atum app bot moon g1 op ${id(20)}`, scope: "urn:matrix:org.matrix.msc2967.client:device:ATUM_APP_BOT_MOON_1" },
    { id: "Current", humanName: "recorded", scope: "urn:matrix:org.matrix.msc2967.client:device:ATUM_APP_BOT_MOON_1" },
  ] });
  expect((await ready.run()).status).toBe(200);
  expect(ready.calls.indexOf("mas.revoke:Unknown")).toBeLessThan(ready.calls.indexOf("app_bot_session_reconcile"));
  expect(ready.calls).not.toContain("mas.revoke:Current");
  const lost = sessionFixture({ state: "reconciling", listFails: true });
  expect((await lost.run()).status).toBe(503);
  expect(lost.calls).not.toContain("app_bot_session_begin");
  expect(lost.calls).not.toContain("mas.create:new");
});
it("revokes a recorded response lost to the host before minting another session, and abandons unknown creation", async () => {
  const recorded = sessionFixture({ recorded: "LostResponse" });
  expect((await recorded.run()).status).toBe(200);
  expect(recorded.calls.indexOf("app_bot_session_begin")).toBeLessThan(recorded.calls.indexOf("mas.revoke:LostResponse"));
  expect(recorded.calls.indexOf("mas.revoke:LostResponse")).toBeLessThan(recorded.calls.indexOf("mas.create:LostResponse"));
  const unknown = sessionFixture({ providerFails: true });
  expect((await unknown.run()).status).toBe(503);
  expect(unknown.calls).toContain("app_bot_session_abandon");
  expect(unknown.calls).not.toContain("app_bot_session_reconcile");
  expect(unknown.calls.filter(call => call.startsWith("mas.create"))).toHaveLength(1);
  const lostFinish = sessionFixture({ finishFails: true });
  expect((await lostFinish.run()).status).toBe(503);
  expect(lostFinish.calls).toContain("mas.revoke:SessionNew");
  expect(lostFinish.calls).toContain("app_bot_session_reconcile");
});

it("revokes consent for desktop, iOS domain and iOS combined clients, returning the client-decoded status and enforcing 401/400 refusals", async () => {
  const owner = { issuer: "https://mas.test/", subject: "private-mas", principal: id(40) };
  const iosCombined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  const publishedBotRow = {
    v: 1,
    user_id: "@app-moon:atumplatform.com",
    handle: "moon_bot",
    display_name: "Moon",
    avatar: { url: "/specialists/moon-bot.png", sha256: "a".repeat(64) },
    device_generation: 1,
    device: { device_id: "ATUM_APP_BOT_MOON_1", ed25519: "A".repeat(43), curve25519: "B".repeat(43) },
    state: "active",
    groups: true,
    consent: "required",
    disclosure_version: 2,
    open_route_id: "chat",
    open_shared_memory: true,
    purchase_route_id: "chat",
    guest_enabled: false,
    direct_profile: "atum.turn-memory/1",
    transport_mode: "legacy_turn",
  };
  const revokedStatus = (guest: { enabled: boolean; state: string } = { enabled: false, state: "unsupported" }) => ({
    profile: "atum.app-bot-status/1",
    bot: {
      ...publishedBotRow,
      guest_enabled: guest.enabled,
      direct_profile: guest.enabled ? "atum.turn-memory/2" : "atum.turn-memory/1",
    },
    consent: { state: "revoked", disclosure_version: 2, locale: null, accepted_at: "2026-12-12T10:00:00.000000Z" },
    link: { state: "linked", ready: true, available: true },
    guest,
    room_id: "!moonCanonicalRoom:atumplatform.com",
  });
  const now = Math.floor(Date.now() / 1000);
  const baseClaims = {
    active: true, token_type: "access_token", sub: owner.subject,
    exp: now + 600, nbf: now - 1, iss: owner.issuer,
  };
  const makeDomain = (token: Record<string, unknown>, statusReply: () => Promise<Record<string, unknown>>) => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const rpc: Rpc = async (name, args) => {
      calls.push({ name, args });
      if (name === "matrix_resolve_principal") return owner;
      if (name === "app_bot_consent_revoke") return { revoked: true };
      if (name === "app_bot_status") return await statusReply();
      throw new Error(`unexpected rpc ${name}`);
    };
    const mas = {
      introspect: async () => token,
      session: async () => null,
      userStatus: async () => "active" as const,
      agentUser: async () => ({ id: "unused", matrixUser: "@unused:atumplatform.com" }),
    } satisfies MasAuthority;
    const bots = appBotsUser(rpc, {
      enabled: () => true,
      appId: slug => slug === "moon" ? frozen.app_id : null,
      publicOrigin: () => "https://api.atumplatform.com",
      budget: async () => {},
    });
    const handle = matrixDomainHandler(
      { issuer: owner.issuer, nativeClientId: "native", iosDomainClientId: "ios", iosCombinedClientId: iosCombined },
      mas, rpc, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
      undefined, undefined, undefined, undefined, undefined, undefined, bots,
    );
    return { handle, calls };
  };

  const clients: Array<[string, Record<string, unknown>]> = [
    ["desktop", { ...baseClaims, client_id: "native", scope: "openid" }],
    ["ios_domain", { ...baseClaims, client_id: "ios", scope: "openid" }],
    ["ios_combined", { ...baseClaims, client_id: iosCombined, scope: "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:IOSCOMBINED1" }],
  ];
  for (const [label, token] of clients) {
    const ok = makeDomain(token, async () => revokedStatus());
    const res = await ok.handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot/consent", {
      method: "DELETE", headers: { authorization: "Bearer test-token" },
    }), { kind: "app-bot", slug: "moon", action: "consent" });
    expect(res.status, label).toBe(200);
    expect(res.headers.get("cache-control"), label).toBe("no-store");
    const body = await res.json();
    expect(body, label).toEqual({
      ...revokedStatus(),
      bot: {
        ...publishedBotRow,
        avatar: { url: "https://api.atumplatform.com/specialists/moon-bot.png", sha256: "a".repeat(64) },
      },
    });
    expect(ok.calls.map(c => c.name), label).toEqual(["matrix_resolve_principal", "app_bot_consent_revoke", "app_bot_status"]);
    expect(ok.calls[1]?.args, label).toEqual({ p_principal: owner.principal, p_slug: "moon" });
    expect(ok.calls[2]?.args, label).toEqual({ p_principal: owner.principal, p_slug: "moon" });

    // Non-empty DELETE body -> 400 (app-bots/user.ts:209) before any revoke RPC.
    for (const badBody of ["{}", " ", JSON.stringify({ principal: id(41) }), JSON.stringify({ owner: id(41) })]) {
      const denied = makeDomain(token, async () => revokedStatus());
      const bad = await denied.handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot/consent", {
        method: "DELETE", headers: { authorization: "Bearer test-token", "content-type": "application/json" }, body: badBody,
      }), { kind: "app-bot", slug: "moon", action: "consent" });
      expect(bad.status, `${label} body=${badBody}`).toBe(400);
      expect(denied.calls.map(c => c.name)).toEqual(["matrix_resolve_principal"]);
    }

    // Query string -> 400 (app-bots/user.ts:65) before any revoke RPC.
    for (const query of [`?principal=${id(41)}`, "?owner=1", "?a=b"]) {
      const denied = makeDomain(token, async () => revokedStatus());
      const bad = await denied.handle(new Request(`https://api.atum.test/api/matrix/v1/apps/moon/bot/consent${query}`, {
        method: "DELETE", headers: { authorization: "Bearer test-token" },
      }), { kind: "app-bot", slug: "moon", action: "consent" });
      expect(bad.status, `${label} query=${query}`).toBe(400);
      expect(denied.calls.map(c => c.name)).toEqual(["matrix_resolve_principal"]);
    }

    // Handler-level defense-in-depth (direct matrixDomainHandler invocation with a
    // pre-selected resource): wrong HTTP methods -> 400 (app-bots/user.ts:205,213).
    // At the public HTTP route boundary, Next.js answers unsupported methods with 405.
    for (const method of ["GET", "PUT", "PATCH"] as const) {
      const denied = makeDomain(token, async () => revokedStatus());
      const bad = await denied.handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot/consent", {
        method, headers: { authorization: "Bearer test-token" },
      }), { kind: "app-bot", slug: "moon", action: "consent" });
      expect(bad.status, `${label} consent ${method}`).toBe(400);
      expect(denied.calls.map(c => c.name)).toEqual(["matrix_resolve_principal"]);
    }
    for (const method of ["POST", "DELETE"] as const) {
      const denied = makeDomain(token, async () => revokedStatus());
      const bad = await denied.handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot", {
        method, headers: { authorization: "Bearer test-token" },
      }), { kind: "app-bot", slug: "moon", action: "status" });
      expect(bad.status, `${label} status ${method}`).toBe(400);
      expect(denied.calls.map(c => c.name)).toEqual(["matrix_resolve_principal"]);
    }
  }

  // Guest-enabled app revoke projects guest.state = start_required and consent.state = revoked.
  const guestRevoke = makeDomain({ ...baseClaims, client_id: "ios", scope: "openid" }, async () =>
    revokedStatus({ enabled: true, state: "start_required" }));
  const guestRes = await guestRevoke.handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot/consent", {
    method: "DELETE", headers: { authorization: "Bearer test-token" },
  }), { kind: "app-bot", slug: "moon", action: "consent" });
  expect(guestRes.status).toBe(200);
  expect(await guestRes.json()).toMatchObject({
    profile: "atum.app-bot-status/1",
    consent: { state: "revoked", disclosure_version: 2, locale: null },
    guest: { enabled: true, state: "start_required" },
  });

  // Post-revoke status failure surfaces 503 (never fabricates a confirmed revoke status).
  const postRevokeFail = makeDomain({ ...baseClaims, client_id: "ios", scope: "openid" }, async () => ({
    profile: "atum.app-bot-status/1", bot: null, consent: { state: "revoked" },
  }));
  const failRes = await postRevokeFail.handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot/consent", {
    method: "DELETE", headers: { authorization: "Bearer test-token" },
  }), { kind: "app-bot", slug: "moon", action: "consent" });
  expect(failRes.status).toBe(503);
  expect(postRevokeFail.calls.map(c => c.name)).toEqual(["matrix_resolve_principal", "app_bot_consent_revoke", "app_bot_status"]);

  // Unauthorized clients (iOS Matrix, browser, dynamic) get 401 before principal resolution.
  for (const client_id of ["01JPHNMXPQ7R8S9T0V2W3X4Y5Z", "01JWEBCXPQ7R8S9T0V2W3X4Y5Z", "01JDYNAM1CREG1STEREDC11ENT"]) {
    const denied = makeDomain({ ...baseClaims, client_id, scope: "openid" }, async () => revokedStatus());
    const res = await denied.handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot/consent", {
      method: "DELETE", headers: { authorization: "Bearer bad" },
    }), { kind: "app-bot", slug: "moon", action: "consent" });
    expect(res.status).toBe(401);
    expect(denied.calls).toEqual([]);
  }
});

it("answers unsupported HTTP methods with 405 at the Next.js bot consent and status route boundaries", async () => {
  (globalThis as typeof globalThis & { AsyncLocalStorage?: typeof AsyncLocalStorage }).AsyncLocalStorage ??= AsyncLocalStorage;
  const catchAllRoute = await import("@/app/api/matrix/v1/[...path]/route");
  const { matchMatrixV1Route } = await import("@/lib/matrix-v1-router");
  const consentMatch = matchMatrixV1Route(["apps", "moon", "bot", "consent"]);
  expect(consentMatch?.spec.methods).toEqual(["POST", "DELETE"]);
  const statusMatch = matchMatrixV1Route(["apps", "moon", "bot"]);
  expect(statusMatch?.spec.methods).toEqual(["GET"]);

  const makeContext = (path: string[]) => ({
    params: { path },
    prerenderManifest: {
      version: 4, routes: {}, dynamicRoutes: {}, notFoundRoutes: [],
      preview: { previewModeId: "1", previewModeSigningKey: "1", previewModeEncryptionKey: "1" },
    },
    renderOpts: { experimental: {} },
    previewProps: { previewModeId: "1", previewModeSigningKey: "1", previewModeEncryptionKey: "1" },
    sharedContext: { buildId: "test", deploymentId: "test" },
  }) as unknown as AppRouteRouteHandlerContext;

  const { NextRequest } = await import("next/server");
  const { AppRouteRouteModule } = await import("next/dist/server/route-modules/app-route/module");
  const catchAllModule = new AppRouteRouteModule({
    definition: {
      kind: "APP_ROUTE" as never,
      page: "/api/matrix/v1/[...path]/route",
      pathname: "/api/matrix/v1/[...path]",
      filename: "route.ts",
      bundlePath: "app/api/matrix/v1/[...path]/route",
    },
    distDir: ".next",
    relativeProjectDir: ".",
    resolvedPagePath: "route.ts",
    nextConfigOutput: undefined,
    userland: () => catchAllRoute as unknown as AppRouteUserlandModule,
  });
  for (const method of ["GET", "PUT", "PATCH"] as const) {
    const response = await catchAllModule.handle(
      new NextRequest("https://api.atum.test/api/matrix/v1/apps/moon/bot/consent", { method }),
      makeContext(["apps", "moon", "bot", "consent"]),
    );
    expect(response.status, `Next.js bot/consent ${method}`).toBe(405);
  }
  for (const method of ["POST", "DELETE", "PUT", "PATCH"] as const) {
    const response = await catchAllModule.handle(
      new NextRequest("https://api.atum.test/api/matrix/v1/apps/moon/bot", { method }),
      makeContext(["apps", "moon", "bot"]),
    );
    expect(response.status, `Next.js bot ${method}`).toBe(405);
  }
});
