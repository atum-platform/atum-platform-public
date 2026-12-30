import "server-only";

import { NextResponse } from "next/server";
import { LAUNCH_RESPONSE_HEADERS } from "@/lib/app-launch";
import { authenticateInboundApp } from "@/lib/app-credential-auth";
import { readBearer, readClaimJson } from "@/lib/claims/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;
function reply(value: unknown, status: number) {
  return NextResponse.json(value, { status, headers: LAUNCH_RESPONSE_HEADERS });
}

/** Reuse launch.redeem credentials and the original immutable launch record.
 * The result conveys authority only; it never returns a user or installation. */
export async function POST(request: Request) {
  const service = createServiceRoleClient();
  if (!service) return reply({ error: "temporarily_unavailable" }, 503);
  const app = await authenticateInboundApp(service, readBearer(request), "launch.redeem");
  if (!app || app.source !== "database" || !("appUuid" in app) || typeof app.appUuid !== "string") return reply({ error: "app_credential_invalid" }, 401);
  const json = await readClaimJson(request);
  if (!json || typeof json !== "object" || Array.isArray(json)) return reply({ error: "invalid_request" }, 400);
  const body = json as Record<string, unknown>;
  if (Object.keys(body).length !== 2 || body.profile !== "atum.app-launch-session/1"
    || typeof body.launch_id !== "string" || !uuid.test(body.launch_id)) return reply({ error: "invalid_request" }, 400);
  const { data, error } = await service.schema("atum").rpc("app_launch_session_authorized", {
    target_app_id: app.appUuid, target_launch_id: body.launch_id,
  });
  if (error || typeof data !== "boolean") return reply({ error: "temporarily_unavailable" }, 503);
  return reply({ profile: "atum.app-launch-session/1", authorized: data }, 200);
}
