import { AppSlugSchema } from "@atum/protocol";

/**
 * Shadow evidence for the database-backed app registry (plug-and-play plan 2.5).
 *
 * With `ATUM_APP_REGISTRY_MODE=shadow` the Shell serves the bundled result and
 * also computes the registry result with no fallback. Each call records one
 * comparison here. This is deliberately not `logCatalogOmitted`: that line
 * prints once per state change and carries no digests, so it would hide both
 * the count of agreeing calls and what exactly disagreed.
 *
 * Two outputs, both one JSON object after a fixed prefix:
 *
 * - `[app-registry] shadow_counts {...}`: counters per `(slug, entry point,
 *   equal)`, flushed once per instance per minute. Agreeing calls are only
 *   ever visible here.
 * - `[app-registry] shadow_mismatch {...}`: a disagreement, printed at once
 *   and then at most once per `(slug, entry point)` per minute.
 *
 * Nothing here is request text. The slug must be slug-shaped, every other
 * string must match a closed pattern, and a runtime URL appears only as its
 * SHA-256. A value that fails its pattern prints as `null` or `unknown`.
 */

export const APP_REGISTRY_SHADOW_ENTRY_POINTS = ["resolve", "list", "runtime", "manifest"] as const;
export type AppRegistryShadowEntryPoint = (typeof APP_REGISTRY_SHADOW_ENTRY_POINTS)[number];

export interface AppRegistryShadowSide {
  status: string;
  /** The closed refusal reason, or `null` when the side was served or the slug is unknown. */
  reason: string | null;
  app_version_id: string | null;
  manifest_digest: string | null;
}

export interface AppRegistryShadowComparison {
  slug: string;
  entryPoint: AppRegistryShadowEntryPoint;
  /** What was served: the bundled rule. */
  bundled: AppRegistryShadowSide;
  /** What the registry would have served, with no fallback. */
  db: AppRegistryShadowSide & {
    source: string | null;
    key_id: string | null;
    generation: number | null;
    runtime_url_sha256: string | null;
    declarations_digest: string | null;
  };
  /** Whether the two canonical public projections are equal; `null` unless both sides were served. */
  projectionEqual: boolean | null;
  equal: boolean;
  /** Which comparison failed, for the entry points that compare more than the resolution. */
  detail?: string | null;
}

const WINDOW_MS = 60_000;
/** Distinct `(slug, entry point, equal)` counters per window; later slugs share the `other` bucket. */
const MAX_COUNTERS = 512;
const MAX_MISMATCH_KEYS = 512;

const TOKEN = /^[a-z][a-z0-9_:.-]{0,79}$/u;
const HEX64 = /^[0-9a-f]{64}$/u;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const KEY_ID = /^[A-Za-z0-9._-]{1,64}$/u;

const matching = (value: unknown, pattern: RegExp): string | null =>
  typeof value === "string" && pattern.test(value) ? value : null;
const token = (value: unknown): string => matching(value, TOKEN) ?? "unknown";

type Counter = { slug: string; entry_point: AppRegistryShadowEntryPoint; equal: boolean; count: number };

let windowStartedAt: number | null = null;
let flushTimer: ReturnType<typeof setTimeout> | null = null;
const counters = new Map<string, Counter>();
/** Last immediate mismatch line per `(slug, entry point)`. */
const lastMismatchAt = new Map<string, number>();

function side(value: AppRegistryShadowSide) {
  return {
    status: token(value.status),
    reason: value.reason === null ? null : token(value.reason),
    app_version_id: matching(value.app_version_id, UUID),
    manifest_digest: matching(value.manifest_digest, HEX64),
  };
}

/** Print the window's counters as one line and start a new window. A no-op when nothing was recorded. */
export function flushAppRegistryShadow(now: number = Date.now()): void {
  if (flushTimer !== null) clearTimeout(flushTimer);
  flushTimer = null;
  if (windowStartedAt !== null && counters.size > 0) {
    console.info(`[app-registry] shadow_counts ${JSON.stringify({
      window_started_at: new Date(windowStartedAt).toISOString(),
      window_ms: Math.max(0, now - windowStartedAt),
      counts: [...counters.values()],
    })}`);
  }
  counters.clear();
  windowStartedAt = null;
  for (const [key, at] of lastMismatchAt) if (now - at >= WINDOW_MS) lastMismatchAt.delete(key);
}

/** Record one shadow comparison. Never throws: evidence must not change what is served. */
export function recordAppRegistryShadow(comparison: AppRegistryShadowComparison, now: number = Date.now()): void {
  try {
    const parsedSlug = AppSlugSchema.safeParse(comparison.slug);
    const slug = parsedSlug.success ? parsedSlug.data : "unknown";
    const entryPoint = APP_REGISTRY_SHADOW_ENTRY_POINTS.includes(comparison.entryPoint) ? comparison.entryPoint : "resolve";
    const equal = comparison.equal === true;

    if (windowStartedAt !== null && now - windowStartedAt >= WINDOW_MS) flushAppRegistryShadow(now);
    if (windowStartedAt === null) {
      windowStartedAt = now;
      // A quiet instance still flushes its last window. Unreferenced, so it never holds a process open.
      flushTimer = setTimeout(() => flushAppRegistryShadow(), WINDOW_MS);
      flushTimer.unref?.();
    }
    const exact = `${slug}|${entryPoint}|${equal}`;
    const counterSlug = counters.has(exact) || counters.size < MAX_COUNTERS ? slug : "other";
    const key = `${counterSlug}|${entryPoint}|${equal}`;
    const counter = counters.get(key);
    if (counter) counter.count += 1;
    else counters.set(key, { slug: counterSlug, entry_point: entryPoint, equal, count: 1 });

    if (equal) return;
    const mismatchKey = `${slug}|${entryPoint}`;
    const last = lastMismatchAt.get(mismatchKey);
    if (last !== undefined && now - last < WINDOW_MS) return;
    // Never evict a live limit: cycling through 513 slugs would otherwise log every
    // request. Overflow still contributes to the counters above.
    if (last !== undefined) lastMismatchAt.delete(mismatchKey);
    if (lastMismatchAt.size >= MAX_MISMATCH_KEYS) {
      const oldest = lastMismatchAt.keys().next();
      if (oldest.done || now - lastMismatchAt.get(oldest.value)! < WINDOW_MS) return;
      lastMismatchAt.delete(oldest.value);
    }
    lastMismatchAt.set(mismatchKey, now);
    console.warn(`[app-registry] shadow_mismatch ${JSON.stringify({
      slug,
      entry_point: entryPoint,
      detail: comparison.detail == null ? null : token(comparison.detail),
      bundled: side(comparison.bundled),
      db: {
        ...side(comparison.db),
        source: comparison.db.source === null ? null : token(comparison.db.source),
        key_id: matching(comparison.db.key_id, KEY_ID),
        generation: Number.isSafeInteger(comparison.db.generation) ? comparison.db.generation : null,
        runtime_url_sha256: matching(comparison.db.runtime_url_sha256, HEX64),
        declarations_digest: matching(comparison.db.declarations_digest, HEX64),
      },
      projection_equal: typeof comparison.projectionEqual === "boolean" ? comparison.projectionEqual : null,
    })}`);
  } catch {
    // Evidence only.
  }
}

/** Test seam: drop counters, the rate limit and the pending flush without printing. */
export function resetAppRegistryShadow(): void {
  if (flushTimer !== null) clearTimeout(flushTimer);
  flushTimer = null;
  counters.clear();
  lastMismatchAt.clear();
  windowStartedAt = null;
}
