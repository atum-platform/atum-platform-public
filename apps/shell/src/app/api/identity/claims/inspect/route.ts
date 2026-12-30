import "server-only";

import { NextResponse } from "next/server";
import {
  CLAIM_BINDING_COOKIE,
  CLAIM_PROFILE,
  CLAIM_RESPONSE_HEADERS,
  claimErrorBody,
  claimTokenHash,
  decodeBindingKey,
  mintCsrfToken,
  parseClaimInspectRequest,
  sealClaimBinding,
  type ClaimErrorCode,
} from "@/lib/claims";
import { readClaimJson } from "@/lib/claims/server";
import { isSameOriginBrowserRequest } from "@/lib/claims/request-origin";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

const BINDING_TTL_SECONDS = 900;

function fail(error: ClaimErrorCode) {
  const { status, body } = claimErrorBody(error);
  return NextResponse.json(body, { status, headers: CLAIM_RESPONSE_HEADERS });
}

/**
 * Every unknown, malformed, terminal, or expired claim collapses to exactly
 * this response so an unauthenticated caller cannot probe for live claims.
 */
function collapsed() {
  return fail("claim_not_found");
}

function isMissingAuthSession(error: unknown) {
  if (!error || typeof error !== "object") return false;
  const candidate = error as { name?: unknown; message?: unknown };
  return candidate.name === "AuthSessionMissingError"
    || (typeof candidate.message === "string" && candidate.message.toLowerCase().includes("auth session missing"));
}

/**
 * atum.claims/1 `claim.inspect`. Same-origin browser endpoint. It exchanges a
 * fragment-delivered token for server-owned registry metadata and establishes
 * the encrypted possession binding that redemption later requires.
 */
export async function POST(request: Request) {
  if (!isSameOriginBrowserRequest(request)) return collapsed();

  const service = createServiceRoleClient();
  const bindingKey = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY);
  if (!service || !bindingKey) return fail("temporarily_unavailable");

  const json = await readClaimJson(request);
  if (json === null) return fail("invalid_request");
  const body = parseClaimInspectRequest(json);
  if (typeof body === "string") {
    // A malformed token must not be distinguishable from an unknown one.
    return body === "unsupported_claim_profile" ? fail(body) : collapsed();
  }

  const { data, error } = await service.schema("atum").rpc("inspect_app_claim", {
    candidate_token_hash: claimTokenHash(body.claim_token),
  });
  if (error) return fail("temporarily_unavailable");

  const claim = data as {
    claim_id?: string;
    expires_at?: string;
    app_slug?: string;
    app_display_name?: string;
  } | null;
  if (!claim?.claim_id || !claim.expires_at || !claim.app_slug || !claim.app_display_name) {
    return collapsed();
  }

  const csrf = mintCsrfToken();
  // If inspection already has an authenticated browser session, lock the
  // possession artifact to that account. A signed-out flow remains a bearer
  // handoff until its first authenticated confirmation.
  const auth = await createClient();
  let user: { id: string } | null = null;
  if (auth) {
    try {
      const authResult = await auth.auth.getUser();
      if (authResult.error && !isMissingAuthSession(authResult.error)) {
        return fail("temporarily_unavailable");
      }
      user = authResult.data.user;
    } catch {
      return fail("temporarily_unavailable");
    }
  }
  const response = NextResponse.json(
    {
      profile: CLAIM_PROFILE,
      claim_id: claim.claim_id,
      status: "pending",
      expires_at: claim.expires_at,
      app: { slug: claim.app_slug, display_name: claim.app_display_name },
    },
    { status: 200, headers: CLAIM_RESPONSE_HEADERS },
  );
  // The browser holds ciphertext only; the claim ID it will later present is
  // compared against the copy sealed here.
  response.cookies.set(CLAIM_BINDING_COOKIE, sealClaimBinding(
    { claim_id: claim.claim_id, user_id: user?.id ?? null, csrf, issued_at: Date.now() },
    bindingKey,
  ), {
    httpOnly: true,
    sameSite: "lax",
    secure: process.env.NODE_ENV === "production",
    path: "/",
    maxAge: BINDING_TTL_SECONDS,
  });
  response.headers.set("x-atum-claim-csrf", csrf);
  return response;
}
