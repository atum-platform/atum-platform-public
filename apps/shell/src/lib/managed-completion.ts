import { authorizeExecutionReservation, reserveManagedExecution } from "@/lib/managed-execution-model";
import "server-only";

import { Buffer } from "node:buffer";
import { createHash } from "node:crypto";
import { createClient } from "@supabase/supabase-js";
import { NextResponse } from "next/server";

import { authorizeDesktop } from "@/lib/desktop-http";
import { readBoundedText } from "@/lib/http-body";
import { NO_STORE_MAX_AGE_HEADERS as noStore, UUID_V18_RE as uuid } from "@/lib/http-guards";
import {
  completesManagedRun, hasManagedProviderError, isManagedProvider, isWorkspaceRestrictedOpenRouterAttempt, managedChatEndpoint,
  managedRequestByteLimit, managedThinkingBody, managedOpenRouterRouting, managedWorkspaceRestrictedThinkingBody,
  parseManagedChatRequest, providerUsageEvidence, projectManagedResponse,
} from "@/lib/managed-model-edge";
import { getSupabaseConfig } from "@/lib/supabase/config";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { applyManagedTraining, ManagedTrainingError, managedExecutionErrorStatus } from "@/lib/managed-training";

export const runtime = "nodejs";
export const maxDuration = 180;

const cleanProviderRejections = new Set([400, 401, 403, 404, 422, 429]);

function authorityFailure(message: string | undefined, phase: "claim" | "dispatch") {
  const mapping: Record<string, { error: string; status: number }> = {
    authentication_required: { error: "authentication_expired", status: 401 },
    owner_managed_kill_switch: { error: "managed_model_disabled", status: 503 },
    owner_managed_denied: { error: "denied", status: 403 },
    owner_managed_claim_denied: { error: "denied", status: 403 },
    owner_managed_claim_revoked: { error: "claim_revoked", status: 409 },
    owner_managed_claim_replayed: { error: "claim_replayed", status: 409 },
    owner_managed_claim_expired: { error: "claim_expired", status: 409 },
    owner_managed_reservation_invalid: { error: "reservation_invalid", status: 409 },
    owner_managed_provider_limit_exceeded: { error: "managed_request_too_large", status: 413 },
    insufficient_protons: { error: "insufficient_protons", status: 402 },
    managed_request_conflict: { error: "managed_request_conflict", status: 409 },
    managed_request_cancelled: { error: "managed_request_cancelled", status: 409 },
    proton_hold_required: { error: "managed_dispatch_rejected", status: 409 },
    funding_required: { error: "funding_required", status: 403 },
    model_reserved: { error: "model_reserved", status: 403 },
  };
  return mapping[message ?? ""] ?? {
    error: phase === "claim" ? "managed_claim_rejected" : "managed_dispatch_rejected",
    status: 409,
  };
}

function cleanProviderError(status: number, body: string, gateway: boolean) {
  if (!cleanProviderRejections.has(status) && !(gateway && status === 402)) return false;
  try {
    const parsed = JSON.parse(body);
    return !!parsed && typeof parsed === "object" && !Array.isArray(parsed)
      && (!gateway || (!!parsed.error && typeof parsed.error === "object" && !parsed.usage && !parsed.choices));
  } catch {
    return false;
  }
}

async function markPending(atum: any, reservationId: string, reason: string) {
  try {
    const { error } = await atum.rpc("mark_owner_managed_reconciliation", {
      target_reservation_id: reservationId,
      reason,
    });
    return !error;
  } catch {
    // The committed hold remains nonspendable even if the explicit state
    // transition is temporarily unavailable.
    return false;
  }
}

type TerminalOutcome = "released" | "settled" | "unresolved";

async function finalizeKnownTerminal(
  atum: any,
  reservationId: string,
  subjectId: string,
  reason: string,
): Promise<TerminalOutcome> {
  try {
    const { data, error } = await atum.rpc("finalize_owner_managed_unbilled_reservation", {
      target_reservation_id: reservationId,
      target_subject_id: subjectId,
      reason,
    });
    if (error) return "unresolved";
    if (data?.state !== "settlement_required") {
      return data?.state === "released" || data?.state === "settled" ? data.state : "unresolved";
    }
    const { data: settlement, error: settlementError } = await atum.rpc(
      "settle_owner_managed_provider_run",
      { target_reservation_id: reservationId },
    );
    if (settlementError || settlement?.state !== "settled") {
      if (settlementError) {
        await markPending(atum, reservationId, "settlement_rpc_failed_during_terminal_recovery");
      }
      return "unresolved";
    }
    return "settled";
  } catch {
    return "unresolved";
  }
}

