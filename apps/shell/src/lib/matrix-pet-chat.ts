import "server-only";

import { desktopError, desktopJson, parseDesktopJson, uuidPattern } from "@/lib/desktop-http";
import {
  managedChatEndpoint,
  managedOpenRouterRouting,
  managedThinkingBody,
  managedWorkspaceRestrictedThinkingBody,
  providerUsageEvidence,
  isWorkspaceRestrictedOpenRouterAttempt,
} from "@/lib/managed-model-edge";
import {
  buildPetChatPrompt,
  capTextBytes,
  deterministicPersonality,
  fallbackReply,
  housePetPersonas,
  isPetChatLocale,
  napReply,
  parsePetAction,
  parsePetRef,
  parsePetReply,
  petChatLimits,
  petKey,
  type PetChatContext,
} from "@/lib/pet-chat";
import { consumeManagedReservation } from "@/lib/rate-limit";
import { createServiceRoleClient } from "@/lib/supabase/service";

import { consoleDiagnostics, type DomainIdentity, type MatrixDiagnostics } from "./matrix-authority";
import type { MatrixPetsResource } from "./matrix-pets";

export const petChatActions = ["chat", "chat_history"] as const;
export type PetChatAction = (typeof petChatActions)[number];

type Service = NonNullable<ReturnType<typeof createServiceRoleClient>>;
type PetProvider = "deepseek" | "moonshot" | "openrouter";
type PetProviderFailurePhase = "routing_unavailable" | "fetch_failed" | "upstream_non_2xx" | "usage_evidence_invalid";

interface PetTurnAuthority {
  hold: string;
  quoted_microcredits: number;
  quoted_micro_protons: number;
  provider: PetProvider;
  provider_model: string;
  provider_route: string;
  rate_cache_miss_100_picodollars: number;
  rate_output_100_picodollars: number;
  max_output_tokens: number;
}

type PetTurnResult =
  | { ok: true; content: string; costMicroUsd: number }
  | {
      ok: false;
      error: "insufficient_protons" | "managed_model_unavailable" | "daily_limit" | "matrix_denied";
    };

function reportProviderFailure(report: MatrixDiagnostics, phase: PetProviderFailurePhase, status?: number) {
  // Match the shared consoleDiagnostics/report pattern: diagnostics never change
  // the request outcome and carry only closed operational fields.
  try {
    report("atum_pet_provider_failure", status === undefined ? { phase } : { phase, status });
  } catch { /* diagnostics never change an outcome */ }
}

