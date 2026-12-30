import "server-only";

import { NextResponse } from "next/server";
import {
  CLAIM_PROFILE,
  CLAIM_RESPONSE_HEADERS,
  claimErrorBody,
  claimErrorFromDatabase,
  claimRequestDigest,
  parseClaimRevokeRequest,
  type ClaimErrorCode,
} from "@/lib/claims";
import { authenticateClaimApp, readBearer, readClaimJson } from "@/lib/claims/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

function fail(error: ClaimErrorCode) {
  const { status, body } = claimErrorBody(error);
  return NextResponse.json(body, { status, headers: CLAIM_RESPONSE_HEADERS });
}

/** atum.claims/1 `claim.revoke`. Scope: identity.claim.revoke. */
export async function POST(request: Request) {
  const service = createServiceRoleClient();
  if (!service) return fail("temporarily_unavailable");

  const app = await authenticateClaimApp(service, readBearer(request), "identity.claim.revoke");
  if (typeof app === "string") return fail(app);

  const json = await readClaimJson(request);
  if (json === null) return fail("invalid_request");
  const body = parseClaimRevokeRequest(json);
  if (typeof body === "string") return fail(body);

  const { data, error } = await service.schema("atum").rpc("revoke_app_claim", {
    target_app_id: app.appId,
    target_app_version_id: app.appVersionId,
    target_claim_id: body.claim_id,
    stable_idempotency_key: body.idempotency_key,
    canonical_request_digest: claimRequestDigest("claim.revoke", {
      app_version_id: app.appVersionId,
      claim_id: body.claim_id,
      reason: body.reason,
    }),
    candidate_reason: body.reason,
  });
  if (error) return fail(claimErrorFromDatabase(error.message));

  const result = data as { claim_id?: string; revoked_at?: string } | null;
  if (!result?.claim_id || !result.revoked_at) return fail("temporarily_unavailable");

  return NextResponse.json(
    {
      profile: CLAIM_PROFILE,
      claim_id: result.claim_id,
      status: "revoked",
      revoked_at: result.revoked_at,
    },
    { status: 200, headers: CLAIM_RESPONSE_HEADERS },
  );
}
