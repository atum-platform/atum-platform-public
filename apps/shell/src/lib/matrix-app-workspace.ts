import "server-only";
import type { SupabaseClient } from "@supabase/supabase-js";
import { APP_CHIPS_NEGOTIATION_HEADER, APP_ROUTE_REVIEW_NEGOTIATION_HEADER, supportsAppRouteReview, APP_INTAKE_DIRECT_PROFILE, APP_INTAKE_NEGOTIATION_HEADER, APP_MANAGE_NEGOTIATION_HEADER, APP_MANAGE_PROFILE, APP_PANEL_NEGOTIATION_HEADER, APP_PANEL_PROFILE, APP_LAUNCH_NEGOTIATION_HEADER, PANEL_CONTEXT_NEGOTIATION_HEADER, PANEL_CONTEXT_PROFILE, supportsAppChatChips, supportsAppLaunchV2, APP_CATALOG_PROFILE, APP_WORKSPACE_PROFILE, LOOK_PACK_NEGOTIATION_HEADER, LOOK_PACK_NEGOTIATION_VALUE,
  AppAboutSchema, type AppAbout, BotApiLaunchStatusSchema, AppCatalogSchema, AppWorkspaceSchema, AppLaunchIssueResponseSchema, AppSlugSchema, MatrixAppLaunchRequestSchema,
  type AppCatalog, RemoteAppNetworkOriginSchema } from "@atum/protocol";
import { readMatrixAppHistory } from "./app-history";
import { logCatalogOmitted } from "./app-catalog-omission";
import { MatrixAuthorityError, type MatrixAppWorkspace } from "./matrix-authority";
import { type AppRegistration } from "./app-registration";
import { APP_CATALOG_MAX_ENTRIES, listRegisteredApps, type ListedApp } from "./app-registry";
import { readMatrixAppConnectionStatesBatch } from "./app-link-state";
import { appBotCatalogOnce, readListingAppIcons, resolveAppCatalogEntry, resolveAppManifest, type AppManifestInput } from "./app-manifest";
import {
  readRosterPlaceholders,
  rosterPlaceholderApps,
  rosterPlaceholderCount,
  rosterPlaceholderIconDigests,
} from "./roster-placeholders";
import { readRosterPolicy, rosterPolicyEntry } from "./roster-policy";
import { launchIssuerOrigin, launchIssueErrorFromDatabase, mintLaunchCode } from "./app-launch";
import { consumeAppLaunchIssue, consumeAppManifest, consumeAppSurface } from "./rate-limit";
import { readAppLooks } from "./look-packs/repository";

/**
 * Defence-in-depth projection of `presentation.about` into catalog descriptors only.
 * A malformed About block omits all five About fields for that app (never emitting a
 * malformed legal URL that would block iOS onboarding) and logs a payload-free line.
 */
function projectCatalogAbout(slug: string, about: unknown): AppAbout | undefined {
  if (about === undefined) return undefined;
  const parsed = AppAboutSchema.safeParse(about);
  if (parsed.success) return parsed.data;
  const safeSlug = AppSlugSchema.safeParse(slug);
  console.warn(`[apps] about_invalid app=${safeSlug.success ? safeSlug.data : "unknown"}`);
  return undefined;
}

