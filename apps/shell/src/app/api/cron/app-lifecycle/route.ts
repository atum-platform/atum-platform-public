import "server-only";

import { NextResponse } from "next/server";

import { createLifecycleDeliveryCredentials } from "@/lib/app-credentials";
import { isAuthorizedCronRequest } from "@/lib/cron-auth";
import { expireAppLinkInitiations } from "@/lib/app-link-attempt-state";
import { deliverNextAppLifecycleEvent } from "@/lib/lifecycle-delivery";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const maxDuration = 60;

export function GET(request: Request) {
  return POST(request);
}

export async function POST(request: Request) {
  if (!isAuthorizedCronRequest(request)) {
    return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  }
  const service = createServiceRoleClient();
  if (!service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });

  let initiationExpiry: Awaited<ReturnType<typeof expireAppLinkInitiations>>
    | { error: "initiation_expiry_unavailable" };
  try {
    initiationExpiry = await expireAppLinkInitiations(service);
    console.info("app link initiation expiry sweep", initiationExpiry);
  } catch {
    initiationExpiry = { error: "initiation_expiry_unavailable" };
    console.error("app link initiation expiry sweep failed");
  }
  const credentials = createLifecycleDeliveryCredentials(request.headers.get("x-vercel-oidc-token") ?? undefined);
  try {
    const results = [];
    for (let index = 0; index < 3; index += 1) {
      const result = await deliverNextAppLifecycleEvent(service, credentials);
      results.push(result);
      if (result.state === "idle") break;
    }
    console.info("app lifecycle delivery sweep", {
      attempted: results.filter(({ state }) => state !== "idle").length,
      delivered: results.filter(({ state }) => state === "delivered").length,
      retried: results.filter(({ state }) => state === "retry_scheduled").length,
      deadLettered: results.filter(({ state }) => state === "dead_lettered").length,
    });
    return NextResponse.json({ initiation_expiry: initiationExpiry, results });
  } catch {
    console.error("app lifecycle delivery sweep failed");
    return NextResponse.json({ error: "lifecycle_delivery_unavailable" }, { status: 503 });
  } finally {
    credentials.credentialCache.clear();
  }
}
