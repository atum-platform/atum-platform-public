export const BOT_OUTCOME_CODES = [
  "needs_setup", "link_pending", "needs_intake", "allowance_exhausted",
  "guest_limit_reached", "quota_unavailable", "busy", "rate_limited",
  "app_unavailable", "app_timeout", "outcome_unknown", "missed_while_offline",
  "sent_before_link", "groups_unavailable", "superseded", "conflict",
] as const;
export type BotOutcomeCode = (typeof BOT_OUTCOME_CODES)[number];
export const BOT_OUTCOME_CODE_SET: ReadonlySet<string> = new Set(BOT_OUTCOME_CODES);

export const BOT_OUTCOME_ACTION_KINDS = [
  "connect_account", "retry_later", "wait", "acknowledge_unknown",
  "open_setup", "open_app_route", "open_bot_dm",
] as const;
export type BotOutcomeActionKind = (typeof BOT_OUTCOME_ACTION_KINDS)[number];
export const BOT_OUTCOME_ACTION_KIND_SET: ReadonlySet<string> = new Set(BOT_OUTCOME_ACTION_KINDS);

export type BotAction =
  | { kind: "connect_account"; app: string }
  | { kind: "retry_later" }
  | { kind: "wait" }
  | { kind: "acknowledge_unknown" }
  | { kind: "open_setup"; app: string }
  | { kind: "open_app_route"; app: string; route_id: string }
  | { kind: "open_bot_dm"; app: string };

export interface BotPolicy {
  readonly open_shared_memory: boolean;
  readonly safe_retry_codes: readonly string[];
  readonly canonical_retrieval: boolean;
  readonly outcome_actions: Readonly<Partial<Record<BotOutcomeCode, BotOutcomeActionKind>>>;
}

export interface BotOutcome { kind: "notice" | "silent"; code: BotOutcomeCode; unknown: boolean }

const RESULTS: Readonly<Record<string, BotOutcomeCode>> = {
  intake_required: "needs_intake", profile_not_found: "needs_setup", specialist_not_linked: "needs_setup",
  identity_unavailable: "needs_setup", invalid_claim: "needs_setup", claim_missing: "needs_setup",
  entitlement_exhausted: "allowance_exhausted", no_balance: "allowance_exhausted",
  guest_limit_reached: "guest_limit_reached", quota_unavailable: "quota_unavailable",
  turn_busy: "busy", busy: "busy", turn_superseded: "superseded", failed: "app_unavailable",
  conflict: "conflict", changed_replay: "conflict",
  // The Shell refused before any request reached the app (the resolver failed or the
  // config disagrees with the frozen turn). Nothing executed, so contract 6.6's
  // refusal rule applies: app_unavailable, never an ambiguous outcome.
  refused_before_request: "app_unavailable",
};
const SILENT = new Set(["superseded", "conflict"]);
/**
 * Provider codes the spec names but the mapping above deliberately leaves
 * ambiguous (`outcome_unknown`). They are still closed snake_case tokens, so
 * the raw code may be stored and logged; only its mapping is unknown.
 */
const AMBIGUOUS_PROVIDER_CODES = ["temporarily_unavailable"] as const;
/** Every provider code Atum knows by name: the only raw codes that may be stored or logged. */
export const BOT_KNOWN_PROVIDER_CODES: ReadonlySet<string> = new Set([
  ...Object.keys(RESULTS),
  ...AMBIGUOUS_PROVIDER_CODES,
]);
export function botOutcome(code: string, room: "direct" | "group"): BotOutcome {
  let mapped = RESULTS[code] ?? (code === "deadline" ? "app_timeout"
    : code === "specialist_upstream_404" && room === "group" ? "groups_unavailable"
    : /^specialist_upstream_4\d\d$/u.test(code) ? "app_unavailable" : "outcome_unknown");
  if (room === "group" && ["needs_intake", "superseded"].includes(mapped)) mapped = "outcome_unknown";
  return { kind: room === "group" || SILENT.has(mapped) ? "silent" : "notice", code: mapped,
    unknown: mapped === "outcome_unknown" || mapped === "app_timeout" };
}
export const EMPTY_BOT_POLICY: BotPolicy = Object.freeze({
  open_shared_memory: false,
  safe_retry_codes: Object.freeze([]),
  canonical_retrieval: false,
  outcome_actions: Object.freeze({}),
});

/**
 * Frozen compatibility fallback for pre-PR-2 SQL projections (and PR-2 rollback) where the four
 * policy keys are absent from `atum.app_bot_host_bots`. Exact slugs only; every other slug gets
 * `EMPTY_BOT_POLICY`. Deleted in Wave A slice A1 PR 3 once PR 2 is live.
 */
export const FROZEN_LEGACY_BOT_POLICIES: Readonly<Record<string, BotPolicy>> = Object.freeze({
  moon: Object.freeze({
    open_shared_memory: true,
    safe_retry_codes: Object.freeze(["turn_busy"]),
    canonical_retrieval: true,
    outcome_actions: Object.freeze({ app_timeout: "open_app_route" }),
  }),
  andy: Object.freeze({
    open_shared_memory: false,
    safe_retry_codes: Object.freeze(["busy"]),
    canonical_retrieval: true,
    outcome_actions: Object.freeze({}),
  }),
  skinexa: Object.freeze({
    open_shared_memory: false,
    safe_retry_codes: Object.freeze([]),
    canonical_retrieval: false,
    outcome_actions: Object.freeze({
      guest_limit_reached: "connect_account",
      quota_unavailable: "retry_later",
      busy: "wait",
      outcome_unknown: "acknowledge_unknown",
    }),
  }),
});

export function legacyBotPolicy(slug: string): BotPolicy {
  return Object.hasOwn(FROZEN_LEGACY_BOT_POLICIES, slug)
    ? FROZEN_LEGACY_BOT_POLICIES[slug]!
    : EMPTY_BOT_POLICY;
}

/** Raw provider retry codes stay distinct from mapped outcomes. */
export function botSafeRetry(policy: BotPolicy, code: string): boolean {
  return policy.safe_retry_codes.includes(code);
}

function materializeOutcomeAction(
  kind: BotOutcomeActionKind,
  slug: string,
  code: string,
  purchaseRoute: string,
): BotAction {
  switch (kind) {
    case "connect_account": return { kind: "connect_account", app: slug };
    case "retry_later": return { kind: "retry_later" };
    case "wait": return { kind: "wait" };
    case "acknowledge_unknown": return { kind: "acknowledge_unknown" };
    case "open_setup": return { kind: "open_setup", app: slug };
    case "open_app_route": return { kind: "open_app_route", app: slug, route_id: code === "allowance_exhausted" ? purchaseRoute : "chat" };
    case "open_bot_dm": return { kind: "open_bot_dm", app: slug };
  }
}

export function botAction(
  code: string,
  slug: string,
  policy: BotPolicy,
  purchaseRoute = "chat",
): BotAction | null {
  if (Object.hasOwn(policy.outcome_actions, code)) {
    const declared = policy.outcome_actions[code as BotOutcomeCode];
    if (declared !== undefined) return materializeOutcomeAction(declared, slug, code, purchaseRoute);
  }
  return code === "needs_setup" ? { kind: "open_setup", app: slug }
    : code === "needs_intake" ? { kind: "open_app_route", app: slug, route_id: "chat" }
      : code === "allowance_exhausted" ? { kind: "open_app_route", app: slug, route_id: purchaseRoute }
        : code === "groups_unavailable" ? { kind: "open_bot_dm", app: slug } : null;
}
