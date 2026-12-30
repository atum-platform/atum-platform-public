import "server-only";

import { cookies } from "next/headers";
import { NextResponse } from "next/server";
import {
  CLAIM_RESPONSE_HEADERS,
  CLAIM_RETURN_COOKIE,
  UUID_PATTERN,
  csrfMatches,
  decodeBindingKey,
  isClaimReturnUri,
  openClaimReturnHandoff,
  sealClaimReturnHandoff,
} from "@/lib/claims";
import { isSameOriginBrowserRequest } from "@/lib/claims/request-origin";
import { readClaimJson } from "@/lib/claims/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

const COOKIE_PATH = "/api/identity/claims/complete";

function fail(status: 400 | 401 | 409 | 503, error: "invalid_request" | "unauthorized" | "return_unavailable") {
  return NextResponse.json({ error }, { status, headers: CLAIM_RESPONSE_HEADERS });
}

function parseBody(value: unknown) {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const record = value as Record<string, unknown>;
  if (Object.keys(record).length !== 1 || typeof record.claim_id !== "string" || !UUID_PATTERN.test(record.claim_id)) {
    return null;
  }
  return { claim_id: record.claim_id };
}

/**
 * Browser-only disclosure of the exact post-redemption app destination. It is
 * separate from the strict claims/1 response bodies and has no write authority
 * over claims, links, lifecycle events, or app data.
 */
export async function POST(request: Request) {
  if (!isSameOriginBrowserRequest(request)) return fail(400, "invalid_request");

  const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY);
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!key || !auth || !service) return fail(503, "return_unavailable");

  const json = await readClaimJson(request);
  const body = parseBody(json);
  if (!body) return fail(400, "invalid_request");

  const jar = await cookies();
  const handoff = openClaimReturnHandoff(jar.get(CLAIM_RETURN_COOKIE)?.value, key);
  if (!handoff || handoff.claim_id !== body.claim_id) return fail(400, "invalid_request");
  if (!csrfMatches(request.headers.get("x-atum-claim-csrf"), handoff.csrf)) return fail(400, "invalid_request");

  const { data: { user } } = await auth.auth.getUser();
  if (!user) return fail(401, "unauthorized");
  if (handoff.user_id !== user.id) return fail(400, "invalid_request");

  const { data, error } = await service.schema("atum").rpc("redeemed_app_claim_return_uri", {
    target_claim_id: handoff.claim_id,
    target_user_id: user.id,
  });
  if (error || !isClaimReturnUri(data)) return fail(409, "return_unavailable");

  const response = NextResponse.json({
    claim_id: handoff.claim_id,
    status: "redeemed",
    return_uri: data,
    auto: !handoff.consumed,
  }, { status: 200, headers: CLAIM_RESPONSE_HEADERS });

  if (!handoff.consumed) {
    response.cookies.set(CLAIM_RETURN_COOKIE, sealClaimReturnHandoff({
      ...handoff,
      consumed: true,
    }, key), {
      httpOnly: true,
      sameSite: "strict",
      secure: process.env.NODE_ENV === "production",
      path: COOKIE_PATH,
      maxAge: 600,
    });
  }
  return response;
}
