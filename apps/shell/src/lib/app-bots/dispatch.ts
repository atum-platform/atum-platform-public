import "server-only";
import type { Rpc } from "../matrix-authority";
import { logCatalogOmitted } from "../app-catalog-omission";
import { DispatchError, remoteTurn } from "../provider-turn";
import { getSpecialistServiceConfig } from "../specialists/server";
import { botEnvelope, botEnvelopeHash, sha256, type BotTurnInput, type FrozenBotTurn } from "./envelope";
import { BOT_KNOWN_PROVIDER_CODES, botAction, botOutcome, botSafeRetry, type BotPolicy } from "./outcomes";
import { botPartHashes } from "./reply";

export interface BotDispatchContext { host: string; digest: string; slug: string; instance: string; policy: BotPolicy }
export type BotTerminal = { event: "reply" | "notice" | "silent"; data: Record<string, unknown> };
export interface BotDispatchOptions {
  rpc: Rpc;
  resolve?: typeof getSpecialistServiceConfig;
  remote?: typeof remoteTurn;
  wait?: (ms: number, signal: AbortSignal) => Promise<void>;
  now?: () => number;
  /** One line per failed provider attempt: closed codes only, never a body, token or id other than the turn. */
  log?: (line: string) => void;
}
/** Codes the Shell itself raises before or around the provider call (provider-turn.ts, the deadline). */
const SHELL_CODES = new Set(["deadline", "incomplete_turn", "malformed_provider_stream", "provider_response_too_large",
  "provider_timeout", "provider_transport_failed"]);
/**
 * The provider's own error code is free text on the wire: a snake_case token can still carry a name or an id.
 * Only a closed set may be stored or logged — Atum's known provider codes, the Shell's own codes and
 * `specialist_upstream_<status>`. Anything else becomes `unknown_<first 10 hex of its sha256>`: no text survives,
 * but the same unknown code always gives the same fingerprint, so it can be matched against the app's own logs.
 */
export function safeRawCode(code: string): string {
  return BOT_KNOWN_PROVIDER_CODES.has(code) || SHELL_CODES.has(code) || /^specialist_upstream_\d{3}$/u.test(code)
    ? code : `unknown_${sha256(code).slice(0, 10)}`;
}
/**
 * The mapped class stays first, so the SQL that reads it (`app_timeout` decides the turn's outcome) and
 * every grouping by class keep working; the raw code follows after a colon. A timeout is its own raw code.
 */
