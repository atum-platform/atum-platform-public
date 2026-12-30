import {
  APP_LAUNCH_V2_PROFILE,
  APP_MANAGE_PROFILE,
  appManageSchemaForRoutes,
  appPanelSchemaForRoutes,
  type AppManage,
  type AppPanel,
  type RemoteAppRoute,
} from "@atum/protocol";

/**
 * Pure, alias-free route, panel, and manage projection helpers shared between
 * the Shell runtime (`apps/shell/src/lib/app-manifest.ts`) and the plain-Node
 * promotion CLI (`scripts/app-promote.mjs`).
 *
 * Intentionally imports only `@atum/protocol` — no `server-only`, no Next.js
 * `@/` path aliases, and no Supabase client dependency.
 */

export type SurfaceRouteDefinition = {
  id: string;
  label_vi: string;
  label_en: string;
  icon: string;
  path: string;
  ios_route?: {
    id: string;
    path: string;
  } | undefined;
};

export type SurfaceRouteItem = {
  id: string;
  label_vi: string;
  label_en: string;
  icon: string;
  path: string;
};

export type SurfaceRouteMergeResult =
  | { ok: true; routes: RemoteAppRoute[] }
  | { ok: false; reason: "duplicate_id" | "conflicting_definition" };

/**
 * Merge the menu and composer declarations by route id. A route id is a
 * signed launch target and the key Electron main resolves to a path, so two
 * declarations that disagree about anything but placement are a
 * configuration error and fail closed rather than picking a winner.
 * Order is menu declaration order, then composer-only routes in their order.
 */
export function mergeSurfaceRoutes(
  menu: readonly SurfaceRouteItem[],
  composer: readonly SurfaceRouteItem[],
): SurfaceRouteMergeResult {
  const routes = new Map<string, RemoteAppRoute>();
  const seenInSource = new Set<string>();
  const sameDefinition = (route: RemoteAppRoute, item: SurfaceRouteItem) =>
    route.label.vi === item.label_vi
    && route.label.en === item.label_en
    && route.icon === item.icon
    && route.path === item.path;

  for (const [placement, items] of [["menu", menu], ["composer", composer]] as const) {
    seenInSource.clear();
    for (const item of items) {
      if (seenInSource.has(item.id)) return { ok: false, reason: "duplicate_id" };
      seenInSource.add(item.id);
      const existing = routes.get(item.id);
      if (existing) {
        if (!sameDefinition(existing, item)) return { ok: false, reason: "conflicting_definition" };
        existing.placements.push(placement);
        continue;
      }
      routes.set(item.id, {
        id: item.id,
        label: { vi: item.label_vi, en: item.label_en },
        icon: item.icon,
        path: item.path,
        placements: [placement],
        // Every route is chrome-free navigation without a platform-minted
        // session until the app declares `atum.app-launch/1`.
        session: "none",
      });
    }
  }
  return { ok: true, routes: [...routes.values()] };
}

export type SurfaceRouteProjectionInput = {
  panelMenu: readonly SurfaceRouteDefinition[];
  composerActions: readonly SurfaceRouteDefinition[];
  iosNonCommerceRouteIds?: readonly string[] | undefined;
  sessionRouteIds: readonly string[];
  reviewedRoutes?: boolean | undefined;
  purchaseRouteId?: string | null | undefined;
  isCommerceRoute: (routeId: string) => boolean;
};

export type SurfaceRouteProjectionResult =
  | {
      ok: true;
      routes: RemoteAppRoute[];
      reviewedRouteIds?: Set<string> | undefined;
      parentVariant: Map<string, string>;
      variantParent: Map<string, string>;
      declaredIds: Set<string>;
    }
  | {
      ok: false;
      stage: "merge" | "reviewed_merge";
      reason: "duplicate_id" | "conflicting_definition";
    }
  | {
      ok: false;
      stage: "undeclared_session_route";
      undeclaredRouteIds: string[];
    };

function toSurfaceRouteItem(route: SurfaceRouteDefinition): SurfaceRouteItem {
  return {
    id: route.id,
    label_vi: route.label_vi,
    label_en: route.label_en,
    icon: route.icon,
    path: route.path,
  };
}

/**
 * Pure projection of surface routes for either the desktop projection
 * (`reviewedRoutes: false`) or the iOS reviewed-route projection
 * (`reviewedRoutes: true`).
 */
