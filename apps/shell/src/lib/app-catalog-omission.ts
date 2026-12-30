import { AppSlugSchema } from "@atum/protocol";

/**
 * Why the Shell refused to serve a registered app. The set is closed on
 * purpose: the logged value is greppable and carries no free text, so a new
 * cause needs a new member here rather than an ad hoc string at a call site.
 */
export const CATALOG_OMISSION_REASONS = [
  // atum.apps row (resolveAppRegistration)
  "app_missing", "app_id_mismatch", "app_inactive", "no_active_version",
  // atum.app_versions row (resolveAppRegistration)
  "version_missing", "runtime_kind_invalid", "version_mismatch", "version_not_approved",
  "conformance_not_passed",
  // The bundled registration no longer hashes to the active version's manifest_digest.
  "fingerprint_mismatch",
  // A read failed; the registration itself was not judged.
  "lookup_failed",
  // The app remains eligible but its independently versioned look row is malformed.
  "look_invalid",
  // Account-scoped projection (resolveAppCatalogEntry).
  "connection_unavailable",
  // A listing's one `app_bot_catalog` read returned a row for this app that does not parse.
  "bot_row_invalid",
  // Runtime resolution and turn dispatch (getSpecialistServiceConfig, dispatchBotTurn).
  "pinned_version_changed", "runtime_mismatch", "runtime_unusable", "turn_config_mismatch",
  // Database-backed registry (resolveVerifiedApp, ATUM_APP_REGISTRY_MODE shadow or enforce).
  // Deployment configuration the registry cannot run without; never a judgement on the app.
  "registry_mode_invalid", "registry_trust_config_invalid",
  // The stored document does not hash, parse or name the app it is pinned to.
  "registry_document_invalid",
  // The pinned version's current approval generation: absent, or present and not accepted.
  "registry_approval_missing", "registry_approval_withdrawn", "registry_approval_revoked",
  "registry_key_unknown", "registry_signature_invalid", "registry_statement_mismatch",
  // A served launch, network or panel projection differs from the verified declarations.
  "declaration_mismatch",
] as const;
export type CatalogOmissionReason = (typeof CATALOG_OMISSION_REASONS)[number];

/**
 * A steady condition (an app that was never promoted, an outage) would
 * otherwise print once per request. One line per app per state change keeps
 * the signal and drops the flood: a run of the same reason prints once, and a
 * different reason for the same app prints because the state changed.
 */
const MAX_TRACKED = 256;
/** Keyed by app; insertion order is state-change order, and a key is deleted before it is set again. */
const lastState = new Map<string, string>();

function rememberState(app: string, reason: string): void {
  lastState.delete(app);
  while (lastState.size >= MAX_TRACKED) {
    const oldest = lastState.keys().next();
    if (oldest.done) break;
    lastState.delete(oldest.value);
  }
  lastState.set(app, reason);
}

const KNOWN_REASONS: ReadonlySet<string> = new Set(CATALOG_OMISSION_REASONS);

/** Test seam: forget what was already logged. */
export function resetCatalogOmissionLog(): void {
  lastState.clear();
}

/**
 * One structural line: `[apps] catalog_omitted app=<slug> reason=<reason>`.
 * Only the registered slug and a closed reason are printed, never a user id,
 * a version id, a digest or a row. An absent or non-slug-shaped slug prints as
 * `unknown`, and a reason outside the closed list prints as the fixed reason
 * `unknown`, so neither request input nor a bad cast can inject text into the
 * line. The same reason for the same app prints once, however often it is
 * observed; it prints again only after a different reason changed that app's
 * state. The state map is capped at 256 entries, oldest evicted first.
 */
export function logCatalogOmitted(slug: string | null, reason: CatalogOmissionReason): void {
  const parsed = AppSlugSchema.safeParse(slug);
  const app = parsed.success ? parsed.data : "unknown";
  const safeReason = KNOWN_REASONS.has(reason) ? reason : "unknown";
  if (lastState.get(app) === safeReason) return;
  rememberState(app, safeReason);
  console.warn(`[apps] catalog_omitted app=${app} reason=${safeReason}`);
}
