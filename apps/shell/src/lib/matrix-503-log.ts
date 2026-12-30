// The Shell's closed 503 vocabulary and the one structural line each 503 leaves (reliability R6).
//
// Pure on purpose: no imports, so the node:test files that load matrix-authority.ts can load this too.
// Nothing here ever carries a token, a header, a body, a user ID or a principal. A line holds a route
// label built from fixed route names, one reason from the closed set below, and a duration.

/** Why the Shell answered 503. A request fails for exactly one of these, whatever failed underneath.
 * - mas_unavailable: Matrix Authentication Service did not answer usably (discovery, the operator
 *   grant, introspection, an admin read, a session write).
 * - binding_invalid: the participant binding does not describe a MAS user we can trust (a SQL
 *   binding of the wrong shape, an issuer mismatch, MAS returning a different user).
 * - store_unavailable: the database call failed (timeout, outage, an unclassified SQL error).
 * - not_configured: the Matrix domain, or something it needs, is switched off or misconfigured.
 * - response_invalid: a privileged authority answered outside its frozen response contract.
 * - internal: everything else; the structural line's route and duration are then the only clue. */
export const UNAVAILABLE_REASONS = [
  "mas_unavailable", "binding_invalid", "store_unavailable", "not_configured", "response_invalid", "internal",
] as const;
export type UnavailableReason = (typeof UNAVAILABLE_REASONS)[number];

const UNAVAILABLE_SET: ReadonlySet<string> = new Set(UNAVAILABLE_REASONS);
export const isUnavailableReason = (value: unknown): value is UnavailableReason =>
  typeof value === "string" && UNAVAILABLE_SET.has(value);

/** The closed reason a failed request carries. Reads `.reason` off MatrixAuthorityError and
 * CloudAuthorityError alike (this file cannot import either), and never anything else. */
export function unavailableReasonOf(error: unknown): UnavailableReason {
  const reason = typeof error === "object" && error !== null ? (error as { reason?: unknown }).reason : undefined;
  return isUnavailableReason(reason) ? reason : "internal";
}

/** The Mac-facing executor routes (the desktop's `local-hermes/*`). Only these publish an
 * unavailable reason in the response body. The iPhone contract (`spec/mobile-native-api/v1`)
 * lists one 503 reason, `unavailable`, and treats a missing reason as that; widening it for the
 * phone's routes is a contract change, not a Shell edit. The structural line is written for every route. */
const EXECUTOR_ROUTES: ReadonlySet<string> = new Set([
  "lease", "invocation", "executor", "agent-identity", "group-notice", "local-executor-capabilities",
]);
export const publishesUnavailableReason = (resource: unknown): boolean =>
  typeof resource === "string" && EXECUTOR_ROUTES.has(resource);

const LABEL = /^[a-z][a-z0-9_.:-]{0,47}$/;
const UUID_SEGMENT = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;

/** A route label from a MatrixResource: its fixed name, or `kind.action` for the object forms.
 * Slugs, IDs and hashes in the object forms are never part of it. */
export function resourceRoute(resource: unknown): string {
  if (typeof resource === "string") return LABEL.test(resource) ? resource : "unknown";
  if (typeof resource === "object" && resource !== null) {
    const { kind, action } = resource as { kind?: unknown; action?: unknown };
    if (typeof kind === "string" && LABEL.test(kind))
      return typeof action === "string" && LABEL.test(action) ? `${kind}.${action}` : kind;
  }
  return "unknown";
}

/** The path words the cloud controllers route on (matrix-cloud-controller.ts and the company controllers).
 * Only these reach a log label: a lowercase word a caller invents (a slug, a handle, a token that
 * happens to be lowercase) is not a route word. A new controller route is added here when it is added there. */
const CONTROLLER_WORDS: ReadonlySet<string> = new Set([
  "lease", "invocations", "session", "identity", "trust", "files", "agent", "devices", "occurrences", "cursors", "custody",
  "executors", "discovery", "store", "apps", "pet", "profiles", "routines", "inventory", "commands", "definition", "instructions",
  "assignments", "assignment", "reader", "reader-verification", "work", "membership-work", "membership-plan", "channel-members", "membership",
  "projects", "receipt", "file-grant", "brief", "chats", "recall", "browser-import", "recipient-key",
  "group", "claim", "fence", "publish", "conversation", "sources", "sweeps", "access", "google-token",
  "daily-cap-notice", "project-snapshot", "source-checkpoint",
  "company-channel-rooms", "company-project-readers", "company-rooms",
  "company-ai", "company-private-cos", "company-board", "intake", "publish-check", "onboarding-welcome", "funding", "reserve", "check", "settle",
  "context", "proactive", "evidence", "reminders", "room-plan", "room", "ready", "authority", "dispatched", "commit", "outbox",
  "greeting", "published", "stop", "recover", "teardown", "erase", "purge",
]);

