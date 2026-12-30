import "server-only";

import { NextResponse } from "next/server";

import { authorizeDesktop, desktopError } from "@/lib/desktop-http";
import { resolveMemberIdentityApps } from "@/lib/app-connections";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const headers = { "cache-control": "private, no-store" };

function fail(error: string, status: number) {
  return NextResponse.json({ error }, { status, headers });
}

export async function GET(request: Request) {
  const desktopLane = request.headers.has("authorization");
  try {
    let userId: string;
    if (desktopLane) {
      const authorization = await authorizeDesktop(request);
      if (authorization.response) return authorization.response;
      userId = authorization.userId;
    } else {
      const auth = await createClient();
      if (!auth) return fail("temporarily_unavailable", 503);
      const { data: { user } } = await auth.auth.getUser();
      if (!user) return fail("unauthorized", 401);
      userId = user.id;
    }

    const service = createServiceRoleClient();
    if (!service) {
      return desktopLane
        ? desktopError(request, "temporarily_unavailable")
        : fail("temporarily_unavailable", 503);
    }

    const inventory = await resolveMemberIdentityApps(userId, service);
    if (inventory.status === "temporarily_unavailable") {
      return desktopLane
        ? desktopError(request, "temporarily_unavailable")
        : fail("temporarily_unavailable", 503);
    }
    if (inventory.status === "error") {
      if (desktopLane) {
        return desktopError(
          request,
          inventory.error === "membership_inactive" ? "forbidden" : "temporarily_unavailable",
        );
      }
      return inventory.error === "membership_inactive"
        ? fail("membership_inactive", 403)
        : fail("temporarily_unavailable", 503);
    }

    return NextResponse.json(
      inventory.apps.map(app => ({
        app_id: app.slug,
        display_name: app.displayName,
        state: app.state,
      })),
      { headers },
    );
  } catch (error) {
    if (desktopLane) return desktopError(request, "internal_error");
    throw error;
  }
}
