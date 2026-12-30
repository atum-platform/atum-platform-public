import "server-only";

import { PromoteMemoryRequestSchema } from "@atum/protocol";
import { hasAtumProtocolVersion } from "@atum/protocol/adapter";
import { NextResponse } from "next/server";

import { authenticateInboundApp } from "@/lib/app-credential-auth";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

type PromotionResult = {
  state: "created" | "replayed";
  memory: Record<string, unknown>;
};

export async function POST(request: Request) {
  const service = createServiceRoleClient();
  if (!service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const bearer = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1]?.trim() ?? "";
  const app = await authenticateInboundApp(service, bearer, "memory.write");
  if (!app) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  if (!hasAtumProtocolVersion(request)) {
    return NextResponse.json({ error: "unsupported_protocol_version" }, { status: 400 });
  }

  const appProtocolHeader = request.headers.get("atum-app-protocol-version")?.trim();
  let declaredProtocolVersion: number | null = null;
  if (appProtocolHeader !== undefined) {
    if (!/^\d+$/.test(appProtocolHeader)) {
      return NextResponse.json({ error: "unsupported_protocol_version" }, { status: 400 });
    }
    declaredProtocolVersion = Number(appProtocolHeader);
    if (declaredProtocolVersion > 32767) {
      return NextResponse.json({ error: "unsupported_protocol_version" }, { status: 400 });
    }
  }

  const parsed = PromoteMemoryRequestSchema.safeParse(await request.json().catch(() => null));
  if (!parsed.success) return NextResponse.json({ error: "invalid_request", fields: parsed.error.flatten().fieldErrors }, { status: 400 });
  const atum = service.schema("atum");
  const { data: appRow } = await atum.from("apps").select("id").eq("slug", app.appId).eq("status", "active").maybeSingle();
  if (!appRow) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  // The subject is client-supplied, so it is never trusted here. The definer
  // procedure derives provenance from the authenticated app, proves the app has
  // a conversation binding to the subject, and only then writes or replays.
  const { data, error } = await atum.rpc("promote_conformant_app_memory_entry", {
    writer_app_id: appRow.id,
    subject_user_id: parsed.data.user_id,
    entry_content: parsed.data.content,
    entry_category: parsed.data.category,
    entry_sensitivity: parsed.data.sensitivity,
    entry_source_kind: parsed.data.source_kind,
    entry_source_date: parsed.data.source_date,
    entry_promotion_key: parsed.data.idempotency_key,
    declared_protocol_version: declaredProtocolVersion,
  });

  if (error) {
    // One fixed response for "no such subject" and "subject exists but this app
    // has no relationship to them", so the endpoint cannot enumerate users.
    if (error.message?.includes("memory_subject_not_bound") || error.message?.includes("unauthorized_memory_app")) {
      return NextResponse.json({ error: "memory_subject_not_bound" }, { status: 403 });
    }
    if (error.message?.includes("memory_app_conformance_required")) {
      return NextResponse.json({ error: "memory_app_conformance_required" }, { status: 403 });
    }
    if (error.message?.includes("memory_protocol_version_mismatch")) {
      return NextResponse.json({ error: "unsupported_protocol_version" }, { status: 400 });
    }
    return NextResponse.json({ error: "memory_write_failed" }, { status: 500 });
  }

  const result = data as PromotionResult | null;
  if (!result?.memory) return NextResponse.json({ error: "memory_write_failed" }, { status: 500 });
  return NextResponse.json({ memory: result.memory }, { status: result.state === "created" ? 201 : 200 });
}