export function projectSurfaceRoutes(input: SurfaceRouteProjectionInput): SurfaceRouteProjectionResult {
  const merged = mergeSurfaceRoutes(
    input.panelMenu.map(toSurfaceRouteItem),
    input.composerActions.map(toSurfaceRouteItem),
  );
  if (!merged.ok) {
    return { ok: false, stage: "merge", reason: merged.reason };
  }

  const variantParent = new Map<string, string>();
  const parentVariant = new Map<string, string>();
  for (const item of [...input.panelMenu, ...input.composerActions]) {
    if (item.ios_route) {
      variantParent.set(item.ios_route.id, item.id);
      parentVariant.set(item.id, item.ios_route.id);
    }
  }

  let projectedRoutes = merged.routes;
  let reviewedRouteIds: Set<string> | undefined;
  if (input.reviewedRoutes) {
    const reviewed = new Set(input.iosNonCommerceRouteIds ?? []);
    const purchaseRouteId = input.purchaseRouteId ?? null;
    const holdOnly = (routeId: string) => input.isCommerceRoute(routeId) || routeId === purchaseRouteId;
    reviewedRouteIds = new Set<string>();
    const projected = reviewedRouteIds;
    const project = (items: readonly SurfaceRouteDefinition[]) =>
      items.flatMap((item): SurfaceRouteItem[] => {
        const out: SurfaceRouteItem[] = [];
        const shown = item.ios_route
          ? { ...toSurfaceRouteItem(item), id: item.ios_route.id, path: item.ios_route.path }
          : toSurfaceRouteItem(item);
        if (reviewed.has(shown.id)) {
          out.push(shown);
          projected.add(shown.id);
        }
        if (holdOnly(item.id) && !out.some((route) => route.id === item.id)) {
          out.push(toSurfaceRouteItem(item));
        }
        return out;
      });
    const reviewedMerge = mergeSurfaceRoutes(project(input.panelMenu), project(input.composerActions));
    if (!reviewedMerge.ok) {
      return { ok: false, stage: "reviewed_merge", reason: reviewedMerge.reason };
    }
    projectedRoutes = reviewedMerge.routes;
  }

  const declaredIds = new Set([...merged.routes.map((route) => route.id), ...variantParent.keys()]);
  const undeclaredRouteIds = input.sessionRouteIds.filter((routeId) => !declaredIds.has(routeId));
  if (undeclaredRouteIds.length > 0) {
    return { ok: false, stage: "undeclared_session_route", undeclaredRouteIds };
  }

  const routes = projectedRoutes.map((route) =>
    input.sessionRouteIds.includes(route.id) ? { ...route, session: "required" as const } : route,
  );

  return {
    ok: true,
    routes,
    ...(reviewedRouteIds ? { reviewedRouteIds } : {}),
    parentVariant,
    variantParent,
    declaredIds,
  };
}

export type AppPanelProjectionInput = {
  panel: unknown;
  routes: readonly RemoteAppRoute[];
  reviewedRouteIds?: ReadonlySet<string> | undefined;
  openRouteId?: string | null | undefined;
};

export type AppPanelProjectionResult =
  | { ok: true; appPanel: AppPanel }
  | { ok: false; issues: readonly { path: PropertyKey[]; message: string }[] };

/**
 * Pure panel validation extracted from `app-manifest.ts`.
 * On a reviewed projection, only reviewed (launchable) routes are eligible —
 * hold-only routes are excluded.
 */
export function projectAppPanel(input: AppPanelProjectionInput): AppPanelProjectionResult {
  const panelRoutes = input.reviewedRouteIds
    ? input.routes.filter((route) => input.reviewedRouteIds!.has(route.id))
    : input.routes;
  const parsed = appPanelSchemaForRoutes(panelRoutes, input.openRouteId ?? undefined).safeParse(input.panel);
  if (parsed.success) {
    return { ok: true, appPanel: parsed.data };
  }
  return {
    ok: false,
    issues: parsed.error.issues.map((issue) => ({ path: issue.path, message: issue.message })),
  };
}

export type AppManageRule5Transport = "legacy_turn" | "bot_api" | "unknown";
export type AppManageRole = "account_route_id" | "settings_route_id";
export type AppManageDrop = { role: AppManageRole; rule: 2 | 4 | 5 | 6 };

