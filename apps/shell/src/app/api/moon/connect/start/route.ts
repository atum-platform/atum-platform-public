import "server-only";

import { NextResponse } from "next/server";
import {
  appMatchEnabled,
  readAppMatchCandidate,
  resolveMoonConnectAuthorizeUrl,
} from "@/lib/app-match";
import { readAppLinkState } from "@/lib/app-link-state";
import { issueLinkInitiation, linkInitiationEnabled } from "@/lib/link-initiation";
import { MOON_APP_ID } from "@/lib/app-match";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const headers = { "cache-control": "private, no-store" };

export async function POST() {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) {
    return NextResponse.json({ error: "server_not_configured" }, { status: 503, headers });
  }
  const resolvedAuthorize = await resolveMoonConnectAuthorizeUrl(service);
  const authorizeUrl = resolvedAuthorize.status === "ready" ? resolvedAuthorize.authorizeUrl : null;
  if (!authorizeUrl) {
    return NextResponse.json({ error: "server_not_configured" }, { status: 503, headers });
  }
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401, headers });
  if (!appMatchEnabled(process.env, user.id)) {
    return NextResponse.json({ error: "disabled" }, { status: 404, headers });
  }
  const candidate = await readAppMatchCandidate(user.id, service);
  if ("error" in candidate) {
    return NextResponse.json(
      { error: "match_unavailable" },
      { status: candidate.error === "membership_inactive" ? 403 : 503, headers },
    );
  }
  if (candidate.status !== "available" && candidate.status !== "dismissed") {
    const lifecycle = await readAppLinkState(user.id, service, MOON_APP_ID);
    if ("error" in lifecycle) {
      return NextResponse.json(
        { error: "link_state_unavailable" },
        { status: lifecycle.error === "membership_inactive" ? 403 : 503, headers },
      );
    }
    // Discovery is advisory after a user has deliberately linked before.
    // Provider authentication + its one-time claim still own new authority.
    if (lifecycle.state !== "unlinked") {
      return NextResponse.json({ error: "match_not_available" }, { status: 409, headers });
    }
  }
  if (!linkInitiationEnabled()) {
    return NextResponse.json({ error: "link_start_unavailable" }, { status: 503, headers });
  }
  const initiation = await issueLinkInitiation(service, user.id, MOON_APP_ID, "browser");
  if (!initiation) {
    return NextResponse.json({ error: "link_start_unavailable" }, { status: 503, headers });
  }
  return NextResponse.json({ authorize_url: initiation.authorizeUrl }, { headers });
}
