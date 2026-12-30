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
  parseClaimRedeemRequest,
  sealClaimReturnHandoff,
  type ClaimErrorCode,
} from "@/lib/claims";
import { readClaimJson } from "@/lib/claims/server";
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

/**
 * atum.claims/1 `claim.redeem`.
 *
 * The redeeming user, the app, and the app-local account all come from
 * authenticated server context and from the claim row. The body contributes
 * only a claim ID to compare against the sealed possession binding, an
 * explicit confirmation, and an idempotency key.
 */
export async function POST(request: Request) {
  // Cross-site POSTs are rejected before any claim state is touched.
  if (!isSameOriginBrowserRequest(request)) return fail("invalid_request");

  const auth = await createClient();
  const service = createServiceRoleClient();
  const bindingKey = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY);
  if (!auth || !service || !bindingKey) return fail("temporarily_unavailable");

  const { data: { user } } = await auth.auth.getUser();
  if (!user) return fail("unauthorized");

  const json = await readClaimJson(request);
  if (json === null) return fail("invalid_request");
  const body = parseClaimRedeemRequest(json);
  if (typeof body === "string") return fail(body);

  const jar = await cookies();
  const binding = openClaimBinding(jar.get(CLAIM_BINDING_COOKIE)?.value, bindingKey);
  // Missing, stale, authenticated-account-swapped, and claim-ID-substituted
  // bindings all fail as one class, with no link, audit, or outbox side effect.
  if (!binding) return fail("invalid_request");
  if (binding.claim_id !== body.claim_id) return fail("invalid_request");
  if (binding.user_id !== null && binding.user_id !== user.id) return fail("invalid_request");
  if (!csrfMatches(request.headers.get("x-atum-claim-csrf"), binding.csrf)) return fail("invalid_request");

  const initiationEnabled = linkInitiationEnabled();
  const rawInitiation = jar.get(LINK_INITIATION_COOKIE)?.value;
  const initiation = initiationEnabled
    ? openLinkInitiationBinding(rawInitiation, bindingKey)
    : null;
  if (initiationEnabled && rawInitiation && !initiation) return fail("invalid_request");
  if (initiation && initiation.user_id !== user.id) return fail("invalid_request");

  const redeemArgs = {
    target_claim_id: body.claim_id,
    target_user_id: user.id,
    stable_idempotency_key: body.idempotency_key,
    canonical_request_digest: claimRequestDigest("claim.redeem", {
      claim_id: body.claim_id,
      user_id: user.id,
    }),
    ...(initiationEnabled ? { target_initiation_id: initiation?.initiation_id ?? null } : {}),
  };
  const { data, error } = await service.schema("atum").rpc("redeem_app_claim", redeemArgs);
  if (error) return fail(claimErrorFromDatabase(error.message));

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
  // The binding is single-purpose; it must not survive a completed redemption.
  response.cookies.set(CLAIM_BINDING_COOKIE, "", { httpOnly: true, path: "/", maxAge: 0 });
  if (initiationEnabled) {
    response.cookies.set(LINK_INITIATION_COOKIE, "", { httpOnly: true, path: "/", maxAge: 0 });
    response.cookies.set(LINK_INITIATION_HINT_COOKIE, "", { path: "/link/claim", maxAge: 0 });
  }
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
