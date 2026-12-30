import {
  hasIosCommerceSegment,
  isIosCommerceRoute,
  parseAtumPanelContext,
  type AtumPanelContext,
} from "@atum/protocol";

/**
 * `atum.panel-context/1` policy (spec/bot-api/v1.7): the operator grant, which
 * registered pages may be named, and the ingress check. A context is a hint from
 * the person's device. Nothing here authorizes anything, and every failure means
 * "deliver the message without the hint", never "refuse the message".
 */
type Environment = Record<string, string | undefined>;

const CANONICAL_UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
/** Ceiling on the optional route lookup, well inside the bot host's own request deadline. */
export const PANEL_CONTEXT_LOOKUP_MS = 1_500;

/**
 * `BOT_API_PANEL_CONTEXT_APP_IDS`: canonical lowercase app UUIDs separated by
 * commas, nothing else. One malformed entry (a space, a wildcard, a slug) grants
 * nobody, so a typo can never widen or half-apply the list.
 */
export function panelContextAppIds(environment: Environment = process.env): ReadonlySet<string> {
  const raw = environment.BOT_API_PANEL_CONTEXT_APP_IDS;
  if (!raw) return new Set();
  const ids = raw.split(",");
  return ids.every(id => CANONICAL_UUID.test(id)) ? new Set(ids) : new Set();
}
export function isPanelContextGranted(appId: string | null | undefined, environment: Environment = process.env): boolean {
  return typeof appId === "string" && panelContextAppIds(environment).has(appId);
}

/**
 * Reviewed policy per app: the only route ids that may be named, each with the
 * detail templates allowed beneath its root. An app that is not listed may name
 * its eligible pages by their exact root only. Mirrored byte for byte in
 * `panel-context-v1.json` (`route_policy`), which Desktop applies before Matrix.
 */
const UUID = "[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}";
export const PANEL_CONTEXT_ROUTE_POLICY: Readonly<Record<string, Readonly<Record<string, readonly string[]>>>> = {
  // Moon
  "00000000-0000-4000-8000-000000000002": {
    library: [],
    "nhan-duyen": [],
    readings: [
      `^/readings/${UUID}$`, `^/readings/charts/${UUID}$`, `^/readings/compat/${UUID}$`, `^/readings/luanmenh/${UUID}$`,
    ],
    tarot: [],
  },
  // Andy
  "00000000-0000-4000-8000-000000000003": { reports: [`^/bao-cao/${UUID}$`] },
  // Taylor
  "00000000-0000-4000-8000-000000000005": { market: ["^/atum/market/[A-Z0-9]{3,10}$"], portfolio: [] },
  // Nobitax
  "6cf4e8ab-b4a6-40b7-a9ac-0afda16e5a1f": { risk: [], vault: [] },
};

/** Session, sign-in and callback pages are never shared, whatever a registration calls them. */
const SESSION_SEGMENTS = new Set([
  "auth", "authorize", "callback", "launch", "login", "logout", "oauth", "register",
  "sign-in", "sign-out", "sign-up", "signin", "signout", "signup",
]);
const hasSessionSegment = (path: string) => path.split("/").some(segment => SESSION_SEGMENTS.has(segment.toLowerCase()));
const within = (path: string, root: string) => path === root || path.startsWith(root === "/" ? "/" : `${root}/`);

export interface PanelContextRoute { id: string; path: string; placements: readonly string[] }
export interface PanelContextSurface {
  appId: string;
  appVersionId: string;
  /** Every declared route, excluded ones included: a path is matched against all of them. */
  routes: readonly { id: string; path: string }[];
  eligible: ReadonlySet<string>;
  launchPath: string | null;
}

