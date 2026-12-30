// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { CATALOG_OMISSION_REASONS, logCatalogOmitted, resetCatalogOmissionLog } from "../app-catalog-omission";
import { appRegistrationDigest, configuredAppRegistration, resolveAppRegistration } from "../app-registration";
import { dispatchBotTurn } from "../app-bots/dispatch";
import { legacyBotPolicy } from "../app-bots/outcomes";
import { botEnvelope, botEnvelopeHash, botRequestHash, type BotTurnInput, type FrozenBotTurn } from "../app-bots/envelope";
import { getSpecialistServiceConfig } from "../specialists/server";

const LINE = /^\[apps\] catalog_omitted app=[a-z][a-z0-9_-]* reason=[a-z_]+$/u;

/** Every `[apps] catalog_omitted` line the code under test printed. */
function omissions(warn: { mock: { calls: unknown[][] } }): string[] {
  return warn.mock.calls.map(([line]) => String(line)).filter(line => line.startsWith("[apps] catalog_omitted"));
}

function fixture() {
  const registration = structuredClone(configuredAppRegistration("moon", {})!);
  registration.appId = "21111111-1111-4111-8111-111111111111";
  registration.specialist.id = "river";
  registration.specialist.name = "River";
  registration.specialist.avatarSrc = null;
  const versionId = "22222222-2222-4222-8222-222222222222";
  const state = {
    app: { id: registration.appId, slug: "river", status: "active", active_version_id: versionId as string | null,
      room_context_profile: "atum.turn-room/1", advisory_context_profile: null, verification_tier: "official" } as Record<string, unknown> | null,
    version: { id: versionId, app_id: registration.appId, runtime_kind: "remote", status: "approved", conformance_status: "passed",
      manifest_digest: appRegistrationDigest(registration) } as Record<string, unknown> | null,
    errors: {} as Record<string, unknown>,
    runtime: [{ app_id: registration.appId, app_version_id: versionId, app_slug: "river", protocol_version: 0,
      runtime_kind: "remote", runtime_base_url: "https://river.example" }] as unknown,
    runtimeError: null as unknown,
  };
  const service = { schema: () => ({
    rpc: async () => ({ data: state.runtime, error: state.runtimeError }),
    from: (table: string) => {
      const query = { select: () => query, eq: () => query,
        maybeSingle: async () => ({ data: table === "apps" ? state.app : state.version, error: state.errors[table] ?? null }) };
      return query;
    },
  }) };
  const environment: NodeJS.ProcessEnv = { NODE_ENV: "test", ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([registration]),
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ river: { platform_to_app: ["provider-secret"] } }) };
  return { registration, versionId, state, service, environment };
}

beforeEach(() => resetCatalogOmissionLog());

describe("catalog omission line", () => {
  it("prints one structural line with the app and a closed reason, and nothing else", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    logCatalogOmitted("moon", "fingerprint_mismatch");
    expect(warn.mock.calls).toEqual([["[apps] catalog_omitted app=moon reason=fingerprint_mismatch"]]);
  });
  it("accepts only slug-shaped apps, so request input cannot shape the line", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    logCatalogOmitted("moon\n[apps] catalog_omitted app=andy reason=app_missing", "app_missing");
    logCatalogOmitted(null, "lookup_failed");
    expect(omissions(warn)).toEqual([
      "[apps] catalog_omitted app=unknown reason=app_missing",
      "[apps] catalog_omitted app=unknown reason=lookup_failed",
    ]);
  });
  it("prints once per app state change: two consecutive identical states log one line", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    logCatalogOmitted("ben", "no_active_version");
    logCatalogOmitted("ben", "no_active_version");
    logCatalogOmitted("ben", "no_active_version");
    expect(omissions(warn)).toEqual(["[apps] catalog_omitted app=ben reason=no_active_version"]);
    // A different cause for the same app is a state change, and so is a return to the first.
    logCatalogOmitted("ben", "version_not_approved");
    logCatalogOmitted("ben", "no_active_version");
    logCatalogOmitted("andy", "no_active_version");
    expect(omissions(warn)).toEqual([
      "[apps] catalog_omitted app=ben reason=no_active_version",
      "[apps] catalog_omitted app=ben reason=version_not_approved",
      "[apps] catalog_omitted app=ben reason=no_active_version",
      "[apps] catalog_omitted app=andy reason=no_active_version",
    ]);
  });
  it("prints an unknown reason as the fixed reason, never the given text", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    logCatalogOmitted("moon", "x\n[apps] catalog_omitted app=andy reason=app_missing" as never);
    logCatalogOmitted("moon", "constructor" as never);
    expect(omissions(warn)).toEqual(["[apps] catalog_omitted app=moon reason=unknown"]);
    expect(warn.mock.calls.flat().join("\n")).not.toContain("\n");
  });
  it("bounds the state map: the oldest entries are evicted at the cap", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    // 300 distinct apps: only the newest 256 keep their state.
    for (let i = 0; i < 300; i++) logCatalogOmitted(`app${i}`, "app_missing");
    warn.mockClear();
    logCatalogOmitted("app299", "app_missing");
    expect(omissions(warn)).toEqual([]);
    logCatalogOmitted("app0", "app_missing");
    expect(omissions(warn)).toEqual(["[apps] catalog_omitted app=app0 reason=app_missing"]);
  });
  it("keeps the reason set closed and grep-safe", () => {
    expect(new Set(CATALOG_OMISSION_REASONS).size).toBe(CATALOG_OMISSION_REASONS.length);
    for (const reason of CATALOG_OMISSION_REASONS) expect(`[apps] catalog_omitted app=moon reason=${reason}`).toMatch(LINE);
  });
});