export function providerRetryAfter(value: string | null, now = Date.now()) {
  const seconds = value && /^\d+$/.test(value) ? Number(value)
    : value ? Math.ceil((Date.parse(value) - now) / 1000) : 1;
  return Number.isSafeInteger(seconds) ? Math.max(1, seconds) : 1;
}

async function retryEvidenceWrite(write: () => Promise<{ error: unknown }>) {
  let result: { error: unknown } = { error: new Error("evidence_unavailable") };
  for (let attempt = 0; attempt < 3; attempt++) {
    try { result = await write(); } catch (error) { result = { error }; }
    if (!result.error) return result;
    const code = (result.error as { code?: unknown })?.code;
    if (typeof code === "string" && !/^(08|40|53|57)/.test(code)) return result;
    if (attempt < 2) await new Promise(resolve => setTimeout(resolve, 25 * 2 ** attempt));
  }
  return result;
}

type ManagedActor = { userId: string };

/**
 * One managed provider turn. The public completions route and the pet chat
 * route share this exact body so hold, evidence, settlement and replay never
 * fork. A caller that already authenticated may pass the actor so the inner
 * call does not validate the same bearer twice.
 */
export async function runManagedChat(request: Request, actor?: ManagedActor): Promise<Response> {
  const authorization = actor
    ? { userId: actor.userId }
    : await authorizeDesktop(request);
  if ("response" in authorization) return authorization.response;
  const config = getSupabaseConfig();
  const service = createServiceRoleClient();
  if (!config || !service) return NextResponse.json({ error: "managed_model_unavailable" }, { status: 503, headers: noStore });

  const reservationId = request.headers.get("x-atum-reservation-id") ?? "";
  const claimId = request.headers.get("x-atum-claim-id");
  const requestId = request.headers.get("x-atum-request-id") ?? "";
  if (!uuid.test(reservationId) || !uuid.test(requestId) || (claimId !== null && !uuid.test(claimId))) {
    return NextResponse.json({ error: "invalid_managed_authority" }, { status: 400, headers: noStore });
  }
  const source = await readBoundedText(request, managedRequestByteLimit).catch(() => null);
  if (source === null) {
    await finalizeKnownTerminal(
      service.schema("atum") as any,
      reservationId,
      authorization.userId,
      "managed_request_too_large_before_dispatch",
    );
    return NextResponse.json({ error: "managed_request_too_large" }, { status: 413, headers: noStore });
  }
  let supplied: unknown;
  try { supplied = JSON.parse(source); } catch { supplied = null; }
  let parsed = parseManagedChatRequest(supplied);
  if (!parsed) {
    await finalizeKnownTerminal(
      service.schema("atum") as any,
      reservationId,
      authorization.userId,
      "invalid_managed_request_before_dispatch",
    );
    return NextResponse.json({ error: "invalid_managed_request" }, { status: 400, headers: noStore });
  }
  let requestedAlias = String(parsed.model);

  const atum = service.schema("atum") as any;
  // Check current entitlement before replay too. Private instruction bytes
  // enter the spend estimate and pinned request digest before any dispatch.
  try {
    requestedAlias = await authorizeExecutionReservation(atum, authorization.userId, request, reservationId, requestedAlias);
    parsed = { ...parsed, model: requestedAlias };
    parsed = await applyManagedTraining(atum, authorization.userId, request, parsed as { messages: any[]; [key: string]: any });
  } catch (error) {
    const code = error instanceof ManagedTrainingError ? error.message : "training_unavailable";
    await finalizeKnownTerminal(atum, reservationId, authorization.userId, "execution_authority_rejected_before_dispatch");
    return NextResponse.json({ error: code }, { status: managedExecutionErrorStatus(code), headers: noStore });
  }
  const providerSource = JSON.stringify(parsed);
  if (Buffer.byteLength(providerSource, "utf8") > managedRequestByteLimit) {
    await finalizeKnownTerminal(atum, reservationId, authorization.userId, "trained_request_too_large_before_dispatch");
    return NextResponse.json({ error: "managed_request_too_large" }, { status: 413, headers: noStore });
  }
  const { data: attempt, error: attemptError } = await atum.rpc("authorize_managed_request", {
    target_request_id: requestId,
    target_reservation_id: reservationId,
    target_subject_id: authorization.userId,
    target_request_bytes: Buffer.byteLength(providerSource, "utf8"),
    target_request_sha256: createHash("sha256").update(providerSource)
      .update(JSON.stringify([
        request.headers.get("x-atum-workspace-protected") === "1",
        request.headers.get("x-atum-assistant-identity-id"),
        request.headers.get("x-atum-conversation-id"),
        request.headers.get("x-atum-training-task-id"),
      ])).digest("hex"),
    target_claim_id: claimId,
  });
  if (!attemptError && attempt?.state === "replayed") {
    return NextResponse.json(attempt.body, { status: 200, headers: { ...noStore, ...attempt.headers } });
  }
  if (!attemptError && ["queued", "in_progress", "outcome_unknown", "cancelled", "retry_exhausted", "response_expired"].includes(attempt?.state)) {
    const queued = attempt.state === "queued";
    const retryable = queued || attempt.state === "in_progress";
    const error = queued ? "managed_capacity_wait"
      : attempt.state === "in_progress" ? "managed_request_in_progress"
      : attempt.state === "cancelled" ? "managed_request_cancelled"
      : attempt.state === "response_expired" ? "managed_response_expired"
      : attempt.state === "retry_exhausted" ? "managed_retry_exhausted" : "managed_request_outcome_unknown";
    return NextResponse.json({ error, retryable }, {
      status: queued ? 429 : 409,
      headers: { ...noStore, ...(retryable ? { "retry-after": "1" } : {}) },
    });
  }
  if (attemptError || !attempt?.attempt_id) {
    const exhausted = attemptError?.message === "insufficient_protons";
    const outcome = await finalizeKnownTerminal(
      atum,
      reservationId,
      authorization.userId,
      attemptError?.message === "owner_managed_provider_limit_exceeded"
        ? "request_size_limit_reached"
        : exhausted
          ? "insufficient_protons_during_turn"
          : "dispatch_rejected_before_provider_call",
    );
    const failure = authorityFailure(attemptError?.message, "dispatch");
    // Exhaustion is an unsent-prompt failure only when the reservation was
    // released with nothing billed. Settled calls, or a sibling call still in
    // flight on the same reservation, mean the turn has partially run, so the
    // client must not treat the prompt as unsent and retry it.
    const error = exhausted && outcome !== "released" ? "insufficient_protons_mid_turn" : failure.error;
    return NextResponse.json({ error }, { status: failure.status, headers: noStore });
  }
  // Every authorized call slides the reservation expiry; tell the local proxy
  // so a long tool turn does not abandon its reservation on the client side.
  const turnHeaders: Record<string, string> = typeof attempt.expires_at === "string"
    ? { "x-atum-reservation-expires-at": attempt.expires_at }
    : {};
  if (attempt.access_alias !== requestedAlias || !isManagedProvider(attempt.provider)) {
    const { error: voidError } = await atum.rpc("void_owner_managed_provider_attempt", {
      target_attempt_id: attempt.attempt_id,
      reason: "alias_or_provider_mismatch_unbilled",
    });
    if (voidError) await markPending(atum, reservationId, "provider_attempt_void_failed");
    else await finalizeKnownTerminal(
      atum, reservationId, authorization.userId, "alias_or_provider_mismatch_unbilled",
    );
    return NextResponse.json({ error: "managed_dispatch_rejected" }, { status: 409, headers: noStore });
  }

  const providerKey = {
    deepseek: process.env.ATUM_MANAGED_DEEPSEEK_API_KEY,
    moonshot: process.env.ATUM_MANAGED_MOONSHOT_API_KEY,
    openrouter: process.env.ATUM_MANAGED_OPENROUTER_API_KEY,
  }[attempt.provider as "deepseek" | "moonshot" | "openrouter"];
  const routing = attempt.provider === "openrouter" ? managedOpenRouterRouting(attempt) : {};
  const workspaceRestricted = isWorkspaceRestrictedOpenRouterAttempt(attempt);
  // Required BEFORE dispatch: a response header cannot undo an unsafe transfer.
  // This flag only tightens the immutable server-owned reservation route.
  if (request.headers.get("x-atum-workspace-protected") === "1" && !workspaceRestricted) {
    const { error: voidError } = await atum.rpc("void_owner_managed_provider_attempt", {
      target_attempt_id: attempt.attempt_id,
      reason: "workspace_route_required_unbilled",
    });
    if (voidError) await markPending(atum, reservationId, "provider_attempt_void_failed");
    else await finalizeKnownTerminal(atum, reservationId, authorization.userId, "workspace_route_required_unbilled");
    return NextResponse.json({ error: "workspace_route_required" }, { status: 409, headers: noStore });
  }
  if (!providerKey || !routing) {
    const { error: voidError } = await atum.rpc("void_owner_managed_provider_attempt", {
      target_attempt_id: attempt.attempt_id,
      reason: "provider_credentials_unavailable_unbilled",
    });
    if (voidError) await markPending(atum, reservationId, "provider_attempt_void_failed");
    else await finalizeKnownTerminal(
      atum, reservationId, authorization.userId, "provider_credentials_unavailable_unbilled",
    );
    return NextResponse.json({ error: "managed_model_unavailable" }, { status: 503, headers: noStore });
  }

  const requestedOutput = typeof parsed.max_tokens === "number" ? parsed.max_tokens : attempt.max_output_tokens;
  // The client's own thinking fields never reach an upstream: they are dropped
  // here and re-emitted in the shape this provider accepts.
  const { reasoning_effort: requestedEffort, thinking: requestedThinking, ...requestedBody } = parsed;
  const upstreamBody = {
    ...requestedBody,
    model: attempt.provider_model,
    stream: false,
    max_tokens: Math.min(requestedOutput, attempt.max_output_tokens),
    ...(workspaceRestricted
      ? managedWorkspaceRestrictedThinkingBody(requestedThinking)
      : managedThinkingBody(attempt.provider, requestedEffort, requestedThinking)),
    ...routing,
  };
  let upstream: Response;
  try {
    upstream = await fetch(managedChatEndpoint(attempt.provider), {
      method: "POST",
      headers: { authorization: `Bearer ${providerKey}`, "content-type": "application/json" },
      body: JSON.stringify(upstreamBody),
      redirect: "error",
      signal: AbortSignal.timeout(120_000),
    });
  } catch {
    await markPending(atum, reservationId, "provider_transport_failed_after_dispatch");
    return NextResponse.json({ error: "managed_request_outcome_unknown", retryable: false }, { status: 409, headers: noStore });
  }
  let responseText: string;
  try { responseText = await upstream.text(); } catch {
    await markPending(atum, reservationId, "provider_body_interrupted_after_dispatch");
    return NextResponse.json({ error: "managed_request_outcome_unknown", retryable: false }, { status: 409, headers: noStore });
  }
  if (!upstream.ok) {
    if (cleanProviderError(upstream.status, responseText, attempt.provider === "openrouter")) {
      const { error: voidError } = await atum.rpc("void_owner_managed_provider_attempt", {
        target_attempt_id: attempt.attempt_id,
        reason: `provider_http_${upstream.status}_unbilled`,
      });
      if (voidError) {
        await markPending(atum, reservationId, "provider_attempt_void_failed");
        return NextResponse.json({ error: "provider_attempt_void_failed" }, { status: 503, headers: noStore });
      }
      if (upstream.status === 429) {
        // The rejected attempt is durably voided. Reusing this logical request
        // may create a fresh attempt; an ambiguous 5xx never takes this path.
        const retryAfter = providerRetryAfter(upstream.headers.get("retry-after"));
        return NextResponse.json({ error: "provider_rate_limited", retryable: true }, {
          status: 429, headers: { ...noStore, ...turnHeaders, "retry-after": String(retryAfter) },
        });
      }
      await finalizeKnownTerminal(
        atum,
        reservationId,
        authorization.userId,
        `provider_http_${upstream.status}_unbilled`,
      );
      const providerError = upstream.status === 429 ? "provider_rate_limited"
        : upstream.status === 401 || upstream.status === 403 ? "provider_authentication_failed"
        : "provider_request_rejected";
      return NextResponse.json({ error: providerError }, {
        status: upstream.status === 429 ? 429 : 502, headers: noStore,
      });
    }
    await markPending(atum, reservationId, `provider_http_${upstream.status}_after_dispatch`);
    return NextResponse.json({ error: "provider_unavailable" }, { status: 502, headers: noStore });
  }
  let providerResponse: unknown;
  try { providerResponse = JSON.parse(responseText); } catch { providerResponse = null; }
  const usage = providerUsageEvidence(providerResponse, attempt.provider_model, attempt.provider);
  if (!usage) {
    await markPending(atum, reservationId, "provider_usage_missing_or_invalid");
    return NextResponse.json({ error: "provider_usage_invalid" }, { status: 502, headers: noStore });
  }
  const { error: usageError } = await retryEvidenceWrite(() => atum.rpc("record_owner_managed_provider_usage", {
    target_attempt_id: attempt.attempt_id,
    payload: usage,
  }));
  if (usageError) {
    await markPending(atum, reservationId, "provider_usage_persistence_failed");
    return NextResponse.json({ error: "usage_persistence_failed" }, { status: 503, headers: noStore });
  }
  if (hasManagedProviderError(providerResponse)) {
    await markPending(atum, reservationId, "provider_error_with_recorded_usage");
    return NextResponse.json({ error: "provider_unavailable" }, { status: 502, headers: noStore });
  }
  const responseHeaders: Record<string, string> = {
    ...turnHeaders, ...(workspaceRestricted ? { "x-atum-workspace-source-route": "1" } : {}),
  };
  if (completesManagedRun(providerResponse)) {
    const { data: settlement, error: settlementError } = await atum.rpc("settle_owner_managed_provider_run", {
      target_reservation_id: reservationId,
    });
    if (settlementError || settlement?.state !== "settled") {
      if (settlementError) await markPending(atum, reservationId, "settlement_rpc_failed_after_usage_persisted");
      responseHeaders["x-atum-settlement-state"] = "pending";
    }
  }
  const projected = projectManagedResponse(providerResponse, requestedAlias, attempt.provider);
  // Only the public provider result is cached. Private instructions stay in
  // the protected server payload, never in this recovery envelope.
  await retryEvidenceWrite(() => atum.rpc("record_managed_response", {
    target_request_id: requestId, target_subject_id: authorization.userId,
    target_attempt_id: attempt.attempt_id, response_body: projected, response_headers: responseHeaders,
  }));
  return NextResponse.json(projected, { status: 200, headers: { ...noStore, ...responseHeaders } });
}