/** Fixed native routes only; matrixDomainHandler owns authentication exactly once. */
export function matrixAppWorkspace(getService: () => SupabaseClient | null,
  getEnvironment: () => NodeJS.ProcessEnv = () => process.env,
  fetchProvider?: Parameters<typeof readMatrixAppHistory>[0]["fetchProvider"]): MatrixAppWorkspace {
  return async (owner, resource, input, request, transport) => {
    const environment = getEnvironment();
    const includeLooks = request?.headers.get(LOOK_PACK_NEGOTIATION_HEADER) === LOOK_PACK_NEGOTIATION_VALUE;
    if (environment.ATUM_MATRIX_APP_WORKSPACE_ENABLED !== "true") throw new MatrixAuthorityError(503);
    const service = getService();
    const publicOrigin = launchIssuerOrigin(environment);
    const launchProfileV2 = supportsAppLaunchV2(request?.headers.get(APP_LAUNCH_NEGOTIATION_HEADER));
    // The header is a version switch for iOS builds that enforce reviewed routes;
    // it is never sufficient alone. The transport comes from the admitted MAS client.
    const reviewedRoutes = transport === "ios" && supportsAppRouteReview(request?.headers.get(APP_ROUTE_REVIEW_NEGOTIATION_HEADER));
    if (!service || !publicOrigin) throw new MatrixAuthorityError(503);
    const base = { principal: owner.principal, service, environment, publicOrigin };
    // Resolve effective presentation only where the answer carries it (catalog
    // and manifest). An unreadable or malformed policy is unavailable, never an
    // unintended default; launch/history keep their existing fail-before-read
    // validation order.
    const effectiveRosterPolicy = async () => {
      const roster = await readRosterPolicy(service, owner.principal);
      if (roster.status !== "ready") throw new MatrixAuthorityError(503);
      return roster.policy;
    };
    // Namespace principal budgets separately from retiring GoTrue user budgets.
    const actor = `matrix:${owner.principal}`;
    const looksFor = (descriptors: readonly { app: string; app_id: string }[]) => {
      const slugById = new Map(descriptors.map(descriptor => [descriptor.app_id, descriptor.app]));
      return readAppLooks(service, descriptors.map(descriptor => descriptor.app_id), appId => {
        logCatalogOmitted(appId ? slugById.get(appId) ?? null : null, "look_invalid");
      });
    };
    if (resource === "apps") {
      const rate = await consumeAppSurface(service, actor);
      if (!rate.allowed) throw new MatrixAuthorityError(429, undefined, rate.retryAfterSeconds);
      const [rosterPolicy, { rows }] = await Promise.all([
        effectiveRosterPolicy(),
        readRosterPlaceholders(service, environment),
      ]);
      let placeholders = rows;
      // Exclude active identities before truncation, including active apps beyond
      // the cut. Never replace one with a coming-soon row or reserve its slot twice.
      const reservePlaceholders = (active: readonly ListedApp[], limit = APP_CATALOG_MAX_ENTRIES) => {
        const occupied = new Set(active.flatMap(app => [app.slug, app.appId, app.resolution?.appVersionId]));
        const order = (id: string) => rosterPolicyEntry(rosterPolicy, "app", id)?.roster_order ?? 0;
        const eligible = rows.filter(row => !occupied.has(row.app) && !occupied.has(row.app_id)
          && !occupied.has(row.app_version_id)
          && rosterPolicyEntry(rosterPolicy, "app", row.app_id)?.roster_state === "coming_soon");
        if (eligible.length > limit) {
          console.warn(`[apps] catalog_budget_exceeded count=${eligible.length + active.length} limit=${APP_CATALOG_MAX_ENTRIES}`);
          eligible.sort((a, b) => order(a.app_id) - order(b.app_id) || a.app_id.localeCompare(b.app_id));
        }
        placeholders = eligible.slice(0, limit);
        return rosterPlaceholderCount(rosterPolicy, placeholders);
      };
      // One listing (plan 2.5 P1-6): bundled order with the mode `off`, one verified snapshot in
      // `enforce`. The placeholders this owner will see share the 100-entry wire budget.
      const listing = await listRegisteredApps(service, environment, {
        reserve: reservePlaceholders,
        rosterOrder: appId => rosterPolicyEntry(rosterPolicy, "app", appId)?.roster_order,
      });
      if (listing.status !== "ready") throw new MatrixAuthorityError(503);
      if (listing.mode === "shadow") {
        reservePlaceholders(listing.apps, Math.max(0, APP_CATALOG_MAX_ENTRIES - listing.apps.length));
      }
      // One per-owner bot-catalog read, one published-icons read, and one 0680 batched
      // connection-state preload in parallel (with wrapper-scoped 42883/PGRST202 fallback).
      const botCatalog = appBotCatalogOnce(service, owner.principal);
      if (environment.ATUM_APP_BOTS_ENABLED === "true" && listing.apps.length > 0) {
        void botCatalog();
      }
      const [publishedIcons, connectionStatesBatch] = await Promise.all([
        readListingAppIcons(
          service,
          listing,
          listing.mode === "off" ? [] : rosterPlaceholderIconDigests(rosterPolicy, placeholders, environment),
        ),
        listing.apps.length === 0
          ? Promise.resolve({ status: "ready" as const, states: new Map() })
          : readMatrixAppConnectionStatesBatch(
            owner.principal,
            service,
            listing.apps.map(app => app.appId),
          ),
      ]);
      const preloadedConnectionStates = connectionStatesBatch.status === "ready"
        ? connectionStatesBatch.states
        : connectionStatesBatch.status === "unavailable"
          ? ("unavailable" as const)
          : undefined;
      const entryResults = new Array<Awaited<ReturnType<typeof resolveAppCatalogEntry>>>(listing.apps.length);
      let nextEntry = 0;
      const entryConcurrency = Math.min(8, listing.apps.length);
      await Promise.all(Array.from({ length: entryConcurrency }, async () => {
        while (nextEntry < listing.apps.length) {
          const index = nextEntry++;
          const listed = listing.apps[index]!;
          entryResults[index] = await resolveAppCatalogEntry({
            ...base,
            rosterPolicy,
            app: listed.slug,
            botCatalog,
            ...(listed.resolution ? { resolved: listed.resolution } : {}),
            ...(publishedIcons ? { publishedIcons } : {}),
            ...(preloadedConnectionStates !== undefined ? { preloadedConnectionStates } : {}),
          });
        }
      }));
      const apps: AppCatalog["apps"] = [];
      const resolvedRegistrations = new Map<string, AppRegistration>();
      // Snapshot rows omitted because a read failed count as unavailable, exactly like an entry below.
      let unavailable = listing.unavailable;
      for (let index = 0; index < listing.apps.length; index += 1) {
        const listed = listing.apps[index]!;
        const result = entryResults[index]!;
        if (result.status === "temporarily_unavailable") {
          // One momentarily unreadable app must not blank the whole roster.
          // Omit it, serve the healthy apps, and let the next read retry it.
          // An empty result that only exists because reads failed is still an
          // outage, never a genuine empty catalog.
          logCatalogOmitted(listed.slug, "lookup_failed");
          unavailable += 1;
          continue;
        }
        if (result.status === "ready") {
          resolvedRegistrations.set(result.registered.registration.specialist.id, result.registered.registration);
        }
        // Every caller learns each app's approved web origin at cold start (to recognise
        // its own links before any manifest read). Catalog only; absent without a surface.
        // A registered origin the catalog schema would refuse is omitted for that app, never allowed to fail
        // the whole catalog (registration accepts forms such as a trailing-dot host that the catalog does not).
        const registeredOrigin = result.status === "ready" ? result.registered.registration.surface?.web_origin : undefined;
        const webOrigin = registeredOrigin !== undefined && RemoteAppNetworkOriginSchema.shape.origin.safeParse(registeredOrigin).success
          ? registeredOrigin : undefined;
        const about = result.status === "ready"
          ? projectCatalogAbout(result.descriptor.app, result.registered.registration.presentation?.about)
          : undefined;
        if (result.status === "ready" && result.registered.runtimeKind === "remote")
          apps.push(webOrigin === undefined && about === undefined
            ? result.descriptor
            : { ...result.descriptor, ...(webOrigin === undefined ? {} : { web_origin: webOrigin }), ...(about ?? {}) });
      }
      if (unavailable > 0 && apps.length === 0) throw new MatrixAuthorityError(503);
      // Presentation-only rows exist only for this owner's explicitly written
      // policy; never duplicate an app that has a real approved registration.
      const registered = new Set(apps.flatMap((app: { app: string; app_id: string }) => [app.app, app.app_id]));
      for (const placeholder of rosterPlaceholderApps(
        rosterPolicy,
        publicOrigin,
        undefined,
        environment,
        resolvedRegistrations,
        placeholders,
        listing.mode === "off" ? undefined : publishedIcons,
      )) {
        if (!registered.has(placeholder.app) && !registered.has(placeholder.app_id)) apps.push(placeholder);
      }
      apps.sort((a: { roster_order: number; app_id: string }, b: { roster_order: number; app_id: string }) =>
        a.roster_order - b.roster_order || a.app_id.localeCompare(b.app_id));
      const catalog = AppCatalogSchema.parse({ profile: APP_CATALOG_PROFILE, apps });
      if (!includeLooks) return catalog;
      let looks;
      try { looks = await looksFor(catalog.apps); }
      catch { throw new MatrixAuthorityError(503); }
      // The branch is intentionally standalone from open catalog-v2 PR #676.
      // Negotiated v1 clients strip this additive field; after #676 assembles,
      // the same projection lands on AppDescriptorV2.look.
      return { ...catalog, apps: catalog.apps.map(app => ({ ...app, look: looks.get(app.app_id) ?? null })) };
    }
    if (!AppSlugSchema.safeParse(resource.slug).success) throw new MatrixAuthorityError(400);
    const parsed = resource.action === "launch" ? MatrixAppLaunchRequestSchema.safeParse(input) : null;
    if (parsed && !parsed.success) throw new MatrixAuthorityError(400);
    if (resource.action === "launch" && environment.ATUM_APP_LAUNCH_ENABLED !== "true") throw new MatrixAuthorityError(503);
    const surfaceRate = resource.action === "manifest"
      ? await consumeAppManifest(service, actor)
      : await consumeAppSurface(service, actor);
    if (!surfaceRate.allowed) throw new MatrixAuthorityError(429, undefined, surfaceRate.retryAfterSeconds);
    const result = await resolveAppManifest((resource.action === "manifest"
      ? { ...base, launchProfileV2,
        includeIntakeProfile: request?.headers.get(APP_INTAKE_NEGOTIATION_HEADER) === APP_INTAKE_DIRECT_PROFILE,
        includeChatChips: supportsAppChatChips(request?.headers.get(APP_CHIPS_NEGOTIATION_HEADER)),
        includeAppPanel: request?.headers.get(APP_PANEL_NEGOTIATION_HEADER) === APP_PANEL_PROFILE,
        includeAppManage: request?.headers.get(APP_MANAGE_NEGOTIATION_HEADER) === APP_MANAGE_PROFILE,
        includePanelContext: transport === "desktop"
          && request?.headers.get(PANEL_CONTEXT_NEGOTIATION_HEADER) === PANEL_CONTEXT_PROFILE,
        ...(transport === "ios" ? { iosTransport: true } : {}),
        rosterPolicy: await effectiveRosterPolicy(), app: resource.slug, ...(reviewedRoutes ? { reviewedRoutes } : {}) }
      : { ...base, launchProfileV2, app: resource.slug,
        ...(reviewedRoutes && resource.action === "launch" ? { reviewedRoutes } : {}) }) satisfies AppManifestInput);
    if (result.status !== "ready") throw new MatrixAuthorityError(result.status === "temporarily_unavailable" ? 503 : 403,
      resource.action === "launch" ? "app_unavailable" : undefined);
    const workspace = AppWorkspaceSchema.parse({ profile: APP_WORKSPACE_PROFILE, descriptor: result.descriptor,
      manifest: result.manifest, web_origin: result.web_origin, network_origins: result.network_origins });
    if (resource.action === "manifest") {
      const panelWorkspace = {
        ...workspace,
        ...(result.app_panel === undefined ? {} : { app_panel: result.app_panel }),
        ...(result.app_manage === undefined ? {} : { app_manage: result.app_manage }),
        ...(result.panel_context === undefined ? {} : { panel_context: result.panel_context }),
      };
      if (!includeLooks) return panelWorkspace;
      let looks;
      try { looks = await looksFor([workspace.descriptor]); }
      catch { throw new MatrixAuthorityError(503); }
      return { ...panelWorkspace, descriptor: { ...workspace.descriptor, look: looks.get(workspace.descriptor.app_id) ?? null } };
    }
    if (resource.action === "panel-link") {
      if (request?.method !== "GET" && (!input || typeof input !== "object" || Array.isArray(input) || Object.keys(input).length !== 0))
        throw new MatrixAuthorityError(400);
      const { data, error } = await service.schema("atum").rpc(request?.method === "GET" ? "matrix_bot_panel_read_status" : "matrix_bot_panel_status", {
        p_principal: owner.principal, p_app: workspace.descriptor.app_id,
      });
      if (error) throw new MatrixAuthorityError(503);
      const status = BotApiLaunchStatusSchema.nullable().safeParse(data);
      if (!status.success) throw new MatrixAuthorityError(503);
      return status.data;
    }
    if (resource.action === "history") return readMatrixAppHistory({
      owner, slug: resource.slug, appId: workspace.descriptor.app_id,
      appVersionId: workspace.descriptor.app_version_id, input, service, environment,
      ...(fetchProvider ? { fetchProvider } : {}),
    });
    if (!parsed?.success) throw new MatrixAuthorityError(400);
    if (parsed.data.app_version_id !== workspace.manifest.app.app_version_id)
      throw new MatrixAuthorityError(403, "app_version_incompatible");
    // The reviewed projection also carries hold-only routes (purchase and commerce)
    // that iOS must never open: launch is an explicit allow-list of reviewed ids,
    // checked before the launch budget and before SQL. Fails closed if absent.
    if (reviewedRoutes && !result.reviewedRouteIds?.has(parsed.data.route_id))
      throw new MatrixAuthorityError(403, "route_unknown");
    const route = workspace.manifest.routes.find((candidate: { id: string }) => candidate.id === parsed.data.route_id);
    if (!route) throw new MatrixAuthorityError(403, "route_unknown");
    if (route.session !== "required" || !workspace.manifest.launch)
      throw new MatrixAuthorityError(403, "route_session_not_required");
    const launchRate = await consumeAppLaunchIssue(service, actor, workspace.descriptor.app_id);
    if (!launchRate.allowed) throw new MatrixAuthorityError(429, undefined, launchRate.retryAfterSeconds);
    const { code, codeHash } = mintLaunchCode();
    const { data, error } = await service.schema("atum").rpc("matrix_issue_app_launch_code_for_version", {
      target_principal: owner.principal, target_app_id: workspace.descriptor.app_id,
      expected_app_version_id: parsed.data.app_version_id, target_route_id: parsed.data.route_id,
      target_desktop_generation: 0, candidate_code_hash: codeHash,
      target_issuer: publicOrigin, target_audience: workspace.web_origin,
    });
    if (error) {
      const refusal = error.message === "matrix_app_version_changed" ? "app_version_incompatible"
        : launchIssueErrorFromDatabase(error.message ?? "");
      if (refusal === "invalid_request") throw new MatrixAuthorityError(400);
      if (refusal === "rate_limited") throw new MatrixAuthorityError(429, undefined, 60);
      throw new MatrixAuthorityError(refusal === "temporarily_unavailable" ? 503 : 403, refusal);
    }
    if (!data || typeof data !== "object" || data.path !== workspace.manifest.launch.path
      || typeof data.launch_id !== "string" || !/^[a-f0-9-]{36}$/iu.test(data.launch_id)) throw new MatrixAuthorityError(503);
    const response = AppLaunchIssueResponseSchema.safeParse({
      launch_url: `${workspace.web_origin}${data.path}?code=${code}`, expires_at: data.expires_at,
    });
    // SQL owns the short TTL. Do not reject a valid code because the two hosts'
    // clocks differ by a few seconds; this boundary only refuses expired bytes.
    if (!response.success || Date.parse(response.data.expires_at) <= Date.now()) throw new MatrixAuthorityError(503);
    return response.data;
  };
}
