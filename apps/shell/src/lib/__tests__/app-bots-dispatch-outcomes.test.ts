// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { attemptResultClass, dispatchBotTurn, safeRawCode } from "../app-bots/dispatch";
import { legacyBotPolicy } from "../app-bots/outcomes";
import { DispatchError } from "../provider-turn";
import { botEnvelope, botEnvelopeHash, botRequestHash, type BotTurnInput, type FrozenBotTurn } from "../app-bots/envelope";

const UUID = (tail: number) => `10000000-0000-4000-8000-${String(tail).padStart(12, "0")}`;

function turn(roomKind: "direct" | "group") {
  const invocationKind = roomKind === "direct" ? "direct" : "mention";
  const input: BotTurnInput = { v: 1, instance: UUID(1), room_id: `!room-${roomKind}:atumplatform.com`, event_id: "$event",
    event_ts: 1_759_800_000_000, sender: "@owner:atumplatform.com", sender_device: "DEVICE",
    room: { kind: roomKind, member_count: roomKind === "direct" ? 2 : 3 },
    invocation: { kind: invocationKind, text: "xin chao" }, quote: null, request_hash: "" };
  input.request_hash = botRequestHash("moon", input);
  const base: Omit<FrozenBotTurn, "envelope_sha256"> = { turn_id: UUID(2), app_id: UUID(20), app_version_id: UUID(21),
    sender_principal: UUID(3), profile: roomKind === "direct" ? "atum.turn-memory/1" : "atum.turn-room/1",
    subject_id: `ps_${"a".repeat(43)}`, installation_id: UUID(4), authority: null, guest_consent_at: null,
    link_epoch: 1, locale: "vi", display_name: "Owner",
    conversation_id: UUID(5), memory_context_id: roomKind === "direct" ? UUID(6) : null, room_kind: roomKind,
    invocation_kind: invocationKind, quote_source: null, quote_event_id: null, request_hash: input.request_hash,
    dispatch_deadline: new Date(Date.now() + 120_000).toISOString(), retrieval_enabled: false };
  const frozen = { ...base, envelope_sha256: botEnvelopeHash(botEnvelope({ ...base, envelope_sha256: "" } as FrozenBotTurn, input)) } as FrozenBotTurn;
  return { input, frozen, context: { host: UUID(7), digest: "a".repeat(64), slug: "moon", instance: UUID(1), policy: legacyBotPolicy("moon") } };
}

/** A config that agrees with the frozen turn in every field dispatch checks. */
function resolvedConfig(frozen: FrozenBotTurn) {
  return { kind: "remote" as const, baseUrl: new URL("https://moon.example"), token: "t",
    appId: frozen.app_id, appVersionId: frozen.app_version_id,
    roomProfile: frozen.room_kind === "group" ? frozen.profile : null,
    registration: { ordinaryProfile: frozen.profile } };
}

async function run(roomKind: "direct" | "group", options: { resolve?: unknown; remote?: unknown } = {}) {
  const { input, frozen, context } = turn(roomKind);
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "app_bot_turn_attempt_begin") return { attempt: 1 };
    return { outcome: args.p_outcome };
  });
  const resolve = options.resolve ?? (async () => resolvedConfig(frozen));
  const remote = options.remote ?? vi.fn();
  const result = await dispatchBotTurn(context, frozen, input, { code: null, reply_sha256: null },
    new AbortController().signal, { rpc, resolve: resolve as never, remote: remote as never });
  return { result, calls, remote,
    finish: calls.find(call => call.name === "app_bot_turn_finish")?.args,
    attemptFinish: calls.find(call => call.name === "app_bot_turn_attempt_finish")?.args,
    attempts: calls.filter(call => call.name === "app_bot_turn_attempt_begin").length };
}

beforeEach(() => { vi.spyOn(console, "warn").mockImplementation(() => {}); });
afterEach(() => { vi.restoreAllMocks(); });