/** Which declared pages a context may name, from one app version's already verified projections. */
export function panelContextSurface(input: {
  appId: string;
  appVersionId: string;
  routes: readonly PanelContextRoute[];
  /** The projected `app_panel` pages; absent or empty means nothing is eligible. */
  panelRouteIds: readonly string[];
  /** Open, purchase and manage route ids, declared or null. */
  excludedRouteIds: readonly (string | null | undefined)[];
  launchPath: string | null;
}): PanelContextSurface {
  const panel = new Set(input.panelRouteIds);
  const excluded = new Set(["chat", ...input.excludedRouteIds]);
  const approved = Object.hasOwn(PANEL_CONTEXT_ROUTE_POLICY, input.appId) ? PANEL_CONTEXT_ROUTE_POLICY[input.appId]! : null;
  const eligible = input.routes.filter(route => panel.has(route.id) && route.placements.includes("menu")
    && !excluded.has(route.id)
    && !isIosCommerceRoute(route.id) && !hasIosCommerceSegment(route.path)
    && !hasSessionSegment(route.path)
    && (input.launchPath === null || !within(route.path, input.launchPath))
    && (approved === null || Object.hasOwn(approved, route.id)));
  return {
    appId: input.appId,
    appVersionId: input.appVersionId,
    routes: input.routes.map(({ id, path }) => ({ id, path })),
    eligible: new Set(eligible.map(route => route.id)),
    launchPath: input.launchPath,
  };
}

/** The value itself when this surface may carry it, otherwise null. Never trims a refused path away. */
export function admissiblePanelContext(surface: PanelContextSurface, context: AtumPanelContext): AtumPanelContext | null {
  if (!surface.eligible.has(context.route_id)) return null;
  const path = context.path;
  if (path === undefined) return context;
  if (surface.launchPath !== null && within(path, surface.launchPath)) return null;
  // Longest whole-segment match over every route, so a page nested under an excluded
  // route belongs to that route. Two routes on one path are ambiguous and match nobody.
  const matches = surface.routes.filter(route => within(path, route.path));
  const longest = Math.max(0, ...matches.map(route => route.path.length));
  const owners = matches.filter(route => route.path.length === longest);
  if (owners.length !== 1 || owners[0]!.id !== context.route_id) return null;
  if (path === owners[0]!.path) return context;
  const templates = Object.hasOwn(PANEL_CONTEXT_ROUTE_POLICY, surface.appId)
    ? PANEL_CONTEXT_ROUTE_POLICY[surface.appId]![context.route_id] ?? [] : [];
  return templates.some(template => new RegExp(template).test(path)) ? context : null;
}

export type PanelContextSurfaceResolver = (slug: string, appId: string) => Promise<PanelContextSurface | null>;

/**
 * Take `draft.panel_context` off a host admit body before the strict parser sees
 * it. Everything else is returned as it arrived, so the parser refuses exactly
 * what it refused before.
 */
export function detachPanelContext(body: unknown): { body: unknown; context: unknown } {
  const plain = (value: unknown): value is Record<string, unknown> =>
    typeof value === "object" && value !== null && !Array.isArray(value);
  if (!plain(body) || !plain(body.draft) || !Object.hasOwn(body.draft, "panel_context")) return { body, context: undefined };
  const { panel_context: context, ...draft } = body.draft;
  return { body: { ...body, draft }, context };
}

/**
 * The context an admission may carry, or null. The lookup is skipped for absent,
 * malformed or ungranted input and never outlives its own deadline.
 */
export async function admitPanelContext(input: {
  context: unknown;
  slug: string;
  binding: { appId: string; mode: string };
  request: { source_kind: string; room_ref: string; admitted_room_ref: string; draft: { kind: string; text?: string | undefined; caption?: string | undefined } };
  resolve: PanelContextSurfaceResolver;
  environment?: Environment;
  timeoutMs?: number;
}): Promise<AtumPanelContext | null> {
  const { binding, request } = input;
  if (input.context === undefined || binding.mode !== "bot_api" || request.source_kind !== "message"
    || (request.draft.kind !== "text" && request.draft.kind !== "photo")
    || /^\s*\/start(?:@|\s|$)/iu.test((request.draft.kind === "text" ? request.draft.text : request.draft.caption) ?? "")
    || request.room_ref !== request.admitted_room_ref
    || !isPanelContextGranted(binding.appId, input.environment)) return null;
  const context = parseAtumPanelContext(input.context);
  if (context === null) return null;
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const surface = await Promise.race([
      input.resolve(input.slug, binding.appId),
      new Promise<null>(resolve => { timer = setTimeout(() => resolve(null), input.timeoutMs ?? PANEL_CONTEXT_LOOKUP_MS); }),
    ]);
    return surface !== null && surface.appId === binding.appId ? admissiblePanelContext(surface, context) : null;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}
