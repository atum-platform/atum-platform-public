import "server-only";

import { createHash } from "node:crypto";
import { Buffer } from "node:buffer";

import { beginProviderCall } from "@/lib/provider-connection-inflight";
import {
  OPENCODE_GO_ENDPOINT, SUBSCRIPTION_REQUEST_BYTE_LIMIT, SUBSCRIPTION_TIMEOUT_MS,
  parseSubscriptionChatRequest, projectSubscriptionResponse, readSubscriptionResponseBody,
  subscriptionThinkingBody,
} from "@/lib/provider-connection-edge";
import { openProviderKey, providerCustody } from "@/lib/provider-connection-custody";
import { consumeProviderConnectionEdge } from "@/lib/rate-limit";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const maxDuration = 180;

const noStore = { "cache-control": "no-store, max-age=0" };
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const TOKEN = /^[A-Za-z0-9_-]{43}$/u;
const MODEL = /^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/u;

function report(state: string, fields: Record<string, string | number | boolean> = {}) {
  try { console.info(`atum_subscription_turn state=${state}${Object.entries(fields)
    .map(([key, value]) => ` ${key}=${String(value).replace(/[^A-Za-z0-9_.:-]/gu, "_")}`).join("")}`); } catch { /* diagnostics never change the outcome */ }
}

function closed(status: number, error: string, details?: Record<string, unknown>, extra?: Record<string, string>) {
  return new Response(JSON.stringify({ error, ...(details ? { details } : {}) }), {
    status, headers: { ...noStore, ...(extra ?? {}) },
  });
}

interface AuthorizedGrant {
  owner: string; agent: string; invocation: string; provider: "opencode_go"; model: string;
  effort: string; connectionRevision: number; contextBudget: number; outputBudget: number;
}

function grant(value: unknown): AuthorizedGrant | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const row = value as Record<string, unknown>;
  if (row.state !== "active" || row.provider !== "opencode_go" || typeof row.owner !== "string"
    || !UUID.test(row.owner) || typeof row.agent !== "string" || !UUID.test(row.agent)
    || typeof row.invocation !== "string" || !UUID.test(row.invocation)
    || typeof row.model !== "string" || !MODEL.test(row.model)
    || !["low", "medium", "high"].includes(String(row.effort))
    || !Number.isSafeInteger(row.connectionRevision) || Number(row.connectionRevision) < 1
    || !Number.isSafeInteger(row.contextBudget) || Number(row.contextBudget) < 1
    || !Number.isSafeInteger(row.outputBudget) || Number(row.outputBudget) < 1) return null;
  return row as unknown as AuthorizedGrant;
}

function refusalReason(value: unknown): string {
  if (!value || typeof value !== "object" || Array.isArray(value)) return "unavailable";
  const reason = (value as Record<string, unknown>).reason;
  return ["connection_revoked", "grant_revoked", "grant_expired", "grant_exhausted", "not_connected",
    "not_subscription"].includes(String(reason)) ? String(reason) : "unavailable";
}

/**
 * The subscription edge. A cloud sandbox presents only the turn-scoped opaque grant token; this
 * route resolves the owner's sealed OpenCode Go key, spends exactly one upstream call, and returns
 * a projected OpenAI-compatible answer. No Proton hold, settlement or fallback exists on this path.
 */