describe("resolveAppRegistration never refuses silently", () => {
  it("is quiet when the registration is served, and for an app nobody registered", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture();
    expect(await resolveAppRegistration("river", f.service as never, f.environment)).toMatchObject({ status: "ready" });
    expect(await resolveAppRegistration("constructor", f.service as never, f.environment)).toEqual({ status: "not_found" });
    expect(omissions(warn)).toEqual([]);
  });
  it.each([
    ["the bundled fingerprint no longer matches the approved version", "feature_unavailable", "fingerprint_mismatch",
      (f: ReturnType<typeof fixture>) => { f.state.version!.manifest_digest = "0".repeat(64); }],
    ["the app row is missing", "feature_unavailable", "app_missing", (f: ReturnType<typeof fixture>) => { f.state.app = null; }],
    ["the app row belongs to another app id", "feature_unavailable", "app_id_mismatch", (f: ReturnType<typeof fixture>) => { f.state.app!.id = "other"; }],
    ["the app is not active", "feature_unavailable", "app_inactive", (f: ReturnType<typeof fixture>) => { f.state.app!.status = "disabled"; }],
    ["no version was ever promoted", "feature_unavailable", "no_active_version", (f: ReturnType<typeof fixture>) => { f.state.app!.active_version_id = null; }],
    ["the pinned version row is missing", "feature_unavailable", "version_missing", (f: ReturnType<typeof fixture>) => { f.state.version = null; }],
    ["the version has an unknown runtime kind", "feature_unavailable", "runtime_kind_invalid", (f: ReturnType<typeof fixture>) => { f.state.version!.runtime_kind = "edge"; }],
    ["the version belongs to another app", "feature_unavailable", "version_mismatch", (f: ReturnType<typeof fixture>) => { f.state.version!.app_id = "other"; }],
    ["the version is not approved", "feature_unavailable", "version_not_approved", (f: ReturnType<typeof fixture>) => { f.state.version!.status = "revoked"; }],
    ["conformance did not pass", "feature_unavailable", "conformance_not_passed", (f: ReturnType<typeof fixture>) => { f.state.version!.conformance_status = "failed"; }],
    ["the app read fails", "temporarily_unavailable", "lookup_failed", (f: ReturnType<typeof fixture>) => { f.state.errors.apps = { message: "offline" }; }],
    ["the version read fails", "temporarily_unavailable", "lookup_failed", (f: ReturnType<typeof fixture>) => { f.state.errors.app_versions = { message: "offline" }; }],
  ] as const)("logs once when %s", async (_name, status, reason, mutate) => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture(); mutate(f);
    expect(await resolveAppRegistration("river", f.service as never, f.environment)).toEqual({ status });
    expect(omissions(warn)).toEqual([`[apps] catalog_omitted app=river reason=${reason}`]);
  });
  it("logs a steady refusal once across requests, not once per poll", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture(); f.state.app!.active_version_id = null;
    for (let request = 0; request < 3; request++) await resolveAppRegistration("river", f.service as never, f.environment);
    expect(omissions(warn)).toEqual(["[apps] catalog_omitted app=river reason=no_active_version"]);
  });
  it("logs without a slug when the deployment's registration JSON is unusable, and prints no config", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture();
    expect(await resolveAppRegistration("river", f.service as never, { ATUM_APP_REGISTRATIONS_JSON: "{broken" })).toEqual({ status: "temporarily_unavailable" });
    expect(omissions(warn)).toEqual(["[apps] catalog_omitted app=unknown reason=lookup_failed"]);
  });
  it("never puts a version id, digest or database text into the line", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture(); f.state.version!.manifest_digest = "f".repeat(64);
    await resolveAppRegistration("river", f.service as never, f.environment);
    const printed = warn.mock.calls.flat().map(String).join("\n");
    expect(printed).not.toContain(f.versionId);
    expect(printed).not.toMatch(/[0-9a-f]{12}/u);
  });
});