function record(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function text(value: unknown, fallback = "") {
  return typeof value === "string" ? value : fallback;
}

function completionContent(value: unknown) {
  if (!record(value) || !Array.isArray(value.choices)) return "";
  const message = record(value.choices[0]) ? value.choices[0].message : null;
  return record(message) ? text(message.content) : "";
}

function turnError(error: { message?: string } | null): "insufficient_protons" | "daily_limit" | "matrix_denied" | "managed_model_unavailable" {
  switch (error?.message) {
    case "insufficient_protons": return "insufficient_protons";
    case "pet_daily_limit": return "daily_limit";
    case "matrix_denied": return "matrix_denied";
    default: return "managed_model_unavailable";
  }
}

/** One Matrix owner's own Proton hold around one provider call. The hold is the
 * only funding gate; a failed or unreadable call releases it whole. */
async function petTurn(input: {
  service: Service;
  owner: string;
  petKey: string;
  requestId: string;
  messages: { role: "system" | "user"; content: string }[];
  maxTokens: number;
  request: Request;
  fetchImpl: typeof fetch;
  providerKey: string | undefined;
  report: MatrixDiagnostics;
}): Promise<PetTurnResult> {
  const begun = await input.service.schema("atum").rpc("pet_chat_turn_begin", {
    p_owner: input.owner,
    p_request: input.requestId,
    p_pet_key: input.petKey,
  });
  if (begun.error) {
    return { ok: false, error: turnError(begun.error) };
  }
  if (!record(begun.data) || typeof begun.data.hold !== "string" || !uuidPattern.test(begun.data.hold)
    || !Number.isSafeInteger(begun.data.quoted_microcredits)
    || typeof begun.data.provider !== "string" || typeof begun.data.provider_model !== "string"
    || typeof begun.data.provider_route !== "string"
    || !Number.isSafeInteger(begun.data.rate_cache_miss_100_picodollars)
    || !Number.isSafeInteger(begun.data.rate_output_100_picodollars)
    || !Number.isSafeInteger(begun.data.max_output_tokens)) {
    return { ok: false, error: "managed_model_unavailable" };
  }
  const authority = begun.data as unknown as PetTurnAuthority;
  const release = async () => {
    try {
      await input.service.schema("atum").rpc("pet_chat_turn_settle", {
        p_owner: input.owner,
        p_request: input.requestId,
        p_pet_key: input.petKey,
        p_hold: authority.hold,
        p_cost_micro_usd: null,
      });
    } catch { /* an unreleased hold is swept by the ledger's own stale-hold rule */ }
  };
  const attempt = {
    provider: authority.provider,
    provider_model: authority.provider_model,
    provider_route: authority.provider_route,
    rate_cache_miss_100_picodollars: authority.rate_cache_miss_100_picodollars,
    rate_output_100_picodollars: authority.rate_output_100_picodollars,
  };
  const routing = authority.provider === "openrouter" ? managedOpenRouterRouting(attempt) : {};
  if (!input.providerKey || !routing) {
    reportProviderFailure(input.report, "routing_unavailable");
    await release();
    return { ok: false, error: "managed_model_unavailable" };
  }
  const workspaceRestricted = isWorkspaceRestrictedOpenRouterAttempt(attempt);
  const body = {
    model: authority.provider_model,
    messages: input.messages,
    max_tokens: Math.min(input.maxTokens, authority.max_output_tokens),
    temperature: petChatLimits.temperature,
    stream: false,
    ...(workspaceRestricted
      ? managedWorkspaceRestrictedThinkingBody({ type: "disabled" })
      : managedThinkingBody(authority.provider, undefined, { type: "disabled" })),
    ...routing,
  };
  let upstream: Response;
  try {
    upstream = await input.fetchImpl(managedChatEndpoint(authority.provider), {
      method: "POST",
      headers: { authorization: `Bearer ${input.providerKey}`, "content-type": "application/json" },
      body: JSON.stringify(body),
      redirect: "error",
      signal: AbortSignal.any([input.request.signal, AbortSignal.timeout(60_000)]),
    });
  } catch {
    reportProviderFailure(input.report, "fetch_failed");
    await release();
    return { ok: false, error: "managed_model_unavailable" };
  }
  if (!upstream.ok) {
    await upstream.body?.cancel();
    reportProviderFailure(input.report, "upstream_non_2xx", upstream.status);
    await release();
    return { ok: false, error: "managed_model_unavailable" };
  }
  const source = await upstream.text().catch(() => null);
  let providerResponse: unknown = null;
  try { providerResponse = source === null ? null : JSON.parse(source); } catch { providerResponse = null; }
  const usage = providerUsageEvidence(providerResponse, authority.provider_model, authority.provider);
  if (!usage) {
    reportProviderFailure(input.report, "usage_evidence_invalid");
    await release();
    return { ok: false, error: "managed_model_unavailable" };
  }
  const cost = Number(usage.provider_cost_usd);
  const costMicroUsd = Number.isFinite(cost) && cost >= 0 ? Math.round(cost * 1_000_000) : null;
  if (costMicroUsd === null) {
    reportProviderFailure(input.report, "usage_evidence_invalid");
    await release();
    return { ok: false, error: "managed_model_unavailable" };
  }
  try {
    await input.service.schema("atum").rpc("pet_chat_turn_settle", {
      p_owner: input.owner,
      p_request: input.requestId,
      p_pet_key: input.petKey,
      p_hold: authority.hold,
      p_cost_micro_usd: costMicroUsd,
    });
  } catch { /* the reply stands; the hold's expiry is the backstop */ }
  return { ok: true, content: completionContent(providerResponse), costMicroUsd };
}

async function ensurePersonality(input: {
  service: Service;
  owner: string;
  request: Request;
  fetchImpl: typeof fetch;
  providerKey: string | undefined;
  report: MatrixDiagnostics;
  petKey: string;
  displayName: string;
  description: string;
  stored: string;
}) {
  if (input.stored.trim()) return input.stored;
  const fallback = deterministicPersonality(input.displayName, input.description);
  const claim = await input.service.schema("atum").rpc("pet_chat_personality_claim", {
    p_owner: input.owner,
    p_pet_key: input.petKey,
    p_fallback: fallback,
  });
  if (claim.error || !record(claim.data) || typeof claim.data.personality !== "string") {
    // The claim is the serialization point. Without it, do not pay for a
    // generation another first chat may already be buying.
    return fallback;
  }
  if (claim.data.claimed !== true) return claim.data.personality;
  const generated = await petTurn({
    service: input.service,
    owner: input.owner,
    petKey: input.petKey,
    requestId: crypto.randomUUID(),
    request: input.request,
    fetchImpl: input.fetchImpl,
    providerKey: input.providerKey,
    report: input.report,
    maxTokens: petChatLimits.personalityMaxTokens,
    messages: [
      {
        role: "system",
        content: "You write one short, concrete personality for a virtual pet. Reply with one plain-text sentence of at most 200 characters. No label, no quotation marks, no JSON.",
      },
      {
        role: "user",
        content: `Name: ${input.displayName}\nDescription: ${input.description.slice(0, 800)}`,
      },
    ],
  });
  const generatedText = generated.ok
    ? capTextBytes(generated.content.trim().replace(/\s+/g, " "), petChatLimits.personalityMaxChars)
    : "";
  if (!generatedText) return claim.data.personality;
  await input.service.schema("atum").rpc("pet_chat_personality_write", {
    p_owner: input.owner,
    p_pet_key: input.petKey,
    p_personality: generatedText,
  });
  return generatedText;
}

function chatReply(context: PetChatContext, messageId: string) {
  if (context.last_message_id !== messageId) return null;
  const recent = Array.isArray(context.recent) ? context.recent : [];
  const last = [...recent].reverse().find(turn => record(turn) && turn.role === "pet");
  return {
    reply: record(last) && typeof last.text === "string" ? last.text : "",
    action: parsePetAction(context.last_action),
  };
}

export function matrixPetChat(options: {
  service?: () => Service | null;
  fetchImpl?: typeof fetch;
  providerKey?: () => string | undefined;
  report?: MatrixDiagnostics;
}) {
  const service = options.service ?? createServiceRoleClient;
  const fetchImpl = options.fetchImpl ?? fetch;
  const providerKey = options.providerKey ?? (() => process.env.ATUM_MANAGED_OPENROUTER_API_KEY);
  const report = options.report ?? consoleDiagnostics;

  return async (owner: DomainIdentity, request: Request, resource: MatrixPetsResource): Promise<unknown> => {
    if (request.method !== "POST" || new URL(request.url).search || request.headers.has("cookie")
      || request.headers.has("x-atum-principal")) return desktopError(request, "invalid_request");
    const store = service();
    if (!store) return desktopError(request, "temporarily_unavailable");

    if (resource.action === "chat_history") {
      const body = await parseDesktopJson(request, ["ref"]);
      const ref = parsePetRef(body?.ref);
      if (!body || !ref) return desktopError(request, "invalid_request");
      const key = petKey(ref);
      const result = await store.schema("atum").rpc("pet_chat_context", { p_owner: owner.principal, p_pet_key: key });
      if (result.error) {
        if (result.error.message === "pet_not_found") {
          return desktopError(request, "not_found", { details: { reason: "pet_not_found" } });
        }
        return desktopError(request, "temporarily_unavailable");
      }
      const context = result.data as PetChatContext | null;
      if (!context || typeof context !== "object") return desktopError(request, "temporarily_unavailable");
      const house = ref.kind === "bundled" ? housePetPersonas[ref.slug] : null;
      return desktopJson({
        v: 1,
        pet_key: key,
        display_name: house?.displayName ?? text(context.display_name),
        personality: house?.personality ?? text(context.personality),
        memory_summary: text(context.memory_summary),
        recent: Array.isArray(context.recent) ? context.recent : [],
        messages_today: Number.isSafeInteger(context.messages_today) ? context.messages_today : 0,
        daily_cap: Number.isSafeInteger(context.daily_cap) ? context.daily_cap : petChatLimits.dailyCap,
      });
    }

    const body = await parseDesktopJson(request, ["ref", "message_id", "message", "locale"]);
    if (!body) return desktopError(request, "invalid_request");
    const ref = parsePetRef(body.ref);
    const messageId = typeof body.message_id === "string" && uuidPattern.test(body.message_id)
      ? body.message_id : null;
    const message = typeof body.message === "string" && [...body.message].length >= 1
      && [...body.message].length <= petChatLimits.messageMaxChars ? body.message : null;
    const locale = isPetChatLocale(body.locale) ? body.locale : null;
    if (!ref || !messageId || !message || !locale) return desktopError(request, "invalid_request");

    const limit = await consumeManagedReservation(store, owner.principal).catch(() => null);
    if (!limit) return desktopError(request, "temporarily_unavailable");
    if (!limit.allowed) {
      return desktopError(request, "rate_limited", { retryAfterMs: limit.retryAfterSeconds * 1000 });
    }

    const key = petKey(ref);
    const contextResult = await store.schema("atum").rpc("pet_chat_context", {
      p_owner: owner.principal,
      p_pet_key: key,
    });
    if (contextResult.error) {
      if (contextResult.error.message === "pet_not_found") {
        return desktopError(request, "not_found", { details: { reason: "pet_not_found" } });
      }
      return desktopError(request, "temporarily_unavailable");
    }
    const context = contextResult.data as PetChatContext | null;
    if (!context || typeof context !== "object") return desktopError(request, "temporarily_unavailable");

    const replayed = chatReply(context, messageId);
    if (replayed !== null) {
      return desktopJson({
        v: 1,
        reply: replayed.reply || fallbackReply(locale, text(context.display_name, "Your pet")),
        action: replayed.action,
        recent: Array.isArray(context.recent) ? context.recent : [],
        messages_today: Number.isSafeInteger(context.messages_today) ? context.messages_today : 0,
        daily_cap: Number.isSafeInteger(context.daily_cap) ? context.daily_cap : petChatLimits.dailyCap,
      });
    }

    const house = ref.kind === "bundled" ? housePetPersonas[ref.slug] : null;
    const displayName = house?.displayName ?? text(context.display_name, "Your pet");
    const species = house?.species ?? text(context.description, "small companion");
    if (!context.allowed) {
      return desktopJson({
        v: 1,
        reply: napReply(locale),
        action: { action: "sleep" },
        recent: Array.isArray(context.recent) ? context.recent : [],
        messages_today: Number(context.messages_today) || petChatLimits.dailyCap,
        daily_cap: petChatLimits.dailyCap,
      });
    }

    let personality = house?.personality ?? "";
    if (!house) {
      personality = await ensurePersonality({
        service: store,
        owner: owner.principal,
        request,
        fetchImpl,
        providerKey: providerKey(),
        report,
        petKey: key,
        displayName,
        description: species,
        stored: text(context.personality),
      });
    }

    const prompt = buildPetChatPrompt({
      displayName,
      species,
      personality,
      locale,
      memorySummary: text(context.memory_summary),
      recent: Array.isArray(context.recent) ? context.recent : [],
      message,
    });
    const turn = await petTurn({
      service: store,
      owner: owner.principal,
      petKey: key,
      requestId: messageId,
      messages: prompt.messages,
      maxTokens: petChatLimits.maxOutputTokens,
      request,
      fetchImpl,
      providerKey: providerKey(),
      report,
    });
    if (!turn.ok) {
      if (turn.error === "insufficient_protons") return desktopError(request, "insufficient_protons");
      if (turn.error === "matrix_denied") return desktopError(request, "forbidden");
      if (turn.error === "daily_limit") {
        return desktopJson({
          v: 1,
          reply: napReply(locale),
          action: { action: "sleep" },
          recent: Array.isArray(context.recent) ? context.recent : [],
          messages_today: petChatLimits.dailyCap,
          daily_cap: petChatLimits.dailyCap,
        });
      }
      const reply = fallbackReply(locale, displayName);
      const at = new Date().toISOString();
      return desktopJson({
        v: 1,
        reply,
        action: null,
        recent: [
          ...(Array.isArray(context.recent) ? context.recent.slice(-6) : []),
          { role: "user", text: message, at },
          { role: "pet", text: reply, at },
        ].slice(-petChatLimits.recentTurnsMax),
        messages_today: Number(context.messages_today) || 0,
        daily_cap: petChatLimits.dailyCap,
      });
    }

    const parsed = parsePetReply(turn.content);
    const reply = parsed.reply || fallbackReply(locale, displayName);
    const recorded = await store.schema("atum").rpc("pet_chat_record", {
      p_owner: owner.principal,
      p_pet_key: key,
      p_message_id: messageId,
      p_user: message,
      p_pet: reply,
      p_action: parsed.action,
      p_memory: parsed.memory,
    });
    if (recorded.error) {
      // The provider turn is already settled: the owner paid for this reply, so
      // it must reach them even when persistence fails. A daily-limit race is
      // the same case and never trades a paid reply for a nap or an error.
      return desktopJson({
        v: 1,
        reply,
        action: parsed.action,
        recent: Array.isArray(context.recent) ? context.recent : [],
        messages_today: recorded.error.message === "pet_daily_limit"
          ? petChatLimits.dailyCap
          : Number.isSafeInteger(context.messages_today) ? context.messages_today : 0,
        daily_cap: petChatLimits.dailyCap,
      });
    }
    const updated = recorded.data as PetChatContext | null;
    return desktopJson({
      v: 1,
      reply,
      action: parsed.action,
      recent: updated && Array.isArray(updated.recent) ? updated.recent : [],
      messages_today: updated && Number.isSafeInteger(updated.messages_today) ? updated.messages_today : 0,
      daily_cap: updated && Number.isSafeInteger(updated.daily_cap) ? updated.daily_cap : petChatLimits.dailyCap,
    });
  };
}
