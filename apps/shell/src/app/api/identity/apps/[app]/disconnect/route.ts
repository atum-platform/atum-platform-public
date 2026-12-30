import "server-only";

import { NextResponse } from "next/server";
import { authorizeDesktop, desktopError, desktopJson } from "@/lib/desktop-http";

import { disconnectAppAccount, resolveDisconnectableApp } from "@/lib/app-connections";
import { hasSameOrigin } from "@/lib/security/csrf";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const headers = { "cache-control": "private, no-store" };
type Context = { params: Promise<{ app: string }> };

function fail(error: string, status: number) {
  return NextResponse.json({ error }, { status, headers });
}

export async function POST(request: Request, context: Context) {
  const desktopLane = request.headers.has("authorization");
  let userId: string;
  if (desktopLane) {
    const authorization = await authorizeDesktop(request);
    if (authorization.response) return authorization.response;
    userId = authorization.userId;
  } else {
    if (!hasSameOrigin(request)) return fail("invalid_request", 403);
    const auth = await createClient();
    if (!auth) return fail("temporarily_unavailable", 503);
    const { data: { user } } = await auth.auth.getUser();
    if (!user) return fail("unauthorized", 401);
    userId = user.id;
  }
  const service = createServiceRoleClient();
  if (!service) return desktopLane ? desktopError(request, "temporarily_unavailable") : fail("temporarily_unavailable", 503);

  const resolvedApp = await resolveDisconnectableApp((await context.params).app, userId, service);
  if (resolvedApp.status === "temporarily_unavailable") {
    return desktopLane ? desktopError(request, "temporarily_unavailable") : fail("temporarily_unavailable", 503);
  }
  if (resolvedApp.status === "error") {
    if (desktopLane) return desktopError(request, resolvedApp.error === "membership_inactive" ? "forbidden" : "temporarily_unavailable");
    return resolvedApp.error === "membership_inactive"
      ? fail("membership_inactive", 403)
      : fail("temporarily_unavailable", 503);
  }
  if (resolvedApp.status !== "ready") return desktopLane ? desktopError(request, "not_found") : fail("not_found", 404);
  const app = resolvedApp.app;

  const result = await disconnectAppAccount(userId, service, app.appId);
  if ("error" in result) {
    if (desktopLane) return desktopError(request, result.error === "membership_inactive" ? "forbidden" : "temporarily_unavailable");
    return result.error === "membership_inactive"
      ? fail("membership_inactive", 403)
      : fail("temporarily_unavailable", 503);
  }
  return desktopLane ? desktopJson({ state: result.state }) : NextResponse.json({ state: result.state }, { headers });
}
