import "server-only";

import { type NextRequest, NextResponse } from "next/server";
import { resolveAppRegistration } from "@/lib/app-registration";
import {
  LINK_INITIATION_COOKIE,
  LINK_INITIATION_ATTEMPT_PATTERN,
  LINK_INITIATION_HINT_COOKIE,
  LINK_INITIATION_TICKET_PATTERN,
  linkInitiationEnabled,
  linkInitiationKey,
  linkInitiationTicketHash,
  linkInitiationTokenHash,
  sealLinkInitiationBinding,
} from "@/lib/link-initiation";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { matrixAppLinkingEnabled } from "@/lib/matrix-link-initiation";
import { MATRIX_LINK_HINT_COOKIE } from "@/lib/link-initiation-constants";

export const runtime = "nodejs";

const headers = { "cache-control": "no-store", "referrer-policy": "no-referrer" };

export async function GET(request: NextRequest) {
  if (!linkInitiationEnabled()) return new NextResponse(null, { status: 404, headers });
  const ticket = request.nextUrl.searchParams.get("t") ?? "";
  const providerAttempt = request.nextUrl.searchParams.get("a") ?? "";
  const service = createServiceRoleClient();
  const key = linkInitiationKey();
  if (!LINK_INITIATION_TICKET_PATTERN.test(ticket)
    || !LINK_INITIATION_ATTEMPT_PATTERN.test(providerAttempt) || !service || !key) {
    return new NextResponse(null, { status: service && key ? 410 : 503, headers });
  }
  const { data, error } = await service.schema("atum").rpc("bind_app_link_initiation_v2", {
    candidate_ticket_hash: linkInitiationTicketHash(ticket),
    candidate_provider_attempt_hash: linkInitiationTokenHash(providerAttempt),
    allow_principal: matrixAppLinkingEnabled(),
  });
  const bound = data as {
    initiation_id?: string; user_id?: string; principal?: string; app_id?: string; app_slug?: string;
  } | null;
  if (error || !bound?.initiation_id || Boolean(bound.user_id) === Boolean(bound.principal) || !bound.app_id || typeof bound.app_slug !== "string") {
    const status = error?.message?.includes("link_initiation_rate_limited") ? 429 : error ? 503 : 410;
    return new NextResponse(null, { status, headers });
  }
  const registration = await resolveAppRegistration(bound.app_slug, service);
  if (registration.status !== "ready" || registration.appId !== bound.app_id) return new NextResponse(null, { status: 503, headers });
  const authorizeUrl = registration.registration.connection?.authorizeUrl;
  if (!authorizeUrl) return new NextResponse(null, { status: 503, headers });
  const providerUrl = new URL(authorizeUrl);
  providerUrl.searchParams.set("attempt", providerAttempt);
  if (bound.principal) providerUrl.searchParams.set("claim_profile", "atum.claims/2");
  const response = NextResponse.redirect(providerUrl, 303);
  response.headers.set("cache-control", "no-store");
  response.headers.set("referrer-policy", "no-referrer");
  // Remove the obsolete possession cookie. It never authenticated the native initiator.
  response.cookies.set("atum_link_initiation_m", "", { httpOnly: true, path: "/", maxAge: 0 });
  if (bound.principal) {
    response.cookies.set(MATRIX_LINK_HINT_COOKIE, "1", {
      sameSite: "lax", secure: process.env.NODE_ENV === "production", path: "/link/claim", maxAge: 1800,
    });
    response.cookies.set(LINK_INITIATION_COOKIE, "", { httpOnly: true, path: "/", maxAge: 0 });
    response.cookies.set(LINK_INITIATION_HINT_COOKIE, "", { path: "/link/claim", maxAge: 0 });
    return response;
  }
  response.cookies.set(MATRIX_LINK_HINT_COOKIE, "", { path: "/link/claim", maxAge: 0 });
  response.cookies.set(LINK_INITIATION_COOKIE, sealLinkInitiationBinding({
    initiation_id: bound.initiation_id,
    user_id: bound.user_id!,
    app_id: bound.app_id,
    issued_at: Date.now(),
  }, key), {
    httpOnly: true,
    sameSite: "lax",
    secure: process.env.NODE_ENV === "production",
    path: "/",
    maxAge: 1800,
  });
  response.cookies.set(LINK_INITIATION_HINT_COOKIE, "1", {
    httpOnly: false,
    sameSite: "lax",
    secure: process.env.NODE_ENV === "production",
    path: "/link/claim",
    maxAge: 1800,
  });
  return response;
}