export async function POST(request: Request) {
  const started = performance.now();
  const service = createServiceRoleClient();
  if (!service) return closed(503, "subscription_unavailable", { reason: "unavailable" });
  const authorization = request.headers.get("authorization") ?? "";
  const token = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
  if (!TOKEN.test(token)) { report("refused", { reason: "unauthenticated" }); return closed(401, "subscription_unauthenticated"); }
  const atum = service.schema("atum") as any;
  const digest = createHash("sha256").update(token, "utf8").digest("hex");
  const { data: authorized, error: authorizationError } = await atum.rpc("provider_connection_edge_authorize", {
    p_token_digest: digest,
  });
  if (authorizationError) {
    report("failed", { reason: "authorization_unavailable", ms: Math.round(performance.now() - started) });
    return closed(503, "subscription_unavailable", { reason: "unavailable" });
  }
  const grantValue = grant(authorized);
  if (!grantValue) {
    const reason = refusalReason(authorized);
    report("refused", { reason, model: String(authorized?.model ?? "").slice(0, 64) });
    return closed(403, "subscription_unavailable", { reason });
  }
  // The request is validated before any credential is touched: a malformed body never resolves the
  // sealed key, and an owner-wide limiter bounds what a replayed turn token can spend.
  let limit;
  try { limit = await consumeProviderConnectionEdge(service, grantValue.owner); } catch { limit = null; }
  if (!limit) {
    report("failed", { reason: "rate_limit_unavailable", model: grantValue.model });
    return closed(503, "subscription_unavailable", { reason: "unavailable" });
  }
  if (!limit.allowed) {
    report("refused", { reason: "edge_rate_limited", model: grantValue.model });
    return closed(429, "subscription_rate_limited", undefined,
      { "retry-after": String(limit.retryAfterSeconds) });
  }
  if (request.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase() !== "application/json") {
    return closed(400, "invalid_subscription_request");
  }
  let source: string;
  try { source = await request.text(); } catch { return closed(400, "invalid_subscription_request"); }
  if (Buffer.byteLength(source, "utf8") > SUBSCRIPTION_REQUEST_BYTE_LIMIT) {
    return closed(413, "subscription_request_too_large");
  }
  let supplied: unknown;
  try { supplied = JSON.parse(source); } catch { supplied = null; }
  const parsed = parseSubscriptionChatRequest(supplied, grantValue.model, grantValue.outputBudget);
  if (!parsed) return closed(400, "invalid_subscription_request");

  const custody = providerCustody();
  if (!custody) {
    report("failed", { reason: "custody_unavailable", model: grantValue.model });
    return closed(503, "subscription_unavailable", { reason: "unavailable" });
  }
  const { data: resolved, error: resolveError } = await atum.rpc("provider_connection_resolve", {
    p_owner: grantValue.owner, p_provider: grantValue.provider,
  });
  if (resolveError || !resolved || resolved.state !== "connected"
    || !Number.isSafeInteger(resolved.revision) || resolved.revision !== grantValue.connectionRevision
    || typeof resolved.secretCiphertext !== "string") {
    report("refused", { reason: "connection_revoked", model: grantValue.model });
    return closed(403, "subscription_unavailable", { reason: "connection_revoked" });
  }
  let providerKey: string;
  try {
    providerKey = openProviderKey(resolved.secretCiphertext, custody, grantValue.provider, grantValue.owner);
  } catch {
    report("failed", { reason: "custody_open_failed", model: grantValue.model });
    return closed(503, "subscription_unavailable", { reason: "unavailable" });
  }

  const { reasoning_effort: effort, thinking, ...requested } = parsed;
  const upstreamBody = {
    ...requested,
    model: grantValue.model,
    stream: false,
    max_tokens: Math.min(
      typeof requested.max_tokens === "number" ? requested.max_tokens : grantValue.outputBudget,
      grantValue.outputBudget,
    ),
    ...subscriptionThinkingBody(grantValue.model, effort, thinking),
  };
  const call = beginProviderCall(grantValue.owner, grantValue.provider);
  try {
    let upstream: Response;
    try {
      upstream = await fetch(OPENCODE_GO_ENDPOINT, {
        method: "POST",
        headers: { authorization: `Bearer ${providerKey}`, "content-type": "application/json" },
        body: JSON.stringify(upstreamBody),
        redirect: "error",
        signal: AbortSignal.any([AbortSignal.timeout(SUBSCRIPTION_TIMEOUT_MS), call.signal]),
      });
    } catch (error) {
      if (call.signal.aborted) {
        report("refused", { reason: "subscription_revoked", model: grantValue.model });
        return closed(409, "subscription_revoked", { reason: "connection_revoked" });
      }
      if ((error as { name?: string })?.name === "TimeoutError") {
        report("failed", { reason: "timeout", model: grantValue.model, ms: Math.round(performance.now() - started) });
        return closed(504, "subscription_timeout", undefined, { "retry-after": "1" });
      }
      report("failed", { reason: "transport", model: grantValue.model, ms: Math.round(performance.now() - started) });
      return closed(502, "subscription_unavailable", { reason: "provider_unavailable" }, { "retry-after": "1" });
    }
    if (!upstream.ok) {
      const retryable = upstream.status === 429;
      const retryAfter = upstream.headers.get("retry-after");
      await upstream.body?.cancel().catch(() => {});
      if (upstream.status === 429) {
        report("refused", { reason: "rate_limited", model: grantValue.model, provider: "opencode_go" });
        return closed(429, "subscription_rate_limited", undefined,
          { "retry-after": retryAfter && /^\d+$/u.test(retryAfter) ? retryAfter : "1" });
      }
      const rejected = upstream.status === 401 || upstream.status === 403;
      report("failed", { reason: rejected ? "provider_auth" : `http_${upstream.status}`, model: grantValue.model });
      return closed(502, rejected ? "subscription_rejected" : "subscription_unavailable",
        rejected ? { reason: "provider_auth" } : { reason: "provider_unavailable" },
        retryable ? { "retry-after": "1" } : undefined);
    }
    const body = await readSubscriptionResponseBody(upstream);
    if (!body.ok) {
      await upstream.body?.cancel().catch(() => {});
      if (call.signal.aborted) {
        report("refused", { reason: "subscription_revoked", model: grantValue.model });
        return closed(409, "subscription_revoked", { reason: "connection_revoked" });
      }
      report("failed", { reason: body.reason === "too_large" ? "response_too_large" : "body_interrupted",
        model: grantValue.model });
      return closed(502, "subscription_response_invalid");
    }
    let providerResponse: unknown;
    try { providerResponse = JSON.parse(body.text); } catch { providerResponse = null; }
    const projected = projectSubscriptionResponse(providerResponse, grantValue.model);
    if (!projected) {
      report("failed", { reason: "response_invalid", model: grantValue.model });
      return closed(502, "subscription_response_invalid");
    }
    report("ok", { model: grantValue.model, ms: Math.round(performance.now() - started) });
    return new Response(JSON.stringify(projected), { status: 200, headers: noStore });
  } finally {
    // The registration covers the whole upstream exchange, including a bounded body read, so a
    // revoke aborts this process's call rather than waiting for the timeout.
    call.release();
  }
}

/** A failed disconnect must never leave a route that could be mistaken for a live subscription. */
export async function GET() {
  return closed(405, "method_not_allowed");
}
