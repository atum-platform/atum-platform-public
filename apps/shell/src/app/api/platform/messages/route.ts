import "server-only";

import { NextResponse } from "next/server";
import { authenticateInboundApp } from "@/lib/app-credential-auth";
import { consumeSpecialistMessage } from "@/lib/rate-limit";
import { getSpecialistConfig } from "@/lib/specialists/config";
import { postPlatformSpecialistText } from "@/lib/specialists/persist";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

type ProgressPayload = {
  label: string;
  detail?: string;
  state: "running" | "done" | "failed";
  progress_id: string;
};

type MessageRequest = {
  userId: string;
  conversationId: string | null;
  specialist: string;
  content: string;
  kind: "text" | "progress";
  payload: ProgressPayload | null;
};

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function parseProgressPayload(value: unknown): ProgressPayload | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const payload = value as Record<string, unknown>;
  const label = typeof payload.label === "string" ? payload.label.trim() : "";
  const detail = typeof payload.detail === "string" ? payload.detail.trim() : undefined;
  const progressId = typeof payload.progress_id === "string" ? payload.progress_id.trim() : "";
  if (!label || label.length > 200 || !progressId || progressId.length > 128) return null;
  if (detail !== undefined && (!detail || detail.length > 2_000)) return null;
  if (payload.state !== "running" && payload.state !== "done" && payload.state !== "failed") return null;
  return {
    label,
    ...(detail === undefined ? {} : { detail }),
    state: payload.state,
    progress_id: progressId,
  };
}

function parseRequestBody(value: unknown): MessageRequest | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const body = value as Record<string, unknown>;
  const userId = typeof body.user_id === "string" ? body.user_id.trim() : "";
  const conversationId = typeof body.conversation_id === "string" ? body.conversation_id.trim() : null;
  const specialist = typeof body.specialist === "string" ? body.specialist.trim().toLowerCase() : "";
  const content = typeof body.content === "string" ? body.content.trim() : "";
  const kind = body.kind === undefined ? "text" : body.kind;
  if (!UUID_PATTERN.test(userId) || (conversationId !== null && !UUID_PATTERN.test(conversationId))) return null;
  if (!specialist || !getSpecialistConfig(specialist) || !content || content.length > 50_000) return null;
  if (kind !== "text" && kind !== "progress") return null;
  if (kind === "text") {
    if (body.payload !== undefined && body.payload !== null) return null;
    return { userId, conversationId, specialist, content, kind, payload: null };
  }
  const payload = parseProgressPayload(body.payload);
  return payload ? { userId, conversationId, specialist, content, kind, payload } : null;
}