describe("a turn the Shell refuses before any request reaches the app (6.6)", () => {
  for (const [name, resolve] of [
    ["the resolver serves no config for the frozen version", async () => null],
    ["config resolution fails", async () => { throw new Error("app_runtime_unavailable"); }],
    ["the config disagrees with the frozen turn", async () => ({ ...resolvedConfig({ room_kind: "direct", profile: "atum.turn-memory/1" } as FrozenBotTurn),
      appVersionId: UUID(99) })],
  ] as const) {
    it(`reports app_unavailable when ${name}`, async () => {
      const { result, finish, remote, attempts } = await run("direct", { resolve });
      expect(result).toMatchObject({ event: "notice", data: { code: "app_unavailable" } });
      expect(finish).toMatchObject({ p_outcome: "app_unavailable", p_unknown: false });
      expect(remote).not.toHaveBeenCalled();
      expect(attempts).toBe(0);
    });
  }
  it("keeps a refused group turn private instead of noticing", async () => {
    const { result, finish } = await run("group", { resolve: async () => null });
    expect(result).toMatchObject({ event: "silent", data: { code: "app_unavailable" } });
    expect(finish).toMatchObject({ p_outcome: "app_unavailable", p_unknown: false });
  });
  it("honors a null-attempt revocation refusal without calling the provider or finishing twice", async () => {
    const { input, frozen, context } = turn("direct");
    const remote = vi.fn();
    const rpc = vi.fn(async (name: string) => name === "app_bot_turn_attempt_begin"
      ? { attempt: null, state: "refused", outcome: "needs_setup" }
      : (() => { throw new Error(`unexpected_rpc:${name}`); })());
    const result = await dispatchBotTurn({ ...context, slug: "skinexa", policy: legacyBotPolicy("skinexa") }, frozen, input,
      { code: null, reply_sha256: null }, new AbortController().signal,
      { rpc, resolve: async () => resolvedConfig(frozen) as never, remote: remote as never });
    expect(result).toMatchObject({ event: "notice", data: { code: "needs_setup",
      action: { kind: "open_setup", app: "skinexa" } } });
    expect(remote).not.toHaveBeenCalled();
    expect(rpc.mock.calls.map(call => call[0])).toEqual(["app_bot_turn_attempt_begin"]);
  });
});

describe("stream failures keep the contract's ambiguity (6.6)", () => {
  it.each([
    ["an HTTP 4xx before any event", "specialist_upstream_403", "app_unavailable", false],
    ["a 5xx from the app", "specialist_upstream_503", "outcome_unknown", true],
    ["a malformed stream", "malformed_provider_stream", "outcome_unknown", true],
    ["a dropped connection after the request", "provider_transport_failed", "outcome_unknown", true],
  ] as const)("maps %s to %s", async (_name, code, outcome, unknown) => {
    const remote = async function* () { throw new DispatchError(code); };
    const { result, finish } = await run("direct", { remote });
    expect(result).toMatchObject({ event: "notice", data: { code: outcome } });
    expect(finish).toMatchObject({ p_outcome: outcome, p_unknown: unknown });
  });
  it("keeps an app-emitted temporarily_unavailable ambiguous", async () => {
    const remote = async function* () { yield { event: "error", data: { code: "temporarily_unavailable" } }; };
    const { result, finish, attemptFinish } = await run("direct", { remote });
    expect(result).toMatchObject({ event: "notice", data: { code: "outcome_unknown" } });
    expect(finish).toMatchObject({ p_outcome: "outcome_unknown", p_unknown: true });
    // The mapping stays ambiguous, but the spec-named raw code is readable.
    expect(attemptFinish).toMatchObject({ p_result_class: "outcome_unknown:temporarily_unavailable" });
  });
});

