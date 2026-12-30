import "server-only";

import { NextResponse } from "next/server";

import { inviteLanding } from "@/lib/company-invite-landing";
import { JOIN_TOKEN } from "@/lib/invite-join";
import { inviteLandingSource } from "@/lib/invite-landing-limit";
import { consumeInviteLanding } from "@/lib/rate-limit";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

const headers = { "cache-control": "private, no-store", "referrer-policy": "no-referrer" } as const;

/**
 * Content-free lookup behind the public /j page. The bearer arrives in the POST body only, so it is
 * never in a path or query that a hosting log would record. The answer is a closed word
 * (share | email | contact | unavailable | unknown). A request is rate limited by source before any
 * service-role database read; malformed bodies and tokens cost no database work at all.
 */
export async function POST(request: Request) {
  let token: unknown;
  try {
    const text = await request.text();
    if (text.length > 512) return NextResponse.json({ kind: "unavailable" }, { status: 413, headers });
    const body = JSON.parse(text) as unknown;
    token = body !== null && typeof body === "object" && !Array.isArray(body) && Object.keys(body).join() === "token"
      ? (body as { token?: unknown }).token : undefined;
  } catch { return NextResponse.json({ kind: "unavailable" }, { status: 400, headers }); }
  if (typeof token !== "string" || !JOIN_TOKEN.test(token)) {
    return NextResponse.json({ kind: "unavailable" }, { status: 400, headers });
  }

  const service = createServiceRoleClient();
  if (!service) return NextResponse.json({ kind: "unknown" }, { status: 503, headers });
  const limit = await consumeInviteLanding(service, inviteLandingSource(request.headers)).catch(() => null);
  if (!limit) return NextResponse.json({ kind: "unknown" }, { status: 503, headers });
  if (!limit.allowed) {
    return NextResponse.json({ kind: "unknown" }, { status: 429, headers: { ...headers, "retry-after": String(limit.retryAfterSeconds) } });
  }
  return NextResponse.json({ kind: await inviteLanding(token) }, { headers });
}