export async function POST(request: Request) {
  const serviceClient = createServiceRoleClient();
  if (!serviceClient) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });

  let json: unknown;
  try {
    json = await request.json();
  } catch {
    return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  }
  const body = parseRequestBody(json);
  if (!body) return NextResponse.json({ error: "invalid_request" }, { status: 400 });

  const authorization = request.headers.get("authorization") ?? "";
  const bearer = authorization.match(/^Bearer\s+(.+)$/i)?.[1]?.trim() ?? "";
  const authenticatedApp = await authenticateInboundApp(serviceClient, bearer, "messages.write");
  if (!authenticatedApp) {
    return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  }
  if (authenticatedApp.appId !== body.specialist) {
    return NextResponse.json({ error: "credential_app_mismatch" }, { status: 403 });
  }

  const specialist = authenticatedApp.appId;
  const rateLimit = await consumeSpecialistMessage(serviceClient, specialist).catch(() => null);
  if (!rateLimit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503 });
  if (!rateLimit.allowed) {
    return NextResponse.json(
      { error: "rate_limited" },
      { status: 429, headers: { "retry-after": String(rateLimit.retryAfterSeconds) } },
    );
  }

  const atum = serviceClient.schema("atum");
  let conversationId = body.conversationId;
  if (conversationId) {
    const { data: participantRows, error } = await atum
      .from("conversation_participants")
      .select("participant_type, user_id, specialist")
      .eq("conversation_id", conversationId).is("left_at", null);
    if (error) return NextResponse.json({ error: "message_failed" }, { status: 500 });
    const hasUser = participantRows?.some((row) => row.participant_type === "user" && row.user_id === body.userId);
    const hasSpecialist = participantRows?.some((row) => row.participant_type === "specialist" && row.specialist === specialist);
    if (!hasUser || !hasSpecialist) return NextResponse.json({ error: "forbidden" }, { status: 403 });
  } else {
    // The subject is client-supplied, so it is never trusted here. Minting a
    // conversation also mints the specialist+user participant pair that
    // `atum.app_memory_subject_is_bound` reads, so an ungated bootstrap is a
    // memory-write bypass in two steps, not a messaging convenience. The
    // definer procedure derives the specialist slug from the authenticated app
    // and refuses any subject the user has not authorized.
    const { data: appRow } = await atum
      .from("apps")
      .select("id")
      .eq("slug", specialist)
      .eq("status", "active")
      .maybeSingle();
    if (!appRow) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

    const { data, error } = await atum.rpc("ensure_app_specialist_conversation", {
      writer_app_id: appRow.id,
      subject_user_id: body.userId,
    });
    if (error) {
      // One fixed response for "no such subject" and "subject exists but this
      // app has no user-authored relationship to them", so the endpoint cannot
      // enumerate users.
      if (
        error.message?.includes("app_conversation_not_authorized")
        || error.message?.includes("unauthorized_conversation_app")
      ) {
        return NextResponse.json({ error: "conversation_not_authorized" }, { status: 403 });
      }
      return NextResponse.json({ error: "conversation_failed" }, { status: 500 });
    }
    if (typeof data !== "string") {
      return NextResponse.json({ error: "conversation_failed" }, { status: 500 });
    }
    conversationId = data;
  }

  const messageColumns = "id, conversation_id, sender_type, sender_id, content, kind, payload, created_at, recalled_at, reply_to_message_id, forwarded_from_message_id";
  if (body.kind === "text") {
    try {
      const created = await postPlatformSpecialistText({
        service: serviceClient,
        conversationId,
        specialist,
        requestedMessageId: crypto.randomUUID(),
        text: body.content,
      });
      return NextResponse.json({ message: created }, { status: 201 });
    } catch {
      return NextResponse.json({ error: "message_failed" }, { status: 500 });
    }
  }
  if (body.kind === "progress" && body.payload) {
    const { data: existing, error: lookupError } = await atum
      .from("messages")
      .select("id")
      .eq("conversation_id", conversationId)
      .eq("sender_type", "specialist")
      .eq("sender_id", specialist)
      .eq("kind", "progress")
      .contains("payload", { progress_id: body.payload.progress_id })
      .limit(1)
      .maybeSingle();
    if (lookupError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
    if (existing) {
      const { data: updated, error } = await atum
        .from("messages")
        .update({ content: body.content, payload: body.payload })
        .eq("id", existing.id)
        .select(messageColumns)
        .single();
      if (error) return NextResponse.json({ error: "message_failed" }, { status: 500 });
      return NextResponse.json({ message: updated });
    }
  }

  const { data: created, error } = await atum
    .from("messages")
    .insert({
      conversation_id: conversationId,
      sender_type: "specialist",
      sender_id: specialist,
      content: body.content,
      kind: body.kind,
      payload: body.payload,
    })
    .select(messageColumns)
    .single();
  if (error?.code === "23505" && body.kind === "progress" && body.payload) {
    const { data: raced } = await atum
      .from("messages")
      .select("id")
      .eq("conversation_id", conversationId)
      .eq("sender_id", specialist)
      .eq("kind", "progress")
      .contains("payload", { progress_id: body.payload.progress_id })
      .limit(1)
      .maybeSingle();
    if (raced) {
      const { data: updated, error: updateError } = await atum
        .from("messages")
        .update({ content: body.content, payload: body.payload })
        .eq("id", raced.id)
        .select(messageColumns)
        .single();
      if (!updateError) return NextResponse.json({ message: updated });
    }
  }
  if (error) return NextResponse.json({ error: "message_failed" }, { status: 500 });
  return NextResponse.json({ message: created }, { status: 201 });
}