/** A route label for the cloud controller's catch-all path: known route words stay, UUIDs become `:id`,
 * anything else becomes `:x`, at most six segments. */
export function controllerRoute(path: readonly string[]): string {
  const segments = path.slice(0, 6).map((segment) =>
    UUID_SEGMENT.test(segment) ? ":id" : CONTROLLER_WORDS.has(segment) ? segment : ":x");
  return `controller/${segments.join("/")}`;
}

export interface Matrix503Fields { readonly route: string; readonly reason: string; readonly ms: number }

const PHASE = /^(?:discovery|token|introspect|admin)$/;
const KIND = /^(?:timeout|connect|network|http_[1-5][0-9]{2})$/;

/** `atum_matrix_503 route=lease reason=mas_unavailable ms=1234`: one flat line, greppable. A 503 that MAS
 * caused may add ` phase=token kind=timeout attempt=2`: which MAS call failed, how, and whether it was
 * after the repeat. Each is checked against its closed shape here, so nothing else can be written. */
export function formatMatrix503(fields: Readonly<Record<string, string | boolean | number>>): string {
  const route = typeof fields.route === "string" && /^[A-Za-z0-9_.:/-]{1,80}$/.test(fields.route) ? fields.route : "unknown";
  const reason = typeof fields.reason === "string" && /^[a-z_]{1,48}$/.test(fields.reason) ? fields.reason : "internal";
  const ms = typeof fields.ms === "number" && Number.isFinite(fields.ms) ? Math.max(0, Math.round(fields.ms)) : 0;
  const { phase, kind, attempt } = fields;
  const failure = typeof phase === "string" && PHASE.test(phase) && typeof kind === "string" && KIND.test(kind)
    ? ` phase=${phase} kind=${kind} attempt=${attempt === 2 ? 2 : 1}` : "";
  return `atum_matrix_503 route=${route} reason=${reason} ms=${ms}${failure}`;
}

/** `atum_mas_retry phase=token kind=timeout`: the first MAS attempt failed and the repeat on a fresh
 * connection succeeded, so the caller never saw a 503. Counts what the retry saved. */
export function formatMasRetry(fields: Readonly<Record<string, string | boolean | number>>): string {
  const { phase, kind } = fields;
  return `atum_mas_retry phase=${typeof phase === "string" && PHASE.test(phase) ? phase : "unknown"} kind=${
    typeof kind === "string" && KIND.test(kind) ? kind : "unknown"}`;
}

/** The fields a 503 line adds for a failed MAS call (nothing when the 503 was not MAS's). */
export const failureFields = (reason: string, failure: { phase: string; kind: string; attempt: number } | undefined):
  Record<string, string | number> => reason === "mas_unavailable" && failure
  ? { phase: failure.phase, kind: failure.kind, attempt: failure.attempt } : {};

/** Milliseconds since `started` (a `performance.now()` reading), never negative. */
export const elapsedMs = (started: number): number => Math.max(0, Math.round(performance.now() - started));

/** The reason a 503 Response names: `details.reason` when it is one of the closed set, else `internal`
 * (a body reason outside the set, such as a contract's own `capacity_unavailable`, is logged as `internal`).
 * Reads a clone, so the caller's body is untouched. */
export async function reasonOfResponse(response: Response): Promise<UnavailableReason> {
  try {
    const reason = ((await response.clone().json()) as { details?: { reason?: unknown } } | null)?.details?.reason;
    return isUnavailableReason(reason) ? reason : "internal";
  } catch { return "internal"; }
}

/** Writes the one structural line for a 503 a handler RETURNED (a controller that catches its own
 * errors never throws to the caller's catch). Any other status is left alone. Never throws; returns
 * the response it was given. */
export async function lineFor503Response(response: Response, route: string, started: number,
  report: (event: "atum_matrix_503", fields: Readonly<Record<string, string | boolean | number>>) => void,
  failure?: () => { phase: string; kind: string; attempt: number } | undefined): Promise<Response> {
  if (response.status !== 503) return response;
  try {
    const reason = await reasonOfResponse(response);
    report("atum_matrix_503", { route, reason, ms: elapsedMs(started), ...failureFields(reason, failure?.()) });
  } catch { /* never changes the outcome */ }
  return response;
}