export type AppManageDeclarationInput = {
  account_route_id?: string | undefined;
  settings_route_id?: string | undefined;
};

export type AppManageProjectionBaseInput = {
  manage: AppManageDeclarationInput;
  routes: readonly RemoteAppRoute[];
  reviewedRouteIds?: ReadonlySet<string> | undefined;
  parentVariant: ReadonlyMap<string, string>;
  sessionRouteIds: readonly string[];
  hasLaunchDeclaration: boolean;
  declarationProfile?: string | null | undefined;
  openRouteId: string | null;
  iosTransport?: boolean | undefined;
  reviewedRoutes?: boolean | undefined;
};

export type AppManageProjectionInput = AppManageProjectionBaseInput & {
  transportMode: AppManageRule5Transport;
};

export type AppManageProjectionResult = {
  appManage?: AppManage;
  dropped: AppManageDrop[];
  invalid: boolean;
};

type RolePreRule5 =
  | { ok: false; rule: 2 | 4 }
  | { ok: true; mappedId: string; projectedRoute: RemoteAppRoute };

function evaluateManageRoleBeforeRule5(
  declaredId: string,
  manageRoutes: readonly RemoteAppRoute[],
  parentVariant: ReadonlyMap<string, string>,
  iosTransport: boolean | undefined,
  reviewedRoutes: boolean | undefined,
): RolePreRule5 {
  // Rule 2: iOS transport requires the active reviewed-route projection.
  if (iosTransport && !reviewedRoutes) {
    return { ok: false, rule: 2 };
  }
  // Rule 3: map to what this reader receives (variant on reviewed projection).
  const mappedId = reviewedRoutes ? (parentVariant.get(declaredId) ?? declaredId) : declaredId;
  // Rule 4: mapped id is in projected routes with menu placement, and reviewed on iOS reviewed projection.
  const projectedRoute = manageRoutes.find(
    (route) => route.id === mappedId && route.placements.includes("menu"),
  );
  if (!projectedRoute) {
    return { ok: false, rule: 4 };
  }
  return { ok: true, mappedId, projectedRoute };
}

function evaluateManageRoleRule5And6(
  declaredId: string,
  mappedId: string,
  projectedRoute: RemoteAppRoute,
  parentVariant: ReadonlyMap<string, string>,
  sessionRouteIds: readonly string[],
  hasLaunchDeclaration: boolean,
  declarationProfile: string | null | undefined,
  openRouteId: string | null,
  rule5Transport: AppManageRule5Transport,
): { ok: true; mappedId: string } | { ok: false; rule: 5 | 6 } {
  // Rule 5 (+ Revision 3 R3-A1): projected route must be session-required with an active launch
  // declaration and an explicit, launchable `atum.app_bot_catalog` transport:
  // - `legacy_turn`: allows v1 or v2 launch (`atum.app-launch/1` or `/2`).
  // - `bot_api`: requires v2 launch (`atum.app-launch/2`) with both the declared parent route
  //   and its launchable iOS variant (when declared) in `session_route_ids` (desktop and iOS).
  // - `unknown` (non-bot, unbound/hidden bot, unknown transport, or catalog error): fail closed
  //   on both v1 and v2, because v2 signed-launch issuance (`0630`) requires a registered Bot API app.
  const variantId = parentVariant.get(declaredId);
  const v2SessionDeclared =
    declarationProfile === APP_LAUNCH_V2_PROFILE
    && sessionRouteIds.includes(declaredId)
    && (variantId === undefined || sessionRouteIds.includes(variantId));
  const rule5Satisfied =
    rule5Transport === "legacy_turn"
    || (rule5Transport === "bot_api" && v2SessionDeclared);
  if (!hasLaunchDeclaration || projectedRoute.session !== "required" || !rule5Satisfied) {
    return { ok: false, rule: 5 };
  }
  // Rule 6: cannot be the chat's open route.
  if (openRouteId !== null && (mappedId === openRouteId || declaredId === openRouteId)) {
    return { ok: false, rule: 6 };
  }
  return { ok: true, mappedId };
}

