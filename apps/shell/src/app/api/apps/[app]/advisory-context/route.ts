import "server-only";

import { NextResponse } from "next/server";

import { authenticateInboundApp } from "@/lib/app-credential-auth";
import { createServiceRoleClient } from "@/lib/supabase/service";

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

/**
 * Provider cache refresh. The database verifies the current linked subject,
 * app roster and audience before returning attributed meeting material.
 */
export async function POST(request: Request, context: { params: Promise<{ app: string }> }) {
  const service = createServiceRoleClient();
  if (!service) return NextResponse.json({ error: "unavailable" }, { status: 503 });
  const bearer = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1]?.trim() ?? "";
  // Match the existing app-to-platform turn bearer during the credential
  // migration. Database credentials add scoped inventory; the temporary
  // directional bearer has the inherited messages.write transport scope.
  const app = await authenticateInboundApp(service, bearer, "messages.write");
  const path = (await context.params).app;
  if (!app || app.appId !== path) return NextResponse.json({ error: "unavailable" }, { status: 404 });
  const body = await request.json().catch(() => null) as Record<string, unknown> | null;
  if (!body || Object.keys(body).length !== 4 || !uuid.test(String(body.conversation_id))
    || typeof body.subject_id !== "string" || !/^ps_[A-Za-z0-9_-]{8,128}$/.test(body.subject_id)
    || !uuid.test(String(body.installation_id)) || !Number.isSafeInteger(body.link_epoch) || Number(body.link_epoch) < 1) {
    return NextResponse.json({ error: "unavailable" }, { status: 404 });
  }
  const { data: appRow } = await service.schema("atum").from("apps").select("id, status").eq("slug", app.appId).maybeSingle();
  if (!appRow || appRow.status !== "active") return NextResponse.json({ error: "unavailable" }, { status: 404 });
  const { data, error } = await service.schema("atum").rpc("read_private_advisory_context", {
    requester_app_id: appRow.id, target_conversation_id: body.conversation_id, requested_subject_id: body.subject_id,
    requested_installation_id: body.installation_id, requested_link_epoch: body.link_epoch,
  });
  if (error || !data) return NextResponse.json({ error: "unavailable" }, { status: 404 });
  return NextResponse.json({ context: data }, { headers: { "cache-control": "no-store, max-age=0" } });
}
