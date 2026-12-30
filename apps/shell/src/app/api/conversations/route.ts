import "server-only";

import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { resolveAppRegistration } from "@/lib/app-registration";
import { consumeConversationCreate } from "@/lib/rate-limit";

type AnonymousConversationRow = {
  conversation_id: string;
  policy_id: string;
  updated_at: string;
  own_sender_key: string;
  muted: boolean;
  cleared_at: string | null;
  blocked: boolean;
  can_send: boolean;
  unread_count: number;
  last_message: { content?: unknown; recalled_at?: unknown } | null;
};

type AnonymousPresentationRow = {
  conversation_id: string;
  alias_label: string;
  avatar_key: string;
  room_code: string;
  source_label: string;
};

export async function GET() {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const atum = service.schema("atum");
  const { data: roster, error: rosterError } = await atum.rpc("list_anonymous_conversations", {
    actor_user_id: user.id,
  });
  if (rosterError) {
    return NextResponse.json({ error: "conversations_unavailable" }, { status: 503 });
  }
  const rows = (roster ?? []) as AnonymousConversationRow[];
  if (rows.length === 0) return NextResponse.json({ conversations: [] });
  const { data: presentations, error: presentationError } = await atum
    .from("conversation_anonymous_presentations")
    .select("conversation_id, alias_label, avatar_key, room_code, source_label")
    .in("conversation_id", rows.map((row) => row.conversation_id))
    .is("revealed_at", null);
  if (presentationError) {
    return NextResponse.json({ error: "conversations_unavailable" }, { status: 503 });
  }

  const presentationByConversation = new Map(
    ((presentations ?? []) as AnonymousPresentationRow[]).map((row) => [row.conversation_id, row]),
  );
  const conversations = rows.flatMap((row) => {
    const presentation = presentationByConversation.get(row.conversation_id);
    if (!presentation) return [];
    const preview = row.last_message?.recalled_at
      ? null
      : typeof row.last_message?.content === "string" ? row.last_message.content : null;
    return [{
      id: row.conversation_id,
      mode: "anonymous" as const,
      policy_id: row.policy_id,
      updated_at: row.updated_at,
      own_sender_key: row.own_sender_key,
      muted: row.muted,
      cleared_at: row.cleared_at,
      blocked: row.blocked,
      can_send: row.can_send,
      unread_count: row.unread_count,
      last_message_preview: preview,
      presentation: {
        alias_label: presentation.alias_label,
        avatar_key: presentation.avatar_key,
        room_code: presentation.room_code,
        source_label: presentation.source_label,
      },
    }];
  });
  return NextResponse.json({ conversations });
}

export async function POST(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const limit = await consumeConversationCreate(service, user.id).catch(() => null);
  if (!limit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503 });
  if (!limit.allowed) return NextResponse.json({ error: "rate_limited" }, {
    status: 429, headers: { "retry-after": String(limit.retryAfterSeconds) },
  });
  const body = await request.json().catch(() => null) as { contact_user_id?: unknown; specialist?: unknown } | null;

  if (typeof body?.specialist === "string") {
    const registration = await resolveAppRegistration(body.specialist, service);
    if (registration.status === "not_found") return NextResponse.json({ error: "invalid_specialist" }, { status: 400 });
    if (registration.status !== "ready") return NextResponse.json({ error: registration.status }, { status: registration.status === "temporarily_unavailable" ? 503 : 403 });
    if (!registration.registration.ordinaryProfile) return NextResponse.json({ error: "specialist_unavailable" }, { status: 403 });
    const specialist = registration.specialist;
    // `owner_id` is the verified session user, never a request body value. The
    // raw minter is revoked from `service_role` (0036); this wrapper records
    // user-origin provenance so the conversation counts as the user's own.
    const { data, error } = await service.schema("atum").rpc("ensure_user_specialist_conversation", {
      owner_id: user.id,
      specialist_id: specialist.id,
      specialist_name: specialist.name,
    });
    if (error || typeof data !== "string") {
      return NextResponse.json({ error: "conversation_create_failed" }, { status: 500 });
    }
    return NextResponse.json({ conversation_id: data }, { status: 200 });
  }

  if (typeof body?.contact_user_id !== "string") return NextResponse.json({ error: "invalid_contact" }, { status: 400 });
  const { data: contact } = await service.schema("atum").from("contacts").select("contact_user_id")
    .eq("owner_user_id", user.id).eq("contact_user_id", body.contact_user_id).maybeSingle();
  if (!contact) return NextResponse.json({ error: "contact_required" }, { status: 403 });
  const { data, error } = await service.schema("atum").rpc("ensure_direct_conversation", {
    owner_id: user.id,
    contact_id: body.contact_user_id,
  });
  if (error) return NextResponse.json({ error: "conversation_create_failed" }, { status: 500 });
  return NextResponse.json({ conversation_id: data }, { status: 201 });
}
