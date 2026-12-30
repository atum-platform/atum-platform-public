// Loader for the owner admin dashboard. Each section is one read-only
// security-definer report function (migration 0311); a failing section shows
// "unavailable" without taking the page down. Results are cached for 60 s per
// server instance, which is enough for a human refreshing a dashboard.

export const ADMIN_DASHBOARD_TTL_MS = 60_000;

export const ADMIN_REPORT_FUNCTIONS = {
  users: "admin_report_users",
  assistants: "admin_report_assistants",
  apps: "admin_report_apps",
  money: "admin_report_money",
  health: "admin_report_health",
  activity: "admin_report_activity",
} as const;

export type AdminSectionKey = keyof typeof ADMIN_REPORT_FUNCTIONS;

export type AdminSection<T> = { ok: true; data: T } | { ok: false };

export interface UsersReport {
  totals: { people: number; agents: number; apps: number; organizations: number; legacy_shell_accounts: number };
  days: { day: string; signups: number; active: number }[];
  official: { slug: string; name: string; tier: string; status: string }[];
}

export interface AssistantsReport {
  assistants: { total: number; by_status: Record<string, number> };
  cloud: { enrollments_active: number; seats_used: number; seats_capacity: number; enrollments_by_state: Record<string, number> };
  days: { day: string; cloud_turns: number; mac_turns: number; answered: number; stopped: number; failed: number; uncertain: number }[];
  latency_seconds: { samples: number; p50: number | null; p90: number | null };
}

export interface AppsReport {
  start_requests: { slug: string; state: string; reason: string; count: number }[];
  turns_by_app_day: { slug: string; day: string; count: number }[];
  failure_classes: { slug: string; state: string; outcome_code: string; undeliverable_reason: string; reconciliation: string; count: number }[];
  bots: { slug: string; state: string; session_state: string | null }[];
}

export interface MoneyReport {
  topups: { by_status: Record<string, number>; paid_orders: number; paid_vnd: number };
  days: { day: string; paid_orders: number; paid_vnd: number; protons_granted: number; protons_consumed: number }[];
  ledger_operations: { day: string; kind: string; count: number }[];
  store: {
    purchases_by_kind_status: { kind: string; status: string; count: number; protons: number }[];
    hires: Record<string, number>;
  };
  refunds: { store_refunds: number; store_refunded_protons: number; spend_refunds: number; spend_refunded_protons: number };
}

export interface HealthReport {
  cloud_outcomes_window: Record<string, number>;
  app_bot_turns_not_published: Record<string, number>;
  drive_mappings: Record<string, number>;
  drive_provisioning: { pending: number; blocked: number; last_error_codes: Record<string, number> };
  watchdog_events_window: number;
  admission_denials_window: Record<string, number>;
  open_reports: number;
}

export type ActivityReport = { at: string; kind: string; actor: string; detail: string }[];

export interface AdminDashboard {
  generatedAt: string;
  days: number;
  users: AdminSection<UsersReport>;
  assistants: AdminSection<AssistantsReport>;
  apps: AdminSection<AppsReport>;
  money: AdminSection<MoneyReport>;
  health: AdminSection<HealthReport>;
  activity: AdminSection<ActivityReport>;
}

export interface AdminRpcClient {
  schema(name: "atum"): {
    rpc(fn: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: unknown }>;
  };
}

let cached: { at: number; value: AdminDashboard } | null = null;

export function resetAdminDashboardCache() {
  cached = null;
}

async function section<T>(client: AdminRpcClient, key: AdminSectionKey, args: Record<string, unknown>): Promise<AdminSection<T>> {
  try {
    const { data, error } = await client.schema("atum").rpc(ADMIN_REPORT_FUNCTIONS[key], args);
    if (error || data === null || data === undefined) return { ok: false };
    return { ok: true, data: data as T };
  } catch {
    return { ok: false };
  }
}

export async function loadAdminDashboard(
  client: AdminRpcClient,
  options: { days?: number; now?: () => number; ttlMs?: number } = {},
): Promise<AdminDashboard> {
  const now = options.now ?? Date.now;
  const ttlMs = options.ttlMs ?? ADMIN_DASHBOARD_TTL_MS;
  const days = options.days ?? 14;
  const hit = cached;
  if (hit && hit.value.days === days && now() - hit.at < ttlMs) return hit.value;

  const window = { p_days: days };
  const [users, assistants, apps, money, health, activity] = await Promise.all([
    section<UsersReport>(client, "users", window),
    section<AssistantsReport>(client, "assistants", window),
    section<AppsReport>(client, "apps", window),
    section<MoneyReport>(client, "money", window),
    section<HealthReport>(client, "health", window),
    section<ActivityReport>(client, "activity", { p_limit: 50 }),
  ]);
  const value: AdminDashboard = { generatedAt: new Date(now()).toISOString(), days, users, assistants, apps, money, health, activity };
  // A partial result is shown but not remembered, so a transient failure heals on refresh.
  const complete = [users, assistants, apps, money, health, activity].every((part) => part.ok);
  cached = complete ? { at: now(), value } : null;
  return value;
}

export interface AdminToolLinks {
  sentry: string;
  posthog: string;
  cloudwatch: string;
}

function httpsUrl(value: string | undefined, fallback: string) {
  if (!value) return fallback;
  try {
    const url = new URL(value);
    return url.protocol === "https:" ? url.toString() : fallback;
  } catch {
    return fallback;
  }
}

// Console landing pages only; no tokens, no project secrets. The owner can point
// each at a specific project with ATUM_ADMIN_SENTRY_URL / _POSTHOG_URL / _CLOUDWATCH_URL.
export function adminToolLinks(env: Record<string, string | undefined> = process.env): AdminToolLinks {
  return {
    sentry: httpsUrl(env.ATUM_ADMIN_SENTRY_URL, "https://sentry.io/"),
    posthog: httpsUrl(env.ATUM_ADMIN_POSTHOG_URL, "https://us.posthog.com/"),
    cloudwatch: httpsUrl(env.ATUM_ADMIN_CLOUDWATCH_URL, "https://ap-southeast-1.console.aws.amazon.com/cloudwatch/home?region=ap-southeast-1"),
  };
}
