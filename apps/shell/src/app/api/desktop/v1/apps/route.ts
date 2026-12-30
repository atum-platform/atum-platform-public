import "server-only";

import { listRegisteredApps } from "@/lib/app-registry";
import { readListingAppIcons, resolveAppCatalogEntry, type AppCatalogEntry } from "@/lib/app-manifest";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { consumeAppSurface } from "@/lib/rate-limit";
import { withActor } from "../_lib/app-surface-handlers";
import { desktopError, desktopJson } from "@/lib/desktop-http";

/** Account-filtered discovery; per-app manifests retain main-only launch/network data. */
export function GET(request: Request) {
  return withActor(request, async actor => {
    const service = createServiceRoleClient();
    if (!service) return desktopError(request, "temporarily_unavailable");
    const limit = await consumeAppSurface(service, actor).catch(() => null);
    if (!limit) return desktopError(request, "temporarily_unavailable");
    if (!limit.allowed) return desktopError(request, "rate_limited", { retryAfterMs: limit.retryAfterSeconds * 1000 });
    try {
      // One listing (plan 2.5 P1-6). This route keeps its own error policy: any app that cannot
      // be read fails the whole response, so a snapshot row lost to a failed read does too.
      const listing = await listRegisteredApps(service);
      if (listing.status !== "ready" || listing.unavailable > 0) return desktopError(request, "temporarily_unavailable");
      const publishedIcons = await readListingAppIcons(service, listing);
      const resolutions = await Promise.all(listing.apps.map(entry => resolveAppCatalogEntry({
        app: entry.slug, userId: actor, service, publicOrigin: new URL(request.url).origin,
        ...(entry.resolution ? { resolved: entry.resolution } : {}),
        ...(publishedIcons ? { publishedIcons } : {}),
      })));
      const apps: AppCatalogEntry[] = [];
      for (const result of resolutions) {
        if (result.status === "temporarily_unavailable" || result.status === "forbidden") return desktopError(request, result.status);
        if (result.status === "ready" && result.registered.runtimeKind === "remote") apps.push(result.catalog);
      }
      return desktopJson({ apps });
    } catch { return desktopError(request, "temporarily_unavailable"); }
  });
}
