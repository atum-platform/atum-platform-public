import "server-only";

import { logCatalogOmitted } from "../app-catalog-omission";
import { outboundAppCredential, sha256Hex } from "../app-credentials";
import { resolveAppRegistration } from "../app-registration";
import {
  appRegistrationResolution,
  appRegistryMode,
  recordAppRegistryShadowFollowUp,
  resolveVerifiedApp,
  verifiedRuntimeDifference,
} from "../app-registry";
import { isAllowedProviderBaseUrl, providerEndpoint } from "../provider-http";
import { createServiceRoleClient } from "../supabase/service";
import type { SupabaseClient } from "@supabase/supabase-js";

export const isAllowedSpecialistBaseUrl = isAllowedProviderBaseUrl;
export const specialistEndpoint = providerEndpoint;

/** The existing DB resolver is the sole runtime/credential/version authority. */
export async function getSpecialistServiceConfig(
  specialist: string,
  service: SupabaseClient | null = createServiceRoleClient(),
  pinnedVersionId?: string | null,
  environment: NodeJS.ProcessEnv = process.env,
) {
  if (!service) throw new Error("app_runtime_unavailable");
  // `off` is today's call, unchanged. In `shadow` and `enforce` the same resolution also
  // carries the verified tuple that the runtime row is bound to below.
  const verifiedApp = appRegistryMode(environment) === "off" ? null : await resolveVerifiedApp(specialist, service, environment);
  const registration = verifiedApp ? appRegistrationResolution(verifiedApp) : await resolveAppRegistration(specialist, service, environment);
  if (registration.status === "temporarily_unavailable") throw new Error("app_runtime_unavailable");
  // A not-ready registration was already logged by the resolver with its own reason.
  if (registration.status !== "ready") return null;
  const slug = registration.specialist.id;
  if (pinnedVersionId !== undefined && pinnedVersionId !== registration.appVersionId) {
    logCatalogOmitted(slug, "pinned_version_changed");
    return null;
  }
  const credential = outboundAppCredential(specialist, environment);
  const { data, error } = await service.schema("atum").rpc("resolve_app_runtime", {
    candidate_secret_hash: credential ? sha256Hex(credential.token) : null,
    expected_app_slug: specialist, required_scope: "invoke",
  });
  if (error) {
    logCatalogOmitted(slug, "lookup_failed");
    throw new Error("app_runtime_unavailable");
  }
  const runtime = Array.isArray(data) && data.length === 1 ? data[0] : null;
  // Compare before the existing guard rejects protocol or pin drift. In shadow
  // those refusals are still evidence about the runtime read.
  if (verifiedApp?.status === "ready" && verifiedApp.mode === "shadow") {
    const difference = !runtime ? "missing" : verifiedApp.shadow?.status === "ready"
      ? verifiedRuntimeDifference(verifiedApp.shadow.verified.tuple, runtime) : null;
    recordAppRegistryShadowFollowUp(verifiedApp, "runtime", difference && `runtime_mismatch:${difference}`);
  }
  if (!runtime || runtime.app_id !== registration.appId || runtime.app_version_id !== registration.appVersionId
    || runtime.app_slug !== specialist || runtime.protocol_version !== 0) {
    logCatalogOmitted(slug, "runtime_mismatch");
    return null;
  }
  // Runtime bound at egress (P0-1): what is called is the tuple that was verified. Skipped in `off`.
  if (verifiedApp?.status === "ready" && verifiedApp.mode === "enforce"
    && (!verifiedApp.verified || verifiedRuntimeDifference(verifiedApp.verified.tuple, runtime) !== null)) {
    logCatalogOmitted(slug, "runtime_mismatch");
    return null;
  }
  if (runtime.runtime_kind === "internal") return { kind: "internal" as const, ...registration };
  if (runtime.runtime_kind === "remote" && credential && typeof runtime.runtime_base_url === "string") {
    try {
      const baseUrl = new URL(runtime.runtime_base_url);
      if (isAllowedProviderBaseUrl(baseUrl)) return { kind: "remote" as const, baseUrl, token: credential.token, ...registration };
    } catch { /* an unparsable runtime URL is unusable, like a disallowed one */ }
  }
  logCatalogOmitted(slug, "runtime_unusable");
  return null;
}