export type ManagedReservation = {
  reservation_id: string;
  claim_id: string;
  state?: string;
  [key: string]: unknown;
};

function reservationFailure(code: string) {
  const status = code === "insufficient_protons" ? 402
    : code === "authentication_expired" ? 401
    : code === "denied" || code === "funding_required" || code === "model_reserved" ? 403
    : code === "managed_request_cancelled" || code === "managed_request_conflict" ? 409
    : code === "rate_limited" ? 429
    : 503;
  return NextResponse.json({ error: code }, { status, headers: noStore });
}

/**
 * Reserve one standard managed turn (no execution-context headers). This is the
 * exact branch the desktop's local proxy uses; the shared-group branch stays in
 * its own route because it carries a device credential and job lease.
 */
export async function reserveManagedTurn(input: {
  service: NonNullable<ReturnType<typeof createServiceRoleClient>>;
  request: Request;
  userId: string;
  token: string;
  alias: string;
  requestId: string;
}): Promise<{ response?: Response; data?: ManagedReservation }> {
  let result: { data: any; error: { message: string; code?: string } | null } | null = null;
  try {
    result = await reserveManagedExecution(
      input.service.schema("atum") as any,
      input.userId,
      input.request,
      input.alias,
      input.requestId,
    );
  } catch (error) {
    const code = error instanceof ManagedTrainingError ? error.message : "training_unavailable";
    return { response: NextResponse.json({ error: code }, {
      status: managedExecutionErrorStatus(code), headers: noStore,
    }) };
  }
  if (!result) {
    const config = getSupabaseConfig();
    if (!config) return { response: reservationFailure("managed_model_unavailable") };
    const bearer = createClient(config.url, config.anonKey, {
      auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
      global: { headers: { Authorization: `Bearer ${input.token}` } },
    });
    result = await (bearer.schema("atum") as any).rpc("reserve_managed_turn", {
      target_access_alias: input.alias,
      target_request_id: input.requestId,
    });
  }
  if (!result) return { response: reservationFailure("managed_model_unavailable") };
  const { data, error } = result;
  if (error) {
    const code = error.message === "insufficient_protons" ? "insufficient_protons"
      : error.message === "authentication_required" ? "authentication_expired"
      : error.message === "owner_managed_kill_switch" ? "managed_model_disabled"
      : error.message === "owner_managed_denied" ? "denied"
      : error.message === "managed_request_cancelled" || error.message === "managed_request_conflict" ? error.message
      : error.message === "funding_required" || error.message === "model_reserved" ? error.message
      : error.code === "42501" || error.code === "28000" ? "denied"
      : "managed_model_unavailable";
    return { response: reservationFailure(code) };
  }
  if (data?.state === "reconciliation_pending") {
    return { response: NextResponse.json({ error: "reconciliation_pending" }, { status: 409, headers: noStore }) };
  }
  return { data: data as ManagedReservation };
}
