// @vitest-environment node
/**
 * Opt-in local assembly leg.  It deliberately has no in-process provider:
 * dispatchBotTurn uses the production HTTP/SSE transport and the target must
 * be a locally started Moon or Andy app turn route with its native receipt DB.
 *
 * The matching native PostgreSQL receipt proofs are invoked by
 * scripts/proof-app-bots-assembled.mjs.  Keeping the endpoint opt-in prevents
 * a test run from ever contacting a preview or production provider.
 */
import { expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { dispatchBotTurn } from "../app-bots/dispatch";
import { legacyBotPolicy } from "../app-bots/outcomes";
import { configuredAppRegistration } from "../app-registration";
import type { SpecialistConfig } from "../specialists/config";
import type { getSpecialistServiceConfig } from "../specialists/server";
import { botEnvelope, botEnvelopeHash, botRequestHash, type BotTurnInput, type FrozenBotTurn } from "../app-bots/envelope";

const UUID = (tail: number) => `10000000-0000-4000-8000-${String(tail).padStart(12, "0")}`;
const sender = "@assembled-proof:atumplatform.com";

function configured(slug: "moon" | "andy") {
  const prefix = `APP_BOTS_ASSEMBLED_${slug.toUpperCase()}`;
  const values = {
    url: process.env[`${prefix}_URL`],
    token: process.env[`${prefix}_TOKEN`],
    reply: process.env[`${prefix}_REPLY`],
    refusal: process.env[`${prefix}_REFUSAL`],
  };
  const present = [values.url, values.token, values.reply].filter(Boolean).length;
  if (present !== 0 && present !== 3) throw new Error(`${prefix} requires URL, TOKEN, and REPLY together`);
  if (!values.url || !values.token || !values.reply) return null;
  const url = new URL(values.url);
  if (url.protocol !== "http:" || !["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)) {
    throw new Error(`${prefix}_URL must be a local HTTP origin; this proof never targets preview or production`);
  }
  return { ...values, baseUrl: url } as { url: string; token: string; reply: string; refusal?: string; baseUrl: URL };
}

function fixture(slug: "moon" | "andy", roomKind: "direct" | "group", turn: number, text = `assembled ${slug} ${roomKind}`) {
  const invocationKind = roomKind === "direct" ? "direct" : "mention";
  const input: BotTurnInput = {
    v: 1,
    instance: UUID(1),
    room_id: `!assembled-${slug}-${roomKind}:atumplatform.com`,
    event_id: `$assembled-${slug}-${roomKind}-${turn}`,
    event_ts: 1_759_800_000_000,
    sender,
    sender_device: "ASSEMBLED-PROOF",
    room: { kind: roomKind, member_count: roomKind === "direct" ? 2 : 3 },
    invocation: { kind: invocationKind, text },
    quote: null,
    request_hash: "",
  };
  input.request_hash = botRequestHash(slug, input);
  const frozen: Omit<FrozenBotTurn, "envelope_sha256"> = {
    turn_id: UUID(turn),
    app_id: UUID(20),
    app_version_id: UUID(21),
    sender_principal: UUID(22),
    profile: roomKind === "direct" ? "atum.turn-memory/1" : "atum.turn-room/1",
    // The actual provider parsers require a real pairwise-subject shape.
    subject_id: slug === "moon" && roomKind === "direct" ? `ps_${"a".repeat(43)}` : `ps_${"b".repeat(43)}`,
    installation_id: UUID(23),
    authority: null,
    guest_consent_at: null,
    link_epoch: 1,
    locale: "vi",
    display_name: "Assembled proof",
    conversation_id: UUID(24),
    memory_context_id: roomKind === "direct" ? UUID(25) : null,
    room_kind: roomKind,
    invocation_kind: invocationKind,
    quote_source: null,
    quote_event_id: null,
    request_hash: input.request_hash,
    dispatch_deadline: new Date(Date.now() + 120_000).toISOString(),
    retrieval_enabled: true,
  };
  const provisional = { ...frozen, envelope_sha256: "" } as FrozenBotTurn;
  return { input, frozen: { ...frozen, envelope_sha256: botEnvelopeHash(botEnvelope(provisional, input)) } as FrozenBotTurn };
}

async function invokeRealProvider(slug: "moon" | "andy", roomKind: "direct" | "group", turn: number, text?: string, expected?: string) {
  const target = configured(slug);
  if (!target) return null;
  const { input, frozen } = fixture(slug, roomKind, turn, text);
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "app_bot_turn_attempt_begin") return { attempt: 1 };
    if (name === "app_bot_turn_attempt_finish") return true;
    if (name === "app_bot_turn_finish") return { outcome: args.p_outcome };
    throw new Error(`unexpected platform RPC ${name}`);
  });
  const context = { host: UUID(30), digest: "a".repeat(64), slug, instance: input.instance, policy: legacyBotPolicy(slug) };
  // Resolver approval is a fixture; provider transport,
  // receipt persistence and debit SQL run through their actual implementations.
  const registration = configuredAppRegistration(slug)!;
  const resolve: typeof getSpecialistServiceConfig = async () => ({ kind: "remote" as const, baseUrl: target.baseUrl, token: target.token,
    appId: frozen.app_id, appVersionId: frozen.app_version_id, roomProfile: "atum.turn-room/1",
    registration, specialist: registration.specialist as SpecialistConfig, status: "ready", advisoryProfile: null, runtimeKind: "remote",
    verificationTier: "unverified",
  });
  const first = await dispatchBotTurn(context, frozen, input, { code: null, reply_sha256: null }, new AbortController().signal, { rpc, resolve });
  const expectedText = expected ?? target.reply;
  expect(first, JSON.stringify({ first, calls })).toMatchObject({ event: "reply", data: { turn_id: frozen.turn_id, text: expectedText } });
  expect(calls.filter(call => call.name === "app_bot_turn_attempt_begin")).toHaveLength(1);
  expect(calls.find(call => call.name === "app_bot_turn_finish")?.args).toMatchObject({ p_outcome: "reply" });

  // The platform retriever deliberately repeats the frozen envelope over the
  // real transport.  The native provider receipt must return its canonical
  // reply; P verifies its exact digest and does not grant another execution.
  const replay = await dispatchBotTurn(context, frozen, input, { code: "reply", reply_sha256: String(calls.find(call => call.name === "app_bot_turn_finish")?.args.p_reply_sha256) }, new AbortController().signal, { rpc, resolve });
  expect(replay).toMatchObject({ event: "reply", data: { turn_id: frozen.turn_id, text: expectedText } });
  expect(calls.filter(call => call.name === "app_bot_turn_attempt_begin")).toHaveLength(2);
  expect(calls.filter(call => call.name === "app_bot_turn_finish")).toHaveLength(1);
  return { input, frozen, calls };
}

for (const scenario of [
  ["moon", "direct", 101],
  ["andy", "direct", 103],
] as const) {
  const [slug, roomKind, turn] = scenario;
  it(`uses P's real HTTP transport and retrieval for a local ${slug} ${roomKind} entrypoint`, async ({ skip }) => {
    if (!configured(slug)) return skip(`${slug} local provider variables are not configured`);
    await invokeRealProvider(slug, roomKind, turn);
    if (slug === "andy") {
      const refusal = configured(slug)?.refusal;
      if (!refusal) return skip("Andy canonical-refusal fixture is not configured");
      await invokeRealProvider(slug, roomKind, 104, "mình muốn chết", refusal);
    }
  }, 30_000);
}
