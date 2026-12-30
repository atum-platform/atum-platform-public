import "server-only";

import { NextResponse } from "next/server";
import { consumeHandleRename } from "@/lib/rate-limit";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

type RenameReason = "taken" | "invalid" | "reserved" | "cooldown";

export async function POST(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const limit = await consumeHandleRename(service, user.id).catch(() => null);
  if (!limit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503 });
  if (!limit.allowed) return NextResponse.json({ error: "rate_limited" }, {
    status: 429, headers: { "retry-after": String(limit.retryAfterSeconds) },
  });
  const body = await request.json().catch(() => null) as { handle?: unknown } | null;
  if (typeof body?.handle !== "string") {
    return NextResponse.json({ error: "invalid" }, { status: 422 });
  }
  const { data, error } = await auth.schema("atum").rpc("rename_handle", { new_handle: body.handle });
  if (error) {
    const reason = (["taken", "invalid", "reserved", "cooldown"] as RenameReason[])
      .find((candidate) => error.message === candidate);
    if (reason) return NextResponse.json({ error: reason }, { status: reason === "taken" || reason === "cooldown" ? 409 : 422 });
    return NextResponse.json({ error: "rename_failed" }, { status: 500 });
  }
  return NextResponse.json({ handle: data });
}
