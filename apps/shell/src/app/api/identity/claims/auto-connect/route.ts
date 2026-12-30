import "server-only";

import { cookies } from "next/headers";
import { NextResponse } from "next/server";
import {
  CLAIM_BINDING_COOKIE,
  CLAIM_PROFILE,
  CLAIM_RESPONSE_HEADERS,
  CLAIM_RETURN_COOKIE,
  claimErrorBody,
  claimErrorFromDatabase,
  claimRequestDigest,
  csrfMatches,
  decodeBindingKey,
  openClaimBinding,
  sealClaimReturnHandoff,
  type ClaimErrorCode,
} from "@/lib/claims";
import { isSameOriginBrowserRequest } from "@/lib/claims/request-origin";
import {
  LINK_INITIATION_COOKIE,
  LINK_INITIATION_HINT_COOKIE,
  linkInitiationEnabled,
  openLinkInitiationBinding,
} from "@/lib/link-initiation";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

function fail(error: ClaimErrorCode) {
  const { status, body } = claimErrorBody(error);
  return NextResponse.json(body, { status, headers: CLAIM_RESPONSE_HEADERS });
}

function notEligible(status: "not_eligible" | "wrong_account" = "not_eligible") {
  return NextResponse.json({ status }, { status: 409, headers: CLAIM_RESPONSE_HEADERS });
}

/**
 * Complete a fresh Atum-origin claim after provider consent without a second
 * Atum consent control.
 *
 * The request body contributes no authority. The authenticated session,
 * encrypted claim possession binding, encrypted initiation binding, and the
 * database's live same-user/same-app/freshness checks own the decision.
 */
export async function POST(request: Request) {
  if (!isSameOriginBrowserRequest(request)) return fail("invalid_request");
  if (!linkInitiationEnabled()) return notEligible();

  const auth = await createClient();
  const service = createServiceRoleClient();
  const bindingKey = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY);
  if (!auth || !service || !bindingKey) return fail("temporarily_unavailable");

  const { data: { user } } = await auth.auth.getUser();
  if (!user) return fail("unauthorized");

  const jar = await cookies();
  const binding = openClaimBinding(jar.get(CLAIM_BINDING_COOKIE)?.value, bindingKey);
  if (!binding || (binding.user_id !== null && binding.user_id !== user.id)) {
    return fail("invalid_request");
  }
  if (!csrfMatches(request.headers.get("x-atum-claim-csrf"), binding.csrf)) {
    return fail("invalid_request");
  }

  const rawInitiation = jar.get(LINK_INITIATION_COOKIE)?.value;
  const initiation = openLinkInitiationBinding(rawInitiation, bindingKey);
  if (!initiation) {
    const response = notEligible();
    // A sealed binding that can no longer be opened cannot support the manual
    // recovery route either. Clear only this malformed state so Connect can
    // fall back to a claim-only redemption instead of deterministically failing.
    if (rawInitiation) {
      response.cookies.set(LINK_INITIATION_COOKIE, "", { httpOnly: true, path: "/", maxAge: 0 });
      response.cookies.set(LINK_INITIATION_HINT_COOKIE, "", { path: "/link/claim", maxAge: 0 });
    }
    return response;
  }
  if (initiation.user_id !== user.id) return notEligible("wrong_account");

  const idempotencyKey = `redeem-${binding.claim_id}`;
  const { data, error } = await service.schema("atum").rpc("autocomplete_app_claim", {
    target_claim_id: binding.claim_id,
    target_user_id: user.id,
    stable_idempotency_key: idempotencyKey,
    canonical_request_digest: claimRequestDigest("claim.redeem", {
      claim_id: binding.claim_id,
      user_id: user.id,
    }),
    target_initiation_id: initiation.initiation_id,
    silent_window_seconds: 600,
  });
  if (error) {
    if (error.message.includes("link_initiation_not_eligible")) return notEligible();
    return fail(claimErrorFromDatabase(error.message));
  }

  const result = data as {
    claim_id?: string;
    installation_id?: string;
    redeemed_at?: string;
  } | null;
  if (!result?.claim_id || !result.installation_id || !result.redeemed_at) {
    return fail("temporarily_unavailable");
  }

  const response = NextResponse.json(
    {
      profile: CLAIM_PROFILE,
      claim_id: result.claim_id,
      status: "redeemed",
      installation_id: result.installation_id,
      redeemed_at: result.redeemed_at,
    },
    { status: 200, headers: CLAIM_RESPONSE_HEADERS },
  );
  response.cookies.set(CLAIM_BINDING_COOKIE, "", { httpOnly: true, path: "/", maxAge: 0 });
  response.cookies.set(LINK_INITIATION_COOKIE, "", { httpOnly: true, path: "/", maxAge: 0 });
  response.cookies.set(LINK_INITIATION_HINT_COOKIE, "", { path: "/link/claim", maxAge: 0 });
  response.cookies.set(
    CLAIM_RETURN_COOKIE,
    sealClaimReturnHandoff({
      claim_id: result.claim_id,
      user_id: user.id,
      csrf: binding.csrf,
      consumed: false,
      issued_at: Date.now(),
    }, bindingKey),
    {
      httpOnly: true,
      sameSite: "strict",
      secure: process.env.NODE_ENV === "production",
      path: "/api/identity/claims/complete",
      maxAge: 600,
    },
  );
  return response;
}
