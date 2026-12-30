import "server-only";

import { cookies } from "next/headers";
import { NextResponse } from "next/server";
import {
  CLAIM_BINDING_COOKIE,
  CLAIM_RESPONSE_HEADERS,
  claimErrorBody,
  csrfMatches,
  decodeBindingKey,
  openClaimBinding,
  sealClaimBinding,
  type ClaimErrorCode,
} from "@/lib/claims";
import { isSameOriginBrowserRequest } from "@/lib/claims/request-origin";
import {
  LINK_INITIATION_COOKIE,
  linkInitiationEnabled,
  openLinkInitiationBinding,
} from "@/lib/link-initiation";
import { createClient } from "@/lib/supabase/server";

export const runtime = "nodejs";

const CLAIM_BINDING_TTL_MS = 15 * 60_000;

function fail(error: ClaimErrorCode) {
  const { status, body } = claimErrorBody(error);
  return NextResponse.json(body, { status, headers: CLAIM_RESPONSE_HEADERS });
}

/**
 * Transfers the possession binding from the currently signed-in browser user
 * to the Atum account named by the sealed desktop initiation, then signs out
 * only this browser session. Neither target identity nor claim authority comes
 * from the request body.
 */
export async function POST(request: Request) {
  if (!isSameOriginBrowserRequest(request) || !linkInitiationEnabled()) return fail("invalid_request");

  const auth = await createClient();
  const bindingKey = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY);
  if (!auth || !bindingKey) return fail("temporarily_unavailable");

  const { data: { user } } = await auth.auth.getUser();
  if (!user) return fail("unauthorized");

  const jar = await cookies();
  const claim = openClaimBinding(jar.get(CLAIM_BINDING_COOKIE)?.value, bindingKey);
  const initiation = openLinkInitiationBinding(jar.get(LINK_INITIATION_COOKIE)?.value, bindingKey);
  if (!claim || !initiation || initiation.user_id === user.id) return fail("invalid_request");
  if (claim.user_id !== null && claim.user_id !== user.id && claim.user_id !== initiation.user_id) {
    return fail("invalid_request");
  }
  if (!csrfMatches(request.headers.get("x-atum-claim-csrf"), claim.csrf)) return fail("invalid_request");

  try {
    const { error } = await auth.auth.signOut({ scope: "local" });
    if (error) return fail("temporarily_unavailable");
  } catch {
    return fail("temporarily_unavailable");
  }

  const remainingSeconds = Math.max(1, Math.min(
    CLAIM_BINDING_TTL_MS / 1_000,
    Math.ceil((CLAIM_BINDING_TTL_MS - (Date.now() - claim.issued_at)) / 1_000),
  ));
  const response = new NextResponse(null, { status: 204, headers: CLAIM_RESPONSE_HEADERS });
  response.cookies.set(CLAIM_BINDING_COOKIE, sealClaimBinding({
    ...claim,
    user_id: initiation.user_id,
  }, bindingKey), {
    httpOnly: true,
    sameSite: "lax",
    secure: process.env.NODE_ENV === "production",
    path: "/",
    maxAge: remainingSeconds,
  });
  return response;
}
