import "server-only";

import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { consumeContactMutation } from "@/lib/rate-limit";

async function enforceMutationLimit(service: ReturnType<typeof createServiceRoleClient>, userId: string) {
  const limit = await consumeContactMutation(service!, userId).catch(() => null);
  if (!limit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503 });
  if (!limit.allowed) return NextResponse.json({ error: "rate_limited" }, {
    status: 429, headers: { "retry-after": String(limit.retryAfterSeconds) },
  });
  return null;
}

async function clients() {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return null;
  const { data: { user } } = await auth.auth.getUser();
  return user ? { service, user } : null;
}

export async function GET() {
  const context = await clients();
  if (!context) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const atum = context.service.schema("atum");
  const { data: contacts, error } = await atum.from("contacts")
    .select("contact_user_id, alias, created_at").eq("owner_user_id", context.user.id).order("created_at");
  if (error) return NextResponse.json({ error: "contacts_load_failed" }, { status: 500 });
  const ids = (contacts ?? []).map((contact) => contact.contact_user_id);
  const { data: handles } = ids.length
    ? await atum.from("handles").select("user_id, display_name, handle").in("user_id", ids)
    : { data: [] };
  const byUser = new Map((handles ?? []).map((handle) => [handle.user_id, handle]));
  return NextResponse.json({ contacts: (contacts ?? []).map((contact) => ({ ...contact, ...byUser.get(contact.contact_user_id) })) });
}

export async function PATCH(request: Request) {
  const context = await clients();
  if (!context) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const limited = await enforceMutationLimit(context.service, context.user.id);
  if (limited) return limited;
  const body = await request.json().catch(() => null) as { contact_user_id?: unknown; alias?: unknown } | null;
  if (typeof body?.contact_user_id !== "string" || (body.alias !== null && typeof body.alias !== "string")) {
    return NextResponse.json({ error: "invalid_contact" }, { status: 400 });
  }
  const alias = typeof body.alias === "string" && body.alias.trim() ? body.alias.trim().slice(0, 80) : null;
  const { data, error } = await context.service.schema("atum").from("contacts").update({ alias })
    .eq("owner_user_id", context.user.id).eq("contact_user_id", body.contact_user_id)
    .select("contact_user_id, alias").maybeSingle();
  if (error) return NextResponse.json({ error: "contact_update_failed" }, { status: 500 });
  if (!data) return NextResponse.json({ error: "not_found" }, { status: 404 });
  return NextResponse.json({ contact: data });
}

export async function POST(request: Request) {
  const context = await clients();
  if (!context) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const limited = await enforceMutationLimit(context.service, context.user.id);
  if (limited) return limited;
  const body = await request.json().catch(() => null) as { contact_user_id?: unknown } | null;
  if (typeof body?.contact_user_id !== "string" || body.contact_user_id === context.user.id) {
    return NextResponse.json({ error: "invalid_contact" }, { status: 400 });
  }
  const { data: handle } = await context.service.schema("atum").from("handles").select("user_id")
    .eq("user_id", body.contact_user_id).maybeSingle();
  if (!handle) return NextResponse.json({ error: "not_found" }, { status: 404 });
  const { error } = await context.service.schema("atum").from("contacts")
    .upsert({ owner_user_id: context.user.id, contact_user_id: body.contact_user_id }, { onConflict: "owner_user_id,contact_user_id" });
  if (error) return NextResponse.json({ error: "contact_create_failed" }, { status: 500 });
  return NextResponse.json({ contact_user_id: body.contact_user_id }, { status: 201 });
}