describe("a failed provider attempt keeps its raw cause (visibility)", () => {
  it.each([
    ["a 5xx", async function* () { throw new DispatchError("specialist_upstream_503"); }, "outcome_unknown:specialist_upstream_503", "code=specialist_upstream_503 status=503 class=outcome_unknown"],
    ["a transport failure", async function* () { throw new DispatchError("provider_transport_failed"); }, "outcome_unknown:provider_transport_failed", "code=provider_transport_failed status=- class=outcome_unknown"],
    ["an HTTP 4xx", async function* () { throw new DispatchError("specialist_upstream_403"); }, "app_unavailable:specialist_upstream_403", "code=specialist_upstream_403 status=403 class=app_unavailable"],
    ["an in-stream error the Shell does not know", async function* () { yield { event: "error", data: { code: "guest_quota_store_down" } }; }, `outcome_unknown:${safeRawCode("guest_quota_store_down")}`, `code=${safeRawCode("guest_quota_store_down")} status=- class=outcome_unknown`],
  ] as const)("stores the mapped class first, then the raw code, and logs one line for %s", async (_name, remote, resultClass, logged) => {
    const { input, frozen, context } = turn("direct");
    const lines: string[] = [];
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => { calls.push({ name, args }); return name === "app_bot_turn_attempt_begin" ? { attempt: 1 } : { outcome: args.p_outcome }; });
    await dispatchBotTurn(context, frozen, input, { code: null, reply_sha256: null }, new AbortController().signal,
      { rpc, resolve: (async () => resolvedConfig(frozen)) as never, remote: remote as never, log: line => lines.push(line) });
    expect(calls.find(call => call.name === "app_bot_turn_attempt_finish")?.args.p_result_class).toBe(resultClass);
    expect(lines).toHaveLength(1);
    expect(lines[0]).toContain(`dispatch_failed app=moon ${logged}`);
    expect(lines[0]).toContain(`turn=${frozen.turn_id}`);
    expect(lines[0]).toMatch(/ ms=\d+ /u);
  });
  it("never stores or logs free text from the provider", async () => {
    const { input, frozen, context } = turn("direct");
    const lines: string[] = []; const classes: unknown[] = [];
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      if (name === "app_bot_turn_attempt_finish") classes.push(args.p_result_class);
      return name === "app_bot_turn_attempt_begin" ? { attempt: 1 } : { outcome: args.p_outcome };
    });
    const remote = async function* () { yield { event: "error", data: { code: "Bearer sk-secret: user@example.com said hi" } }; };
    await dispatchBotTurn(context, frozen, input, { code: null, reply_sha256: null }, new AbortController().signal,
      { rpc, resolve: (async () => resolvedConfig(frozen)) as never, remote: remote as never, log: line => lines.push(line) });
    expect(classes).toEqual([`outcome_unknown:${safeRawCode("Bearer sk-secret: user@example.com said hi")}`]);
    expect(String(classes[0])).toMatch(/^outcome_unknown:unknown_[0-9a-f]{10}$/u);
    expect(lines.join("\n")).not.toMatch(/secret|example\.com|Bearer/u);
  });
  it("keeps a timeout's class plain, because the SQL reads it as app_timeout", async () => {
    expect(attemptResultClass("app_timeout", "deadline")).toBe("app_timeout");
    expect(attemptResultClass("busy", "busy")).toBe("busy");
    expect(safeRawCode("deadline")).toBe("deadline");
    expect(safeRawCode("Not A Code")).toMatch(/^unknown_[0-9a-f]{10}$/u);
    expect(safeRawCode("a".repeat(65))).toMatch(/^unknown_[0-9a-f]{10}$/u);
    // A well-formed snake_case token can still carry a person's name or an account number: only a fingerprint remains.
    expect(safeRawCode("patient_jane_doe_account_12345")).toMatch(/^unknown_[0-9a-f]{10}$/u);
    expect(safeRawCode("patient_jane_doe_account_12345")).not.toContain("jane");
    expect(safeRawCode("patient_jane_doe_account_12345")).toBe(safeRawCode("patient_jane_doe_account_12345"));
    expect(safeRawCode("specialist_upstream_503")).toBe("specialist_upstream_503");
    expect(safeRawCode("guest_limit_reached")).toBe("guest_limit_reached");
    expect(safeRawCode("provider_transport_failed")).toBe("provider_transport_failed");
  });
  it("still stores the plain class for a reply", async () => {
    const { input, frozen, context } = turn("direct");
    const classes: unknown[] = [];
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      if (name === "app_bot_turn_attempt_finish") classes.push(args.p_result_class);
      return name === "app_bot_turn_attempt_begin" ? { attempt: 1 } : { outcome: args.p_outcome };
    });
    const remote = async function* () { yield { event: "message.complete", data: { message_id: frozen.turn_id, text: "ok" } }; };
    await dispatchBotTurn(context, frozen, input, { code: null, reply_sha256: null }, new AbortController().signal,
      { rpc, resolve: (async () => resolvedConfig(frozen)) as never, remote: remote as never, log: () => { throw new Error("no_failure_to_log"); } });
    expect(classes).toEqual(["reply"]);
  });
});
