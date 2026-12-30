import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";
import { authenticateDatabaseInboundApp } from "@/lib/app-credential-auth";
import { readBoundedJson } from "@/lib/http-body";
import { UUID_PATTERN, type ClaimErrorCode } from "./index";

/**
 * Claim operations are always attributed to the app version that is active at
 * the moment of the call. The app never supplies its own identity, app ID, or
 * version: both come from the credential and the server-owned registry.
 */
export async function authenticateClaimApp(
  service: SupabaseClient,
  bearer: string,
  requiredScope: string,
): Promise<{ appId: string; appVersionId: string } | ClaimErrorCode> {
  if (!bearer) return "unauthorized";
  const credential = await authenticateDatabaseInboundApp(service, bearer);
  if (!credential) return "unauthorized";
  if (!credential.scopes.includes(requiredScope)) return "insufficient_scope";
  const { data, error } = await service
    .schema("atum")
    .from("apps")
    .select("active_version_id, status")
    .eq("id", credential.appUuid)
    .maybeSingle();
  if (error) return "temporarily_unavailable";
  const appVersionId = typeof data?.active_version_id === "string" ? data.active_version_id : "";
  if (!data || data.status !== "active" || !UUID_PATTERN.test(appVersionId)) return "app_claims_disabled";
  return { appId: credential.appUuid, appVersionId };
}

export function readBearer(request: Request) {
  return (request.headers.get("authorization") ?? "").match(/^Bearer\s+(.+)$/iu)?.[1]?.trim() ?? "";
}

/** Bounded body read. Oversized payloads are a resource-exhaustion vector. */
export async function readClaimJson(request: Request, limitBytes = 8_192): Promise<unknown | null> {
  try {
    return await readBoundedJson(request, limitBytes, { checkContentLength: "numeric" });
  } catch {
    return null;
  }
}