function finalizeAppManage(
  projectedRoles: { account_route_id?: string; settings_route_id?: string },
  manageRoutes: readonly RemoteAppRoute[],
  openRouteId: string | null,
  dropped: AppManageDrop[],
): AppManageProjectionResult {
  if (projectedRoles.account_route_id === undefined && projectedRoles.settings_route_id === undefined) {
    return { dropped, invalid: false };
  }
  const parsedManage = appManageSchemaForRoutes(manageRoutes, openRouteId).safeParse({
    profile: APP_MANAGE_PROFILE,
    ...projectedRoles,
  });
  if (parsedManage.success) {
    return { appManage: parsedManage.data, dropped, invalid: false };
  }
  return { dropped, invalid: true };
}

/**
 * Pure synchronous manage-role eligibility projection (Rules 2-6).
 * Used directly by the promotion CLI (`scripts/app-promote.mjs`).
 */
export function projectAppManage(input: AppManageProjectionInput): AppManageProjectionResult {
  const manageRoutes = input.reviewedRouteIds
    ? input.routes.filter((route) => input.reviewedRouteIds!.has(route.id))
    : input.routes;
  const projectedRoles: { account_route_id?: string; settings_route_id?: string } = {};
  const dropped: AppManageDrop[] = [];

  for (const [role, declaredId] of [
    ["account_route_id", input.manage.account_route_id],
    ["settings_route_id", input.manage.settings_route_id],
  ] as const) {
    if (declaredId === undefined) continue;
    const pre = evaluateManageRoleBeforeRule5(
      declaredId,
      manageRoutes,
      input.parentVariant,
      input.iosTransport,
      input.reviewedRoutes,
    );
    if (!pre.ok) {
      dropped.push({ role, rule: pre.rule });
      continue;
    }
    const rule5Transport: AppManageRule5Transport =
      input.hasLaunchDeclaration && pre.projectedRoute.session === "required"
        ? input.transportMode
        : "unknown";
    const post = evaluateManageRoleRule5And6(
      declaredId,
      pre.mappedId,
      pre.projectedRoute,
      input.parentVariant,
      input.sessionRouteIds,
      input.hasLaunchDeclaration,
      input.declarationProfile,
      input.openRouteId,
      rule5Transport,
    );
    if (!post.ok) {
      dropped.push({ role, rule: post.rule });
      continue;
    }
    projectedRoles[role] = post.mappedId;
  }

  return finalizeAppManage(projectedRoles, manageRoutes, input.openRouteId, dropped);
}

/**
 * Async manage-role projection preserving lazy transport lookup for
 * `app-manifest.ts` so `app_bot_catalog` is only queried when a role reaches
 * Rule 5 with an active launch declaration and a session-required route.
 */
export async function projectAppManageWithTransportResolver(
  input: AppManageProjectionBaseInput & {
    resolveTransportMode: () => Promise<AppManageRule5Transport>;
  },
): Promise<AppManageProjectionResult> {
  const manageRoutes = input.reviewedRouteIds
    ? input.routes.filter((route) => input.reviewedRouteIds!.has(route.id))
    : input.routes;
  const projectedRoles: { account_route_id?: string; settings_route_id?: string } = {};
  const dropped: AppManageDrop[] = [];

  for (const [role, declaredId] of [
    ["account_route_id", input.manage.account_route_id],
    ["settings_route_id", input.manage.settings_route_id],
  ] as const) {
    if (declaredId === undefined) continue;
    const pre = evaluateManageRoleBeforeRule5(
      declaredId,
      manageRoutes,
      input.parentVariant,
      input.iosTransport,
      input.reviewedRoutes,
    );
    if (!pre.ok) {
      dropped.push({ role, rule: pre.rule });
      continue;
    }
    const rule5Transport: AppManageRule5Transport =
      input.hasLaunchDeclaration && pre.projectedRoute.session === "required"
        ? await input.resolveTransportMode()
        : "unknown";
    const post = evaluateManageRoleRule5And6(
      declaredId,
      pre.mappedId,
      pre.projectedRoute,
      input.parentVariant,
      input.sessionRouteIds,
      input.hasLaunchDeclaration,
      input.declarationProfile,
      input.openRouteId,
      rule5Transport,
    );
    if (!post.ok) {
      dropped.push({ role, rule: post.rule });
      continue;
    }
    projectedRoles[role] = post.mappedId;
  }

  return finalizeAppManage(projectedRoles, manageRoutes, input.openRouteId, dropped);
}
