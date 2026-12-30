import "server-only";
import { randomBytes } from "node:crypto";
import { NextResponse } from "next/server";
import { claimTokenHash, CLAIM_RESPONSE_HEADERS, UUID_PATTERN } from "@/lib/claims";
import { readClaimJson } from "@/lib/claims/server";
import { isSameOriginBrowserRequest } from "@/lib/claims/request-origin";
import { linkInitiationTokenHash } from "@/lib/link-initiation";
import { matrixAppLinkingEnabled } from "@/lib/matrix-link-initiation";
import { isMatrixLinkReturnUri } from "@/lib/matrix-link-return";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export async function POST(request: Request) {
  const fail = () => NextResponse.json({ error: "handoff_unavailable" }, { status: 400, headers: CLAIM_RESPONSE_HEADERS });
  if (!isSameOriginBrowserRequest(request) || !matrixAppLinkingEnabled()) return fail();
  const input = await readClaimJson(request);
  if (!input || typeof input !== "object" || Array.isArray(input) || Object.keys(input).length !== 1
    || !("claim_token" in input) || typeof input.claim_token !== "string" || !/^[A-Za-z0-9_-]{43,128}$/.test(input.claim_token)) return fail();
  const service = createServiceRoleClient();
  if (!service) return fail();
  try {
    const code = randomBytes(32).toString("base64url");
    const { data, error } = await service.schema("atum").rpc("matrix_attach_app_claim", {
      candidate_token_hash: claimTokenHash(input.claim_token), candidate_return_code_hash: linkInitiationTokenHash(code),
    });
    if (error || !isMatrixLinkReturnUri(data?.redirect_uri) || typeof data?.initiation_id !== "string"
      || !UUID_PATTERN.test(data.initiation_id)) return fail();
    const redirect = new URL(data.redirect_uri);
    redirect.searchParams.set("code", code);
    redirect.searchParams.set("initiation_id", data.initiation_id);
    return NextResponse.json({ redirect: redirect.href }, { headers: CLAIM_RESPONSE_HEADERS });
  } catch { return fail(); }
}
