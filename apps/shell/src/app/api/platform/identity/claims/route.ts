import "server-only";

import { NextResponse } from "next/server";
import {
  CLAIM_PROFILE,
  BOUND_CLAIM_PROFILE,
  CLAIM_RESPONSE_HEADERS,
  claimErrorBody,
  claimErrorFromDatabase,
  claimRedemptionUri,
  claimRequestDigest,
  mintClaimToken,
  parseClaimCreateRequest,
  type ClaimErrorCode,
} from "@/lib/claims";
import { authenticateClaimApp, readBearer, readClaimJson } from "@/lib/claims/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { linkInitiationTokenHash } from "@/lib/link-initiation";
import { matrixAppLinkingEnabled } from "@/lib/matrix-link-initiation";

export const runtime = "nodejs";

function fail(error: ClaimErrorCode) {
  const { status, body } = claimErrorBody(error);
  return NextResponse.json(body, { status, headers: CLAIM_RESPONSE_HEADERS });
}

/** Frozen v1 create and v2 provider-bound create. Scope: identity.claim.create. */
export async function POST(request: Request) {
  const service = createServiceRoleClient();
  if (!service) return fail("temporarily_unavailable");

  const app = await authenticateClaimApp(service, readBearer(request), "identity.claim.create");
  if (typeof app === "string") return fail(app);

  const json = await readClaimJson(request);
  if (json === null) return fail("invalid_request");
  const body = parseClaimCreateRequest(json);
  if (typeof body === "string") return fail(body);
  const bound = body.link_attempt !== undefined;
  if (bound && !matrixAppLinkingEnabled()) return fail("app_claims_disabled");
  const profile = bound ? BOUND_CLAIM_PROFILE : CLAIM_PROFILE;
  const attemptHash = bound ? linkInitiationTokenHash(body.link_attempt!) : undefined;

  const redemptionUri = claimRedemptionUri();
  if (!redemptionUri) return fail("temporarily_unavailable");

  // The raw token exists only in this request's memory and in the response.
  // Only its digest is ever handed to the database.
  const { token, tokenHash } = mintClaimToken();
  const digest = claimRequestDigest("claim.create", {
    app_version_id: app.appVersionId,
    external_account_ref_hash: body.external_account_ref_hash,
    return_uri: body.return_uri,
    ttl_seconds: body.ttl_seconds,
    ...(attemptHash ? { link_attempt_hash: attemptHash } : {}),
  });

  const { data, error } = await service.schema("atum").rpc(bound ? "create_bound_app_claim" : "create_app_claim", {
    target_app_id: app.appId,
    target_app_version_id: app.appVersionId,
    candidate_external_account_ref: body.external_account_ref_hash,
    stable_idempotency_key: body.idempotency_key,
    requested_ttl_seconds: body.ttl_seconds,
    candidate_return_uri: body.return_uri,
    candidate_token_hash: tokenHash,
    canonical_request_digest: digest,
    ...(bound ? { candidate_link_attempt_hash: attemptHash } : {}),
  });
  if (error) return fail(claimErrorFromDatabase(error.message));

  const result = data as { claim_id?: string; expires_at?: string; replay?: boolean } | null;
  if (!result?.claim_id || !result.expires_at) return fail("temporarily_unavailable");

  // A replay never returns recoverable token material. The app must have kept
  // the original 201 response or must create a replacement claim.
  if (result.replay) {
    return NextResponse.json(
      {
        profile,
        claim_id: result.claim_id,
        expires_at: result.expires_at,
        token_returned: false,
      },
      { status: 200, headers: CLAIM_RESPONSE_HEADERS },
    );
  }

  return NextResponse.json(
    {
      profile,
      claim_id: result.claim_id,
      claim_token: token,
      status: "pending",
      expires_at: result.expires_at,
      redemption_uri: redemptionUri,
    },
    { status: 201, headers: CLAIM_RESPONSE_HEADERS },
  );
}