describe("runtime resolution and turn dispatch", () => {
  it("logs why the runtime was not usable for a registered app", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture();
    expect(await getSpecialistServiceConfig("river", f.service as never, f.versionId, f.environment)).toMatchObject({ kind: "remote" });
    expect(omissions(warn)).toEqual([]);

    expect(await getSpecialistServiceConfig("river", f.service as never, "33333333-3333-4333-8333-333333333333", f.environment)).toBeNull();
    f.state.runtime = [];
    expect(await getSpecialistServiceConfig("river", f.service as never, f.versionId, f.environment)).toBeNull();
    f.state.runtime = [{ ...(fixture().state.runtime as Array<Record<string, unknown>>)[0], app_id: f.registration.appId, app_version_id: f.versionId, runtime_base_url: "http://not-allowed.example" }];
    expect(await getSpecialistServiceConfig("river", f.service as never, f.versionId, f.environment)).toBeNull();
    f.state.runtimeError = { message: "offline" };
    await expect(getSpecialistServiceConfig("river", f.service as never, f.versionId, f.environment)).rejects.toThrow("app_runtime_unavailable");
    expect(omissions(warn)).toEqual([
      "[apps] catalog_omitted app=river reason=pinned_version_changed",
      "[apps] catalog_omitted app=river reason=runtime_mismatch",
      "[apps] catalog_omitted app=river reason=runtime_unusable",
      "[apps] catalog_omitted app=river reason=lookup_failed",
    ]);
  });

  function turn(f: ReturnType<typeof fixture>) {
    const UUID = (tail: number) => `10000000-0000-4000-8000-${String(tail).padStart(12, "0")}`;
    const input: BotTurnInput = { v: 1, instance: UUID(1), room_id: "!room:atumplatform.com", event_id: "$event", event_ts: 1_759_800_000_000,
      sender: "@owner:atumplatform.com", sender_device: "DEVICE", room: { kind: "direct", member_count: 2 },
      invocation: { kind: "direct", text: "xin chao" }, quote: null, request_hash: "" };
    input.request_hash = botRequestHash("river", input);
    const base: Omit<FrozenBotTurn, "envelope_sha256"> = { turn_id: UUID(2), app_id: f.registration.appId, app_version_id: f.versionId,
      sender_principal: UUID(3), profile: "atum.turn-memory/1", subject_id: `ps_${"a".repeat(43)}`, installation_id: UUID(4),
      authority: null, guest_consent_at: null, link_epoch: 1,
      locale: "vi", display_name: "Owner", conversation_id: UUID(5), memory_context_id: UUID(6), room_kind: "direct", invocation_kind: "direct",
      quote_source: null, quote_event_id: null, request_hash: input.request_hash, dispatch_deadline: new Date(Date.now() + 120_000).toISOString(),
      retrieval_enabled: false };
    const frozen = { ...base, envelope_sha256: botEnvelopeHash(botEnvelope({ ...base, envelope_sha256: "" } as FrozenBotTurn, input)) } as FrozenBotTurn;
    return { input, frozen, context: { host: UUID(7), digest: "a".repeat(64), slug: "river", instance: UUID(1), policy: legacyBotPolicy("river") } };
  }

  it("a fingerprint outage fails the turn before any provider call and says why, instead of dropping silently", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture(); f.state.version!.manifest_digest = "0".repeat(64);
    const { input, frozen, context } = turn(f);
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => { calls.push({ name, args }); return { outcome: args.p_outcome }; });
    const remote = vi.fn();
    const resolve = (slug: string, _service: unknown, pin?: string | null) => getSpecialistServiceConfig(slug, f.service as never, pin, f.environment);
    const result = await dispatchBotTurn(context, frozen, input, { code: null, reply_sha256: null }, new AbortController().signal,
      { rpc, resolve: resolve as never, remote: remote as never });
    expect(result.event).not.toBe("reply");
    expect(calls.filter(call => call.name === "app_bot_turn_finish")).toHaveLength(1);
    expect(calls.find(call => call.name === "app_bot_turn_finish")?.args).toMatchObject({ p_reply_sha256: null });
    expect(calls.some(call => call.name === "app_bot_turn_attempt_begin")).toBe(false);
    expect(remote).not.toHaveBeenCalled();
    expect(omissions(warn)).toEqual(["[apps] catalog_omitted app=river reason=fingerprint_mismatch"]);
  });

  it("logs a resolved config that disagrees with the frozen turn", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture();
    const { input, frozen, context } = turn(f);
    const rpc = vi.fn(async (_name: string, args: Record<string, unknown>) => ({ outcome: args.p_outcome }));
    const resolve = async () => ({ kind: "remote" as const, baseUrl: new URL("https://river.example"), token: "t", appId: f.registration.appId,
      appVersionId: f.versionId, roomProfile: null, registration: { ...f.registration, ordinaryProfile: "atum.turn/1" as const } });
    await dispatchBotTurn(context, frozen, input, { code: null, reply_sha256: null }, new AbortController().signal, { rpc, resolve: resolve as never });
    expect(omissions(warn)).toEqual(["[apps] catalog_omitted app=river reason=turn_config_mismatch"]);
  });
});
