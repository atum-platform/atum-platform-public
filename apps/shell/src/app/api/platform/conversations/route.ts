import "server-only";

import {
  ConversationCreationRequestSchema,
  ConversationProviderErrorResponseSchema,
} from "@atum/protocol";
import { NextResponse } from "next/server";

import { authenticateDatabaseInboundApp } from "@/lib/app-credential-auth";
import {
  conversationCreationResponse,
  conversationRequestFingerprint,
  type ProviderRpcResult,
} from "@/lib/conversation-provider";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

function providerError(
  code: string,
  status: number,
  extra: Record<string, unknown> = {},
  headers?: HeadersInit,
) {
  const body = ConversationProviderErrorResponseSchema.parse({
    error: { code, retryable: code === "rate_limited" || code === "conversation_unavailable", ...extra },
  });
  return NextResponse.json(body, headers ? { status, headers } : { status });
}

export async function POST(request: Request) {
  const service = createServiceRoleClient();
  if (!service) return providerError("conversation_unavailable", 503);

  const bearer = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1]?.trim() ?? "";
  const app = await authenticateDatabaseInboundApp(service, bearer);
  if (!app) return providerError("unauthorized", 401);
  if (!app.scopes.includes("conversations.write")) {
    return providerError("insufficient_scope", 403);
  }
  if (process.env.ATUM_CONVERSATION_PROVIDER_ENABLED !== "true") {
    return providerError("conversation_unavailable", 503);
  }

  const json = await request.json().catch(() => null);
  if (json && typeof json === "object" && !Array.isArray(json) && "protocol" in json && json.protocol !== 0) {
    return providerError("unsupported_protocol_version", 400);
  }
  const parsed = ConversationCreationRequestSchema.safeParse(json);
  if (!parsed.success) {
    return providerError("invalid_request", 400, { fields: parsed.error.flatten().fieldErrors });
  }

  const fingerprint = conversationRequestFingerprint(app.appUuid, parsed.data);
  const [firstParticipant, secondParticipant] = parsed.data.participants;
  const { data, error } = await service.schema("atum").rpc("create_provider_anonymous_conversation", {
    source_app_id: app.appUuid,
    source_credential_id: app.credentialId,
    request_idempotency_key: parsed.data.idempotency_key,
    request_external_ref_type: parsed.data.external_ref.type,
    request_external_ref_id: parsed.data.external_ref.id,
    first_user: firstParticipant!.user_id,
    second_user: secondParticipant!.user_id,
    request_policy_id: parsed.data.policy_id,
    request_occurred_at: parsed.data.metadata.occurred_at,
    request_fingerprint: fingerprint,
  });
  const result = (Array.isArray(data) ? data[0] : data) as ProviderRpcResult | null;
  if (error || !result) return providerError("conversation_unavailable", 503);

  if (result.result_status === "created" || result.result_status === "replayed") {
    try {
      return NextResponse.json(
        conversationCreationResponse(parsed.data, result),
        { status: result.result_status === "created" ? 201 : 200 },
      );
    } catch {
      return providerError("conversation_unavailable", 503);
    }
  }
  if (result.result_status === "rate_limited") {
    const retryAfter = Math.max(1, Math.min(result.result_retry_after_seconds ?? 1, 86_400));
    return providerError(
      "rate_limited",
      429,
      { retry_after_seconds: retryAfter },
      { "retry-after": String(retryAfter) },
    );
  }
  const errors: Record<string, { status: number }> = {
    invalid_request: { status: 400 },
    policy_not_allowed: { status: 403 },
    participant_not_authorized: { status: 403 },
    participant_unavailable: { status: 409 },
    idempotency_conflict: { status: 409 },
    external_reference_conflict: { status: 409 },
    conversation_unavailable: { status: 503 },
  };
  const mapped = errors[result.result_status];
  return mapped
    ? providerError(result.result_status, mapped.status)
    : providerError("conversation_unavailable", 503);
}