export function attemptResultClass(mapped: string, raw: string): string {
  return mapped === "app_timeout" || raw === mapped ? mapped : `${mapped}:${safeRawCode(raw)}`;
}
function upstreamStatus(raw: string): string {
  return /^specialist_upstream_(\d{3})$/u.exec(raw)?.[1] ?? "-";
}
export async function dispatchBotTurn(context: BotDispatchContext, frozen: FrozenBotTurn,
  input: BotTurnInput, canonical: { code: string | null; reply_sha256: string | null }, signal: AbortSignal,
  options: BotDispatchOptions): Promise<BotTerminal> {
  const now = options.now ?? Date.now;
  const common = { p_host: context.host, p_digest: context.digest, p_slug: context.slug,
    p_instance: context.instance, p_turn: frozen.turn_id };
  const envelope = botEnvelope(frozen, input);
  if (botEnvelopeHash(envelope) !== frozen.envelope_sha256) throw new Error("turn_conflict");
  const retrieval = canonical.code === "reply";
  const recordFailure = async (code: string): Promise<BotTerminal> => {
    const outcome = botOutcome(code, frozen.room_kind);
    const result = await options.rpc("app_bot_turn_finish", { ...common, p_outcome: outcome.code,
      p_unknown: outcome.unknown, p_reply_sha256: null, p_part_sha256s: null });
    return { event: outcome.kind, data: { turn_id: frozen.turn_id,
      code: result?.outcome ?? outcome.code, locale: frozen.locale,
      action: botAction(result?.outcome ?? outcome.code, context.slug, context.policy) } };
  };
  const undeliverable = async (reason: string): Promise<BotTerminal> => {
    await options.rpc("app_bot_turn_published", { ...common, p_event_ids: null, p_undeliverable: reason });
    return { event: "silent", data: { turn_id: frozen.turn_id, code: "undeliverable" } };
  };
  if (retrieval && (!context.policy.canonical_retrieval || frozen.retrieval_enabled !== true)) return undeliverable("replay_unavailable");
  const remaining = Date.parse(frozen.dispatch_deadline) - now();
  // Canonical retrieval has a new bounded transport window, without granting another execution.
  const requestSignal = AbortSignal.any([signal, AbortSignal.timeout(retrieval ? 110000 : Math.max(1, remaining))]);
  if (!retrieval && remaining <= 0) return recordFailure("deadline");
  for (let slot = 0; slot < 3; slot++) {
    requestSignal.throwIfAborted();
    let config;
    try { config = await (options.resolve ?? getSpecialistServiceConfig)(context.slug, undefined, frozen.app_version_id); }
    // The turn is refused before any request reaches the app, so nothing executed (6.6):
    // app_unavailable, not the ambiguous outcome_unknown.
    catch { return retrieval ? undeliverable("replay_mismatch") : recordFailure("refused_before_request"); }
    if (!config || config.kind !== "remote" || config.appId !== frozen.app_id || config.appVersionId !== frozen.app_version_id
      || (frozen.room_kind === "group" ? config.roomProfile : config.registration.ordinaryProfile) !== frozen.profile) {
      // No config means the resolver already logged why. A config that disagrees with the frozen turn is logged here.
      if (config) logCatalogOmitted(context.slug, "turn_config_mismatch");
      return retrieval ? undeliverable("replay_mismatch") : recordFailure("refused_before_request");
    }
    const attempt = await options.rpc("app_bot_turn_attempt_begin", { ...common, p_kind: retrieval ? "retrieval" : "execution" });
    if (attempt?.attempt === null && attempt?.state === "refused" && attempt?.outcome === "needs_setup") {
      return { event: frozen.room_kind === "group" ? "silent" : "notice", data: { turn_id: frozen.turn_id,
        code: "needs_setup", locale: frozen.locale, action: botAction("needs_setup", context.slug, context.policy) } };
    }
    if (attempt?.state === "reconciling") return recordFailure(attempt.outcome === "app_timeout" ? "deadline" : "incomplete_turn");
    if (!Number.isInteger(attempt?.attempt) || attempt.attempt < 1 || attempt.attempt > 3) throw new Error("turn_in_progress");
    let complete: string | null = null, streamed = "", code: string | null = null;
    const attemptStartedAt = now();
    try {
      for await (const event of (options.remote ?? remoteTurn)(config, envelope, true,
        { signal: requestSignal, maxBytes: 256 * 1024, requireEventStream: true })) {
        if (event.event === "typing") continue;
        if (event.event === "delta") {
          if (complete !== null || code !== null) throw new DispatchError("malformed_provider_stream", false);
          streamed += event.data.text;
          if (streamed.length > 16000) throw new DispatchError("invalid_reply", false);
        } else if (event.event === "message.complete") {
          if (complete !== null || code !== null || streamed && streamed !== event.data.text) throw new DispatchError("malformed_provider_stream", false);
          botPartHashes(event.data.text); complete = event.data.text;
        } else if (event.event === "error" || event.event === "intake_required") {
          if (complete !== null || code !== null) throw new DispatchError("malformed_provider_stream", false);
          code = event.event === "error" ? event.data.code : "intake_required";
        }
      }
      if (complete === null && code === null) code = "incomplete_turn";
    } catch (error) {
      complete = null;
      code = requestSignal.aborted && !signal.aborted ? "deadline" : error instanceof DispatchError ? error.code : "malformed_provider_stream";
    }
    const safe = complete === null && code !== null && botSafeRetry(context.policy, code);
    const outcome = complete === null ? botOutcome(code!, frozen.room_kind) : null;
    // Without this, a provider that fails the same way every turn is only ever "outcome_unknown".
    if (complete === null) (options.log ?? console.warn)(`[app-bots] dispatch_failed app=${context.slug} code=${safeRawCode(code!)} status=${upstreamStatus(code!)} class=${outcome!.code} ms=${Math.max(0, now() - attemptStartedAt)} turn=${frozen.turn_id}`);
    await options.rpc("app_bot_turn_attempt_finish", { ...common, p_kind: retrieval ? "retrieval" : "execution",
      p_attempt: attempt.attempt, p_outcome: complete !== null ? "result" : safe || !outcome!.unknown ? "refused_before_execution" : "unknown",
      p_result_class: complete !== null ? "reply" : attemptResultClass(outcome!.code, code!) });
    if (retrieval) {
      if (complete === null || sha256(complete) !== canonical.reply_sha256) return undeliverable("replay_mismatch");
      return { event: "reply", data: { turn_id: frozen.turn_id, text: complete, locale: frozen.locale } };
    }
    if (complete !== null) {
      await options.rpc("app_bot_turn_finish", { ...common, p_outcome: "reply", p_unknown: false,
        p_reply_sha256: sha256(complete), p_part_sha256s: botPartHashes(complete) });
      return { event: "reply", data: { turn_id: frozen.turn_id, text: complete, locale: frozen.locale } };
    }
    if (!safe || attempt.attempt >= 3) return recordFailure(code!);
    const delay = attempt.attempt === 1 ? 5000 : 10000;
    if (Date.parse(frozen.dispatch_deadline) - now() <= delay) return recordFailure("deadline");
    await (options.wait ?? ((ms, abort) => new Promise<void>((resolve, reject) => {
      const timer = setTimeout(done, ms);
      function done() { abort.removeEventListener("abort", cancel); resolve(); }
      function cancel() { clearTimeout(timer); reject(abort.reason); }
      abort.addEventListener("abort", cancel, { once: true });
    })))(delay, requestSignal);
  }
  return recordFailure("busy");
}
