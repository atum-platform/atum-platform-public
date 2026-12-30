import "server-only";

import { registrationAuthorizeUrl } from "@/lib/app-match";
import { appSlug } from "@/lib/app-connections";
import { readAppConnectionState, type AppLinkStateError } from "@/lib/app-link-state";
import { readAppLinkAttemptState } from "@/lib/app-link-attempt-state";
import { linkInitiationEnabled } from "@/lib/link-initiation";
import { configuredAppRegistration, resolveAppRegistration } from "@/lib/app-registration";
import { appIdentityBySlug } from "@/lib/app-registry";
import { createServiceRoleClient } from "@/lib/supabase/service";
import type { NextResponse } from "next/server";
import { authorizeDesktop, desktopError, desktopJson, type DesktopIdentity } from "@/lib/desktop-http";

type ActorHandler = (actorUserId: string, identity: DesktopIdentity) => Promise<NextResponse>;

export async function withActor(
  request: Request,
  handler: ActorHandler,
  options: { bootstrap?: boolean } = {},
) {
  const auth = await authorizeDesktop(request, options);
  if (auth.response) return auth.response;
  try {
    return await handler(auth.userId, auth.identity);
  } catch (error) {
    console.error("desktop-app-surface: unexpected failure", {
      error_type: error instanceof Error ? error.name : typeof error,
    });
    return desktopError(request, "internal_error");
  }
}

function linkStateFailure(request: Request, error: AppLinkStateError) {
  return desktopError(request, error === "membership_inactive" ? "forbidden" : "temporarily_unavailable");
}

/**
 * The lifecycle authority is the first read for every desktop Connect flow.
 * Candidate discovery is deliberately separate: it may make the offer smarter,
 * but it cannot establish, erase, or stand in for a settled account link.
 */
export function handleAppConnectStatus(request: Request, app: string) {
  return withActor(request, async (actor) => {
    const slug = appSlug(app);
    if (slug === null) return desktopError(request, "not_found");
    const service = createServiceRoleClient();
    if (!service) return desktopError(request, "temporarily_unavailable");
    // The slug pre-check is an identity lookup (plan 2.6): any app the database knows, enabled
    // or not, with the bundle as a fallback for `missing` only. An outage is never "no such app".
    const identity = await appIdentityBySlug(slug, service);
    if (identity.status === "unavailable") return desktopError(request, "temporarily_unavailable");
    if (identity.status === "missing") return desktopError(request, "not_found");
    const id = identity.value.appId;
    // A legacy app keeps its bundled connection lane as the hint for an unavailable version;
    // a database-only app has no bundled rule.
    let legacy;
    try {
      const entry = configuredAppRegistration(slug);
      legacy = entry && entry.appId === id ? entry : null;
    } catch {
      return desktopError(request, "temporarily_unavailable");
    }
    // Resolve the DB-pinned registration before admitting version-sensitive reads
    // (Guardrail G7): never consult unpinned staged capability.
    const registered = identity.value.source === "database" && (identity.value.status === "disabled" || !identity.value.hasPin)
      ? { status: "feature_unavailable" as const }
      : await resolveAppRegistration(slug, service);
    if (registered.status === "temporarily_unavailable") return desktopError(request, registered.status);
    if (registered.status === "not_found" && identity.value.source === "bundled") return desktopError(request, "not_found");
    if (registered.status === "ready" && registered.appId !== id) return desktopError(request, "temporarily_unavailable");
    if (registered.status !== "ready" && legacy?.connection === null && identity.value.source === "bundled") {
      return desktopError(request, "not_found");
    }
    const result = await readAppConnectionState(actor, service, id);
    if ("error" in result) return linkStateFailure(request, result.error);
    // A database-only app whose version cannot be served shows only an existing link's status.
    if (registered.status !== "ready" && !legacy?.connection && result.state === "never_linked") {
      return desktopError(request, "not_found");
    }
    if (registered.status === "ready" && registered.registration.connection === null) {
      // Removing `connection` in a successor blocks new connect initiation, while
      // preserving existing linked-member status visibility.
      if (result.state !== "linked") return desktopError(request, "not_found");
      return desktopJson({
        status: result.state,
        connection_required: result.connectionRequired,
        available: result.available,
        readiness: result.readiness,
        connect_available: false,
        browser_step: "idle",
      });
    }
    const available = result.available && registered.status === "ready";
    const selectedAuthorizeUrl = registered.status === "ready"
      ? registrationAuthorizeUrl(registered.registration)
      : null;
    const projection = {
      status: result.state, connection_required: result.connectionRequired,
      available, readiness: result.readiness,
      connect_available: available && linkInitiationEnabled() && selectedAuthorizeUrl !== null,
      ...(result.cleanup ? { cleanup: result.cleanup } : {}),
    };
    if (result.state === "linked") return desktopJson({ ...projection, browser_step: "idle" });
    const attempt = await readAppLinkAttemptState(actor, service, id);
    if ("error" in attempt) {
      return desktopError(request, attempt.error === "membership_inactive" ? "forbidden" : "temporarily_unavailable");
    }
    return desktopJson({ ...projection, browser_step: attempt.browserStep });
  });
}
