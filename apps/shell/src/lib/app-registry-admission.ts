/**
 * Admission checks for a registration document: Guardrails G8 and G9 and the
 * shared glyph vocabulary.
 *
 * These are the checks a database cannot run. `app-registration.ts` applies
 * them to the bundled active and staged files; the registry promotion tool
 * applies the same functions to every document before it is stored and again
 * before it is approved (plug-and-play plan §2.4, "Admission checks"). The
 * functions were moved here unchanged from `app-registration.ts`, which
 * re-exports them, so both paths share one implementation.
 *
 * Pure: no I/O, no environment, no bundled file.
 */
import { appSurfaceGlyphIssues } from "@atum/protocol";

import type { AppRegistration } from "./app-registration.ts";

/**
 * Guardrail G8: a document offered for admission is the public projection and
 * must not carry private `agentSources`. Presence of the own key is refused,
 * whatever its value, and it is checked on the raw value before parsing
 * because the registration schema accepts the key.
 */
export function hasPrivateAgentSources(raw: unknown): boolean {
  return Boolean(raw && typeof raw === "object" && !Array.isArray(raw) && Object.hasOwn(raw, "agentSources"));
}

/**
 * `atum.bot-api/1.5` declaration rule: every glyph an app declares (panel and
 * composer route icons, starter chip icons) resolves in the one shared glyph
 * vocabulary (`resolveAppGlyph`) and is not App-Review-excluded. It is checked
 * where a registration is introduced (CI over the bundled file and
 * `scripts/app-registration.mjs --check`), never in the runtime parser, so an
 * already approved registration supplied at runtime keeps working unchanged.
 */
export function appRegistrationGlyphIssues(entry: AppRegistration): string[] {
  const surface = entry.surface;
  if (!surface) return [];
  return appSurfaceGlyphIssues(surface).map(({ path, name, issue }) =>
    `${entry.specialist.id}: ${path} "${name}" is ${issue === "unknown_glyph"
      ? "not in the shared glyph vocabulary" : "excluded from the iOS binary for App Review"}`);
}

/**
 * Every specialist field consumed by I1A-pinned `apps/shell/src/lib/specialists/config.ts`.
 * Guardrail G9: active and staged entries for an app must keep all of these deeply identical.
 * A promotion that must change them is a separately reviewed lock change, not a P3 staged rollout.
 */
export const I1A_SPECIALIST_CONFIG_FIELDS = Object.freeze([
  "id",
  "name",
  "subtitle",
  "status",
  "accent",
  "verified",
  "rosterOrder",
  "avatar",
  "avatarSrc",
  "intake",
  "protocolCapabilities",
  "sharedMemoryCategories",
  "bio",
] as const);

/**
 * Exact structural deep equality preserving exact UTF-16 code units (no NFC
 * collapsing), distinguishing omitted own keys from explicit `undefined`, and
 * never throwing on nested `undefined` values (Guardrail G9).
 */
function exactDeepEqual(left: unknown, right: unknown): boolean {
  if (Object.is(left, right)) return true;
  if (left === null || right === null || typeof left !== "object" || typeof right !== "object") {
    return false;
  }
  if (Array.isArray(left) || Array.isArray(right)) {
    if (!Array.isArray(left) || !Array.isArray(right) || left.length !== right.length) return false;
    for (let i = 0; i < left.length; i += 1) {
      if (!exactDeepEqual(left[i], right[i])) return false;
    }
    return true;
  }
  const leftRecord = left as Record<string, unknown>;
  const rightRecord = right as Record<string, unknown>;
  const leftKeys = Object.keys(leftRecord);
  const rightKeys = Object.keys(rightRecord);
  if (leftKeys.length !== rightKeys.length) return false;
  for (const key of leftKeys) {
    if (!Object.hasOwn(rightRecord, key)) return false;
    if (!exactDeepEqual(leftRecord[key], rightRecord[key])) return false;
  }
  return true;
}

/**
 * Guardrail G9: returns every `specialist.*` field that differs between the
 * active and staged entries (including key presence vs absence and exact code-unit
 * string semantics). Empty means every field consumed by I1A-pinned
 * `specialists/config.ts` is deeply identical.
 */
export function stagedSpecialistConfigDiffs(active: AppRegistration, staged: AppRegistration): string[] {
  const activeSpecialist = active.specialist as Record<string, unknown>;
  const stagedSpecialist = staged.specialist as Record<string, unknown>;
  const fields = new Set<string>([
    ...I1A_SPECIALIST_CONFIG_FIELDS,
    ...Object.keys(activeSpecialist),
    ...Object.keys(stagedSpecialist),
  ]);
  const diffs: string[] = [];
  for (const fieldName of fields) {
    const activeHas = Object.hasOwn(activeSpecialist, fieldName);
    const stagedHas = Object.hasOwn(stagedSpecialist, fieldName);
    if (activeHas !== stagedHas) {
      diffs.push(`specialist.${fieldName}`);
      continue;
    }
    if (!activeHas) continue;
    if (!exactDeepEqual(activeSpecialist[fieldName], stagedSpecialist[fieldName])) {
      diffs.push(`specialist.${fieldName}`);
    }
  }
  return diffs;
}

export type AppRegistryAdmissionIssueCode =
  | "agent_sources_forbidden"
  | "specialist_config_mismatch"
  | "glyph_invalid";

export interface AppRegistryAdmissionIssue {
  code: AppRegistryAdmissionIssueCode;
  message: string;
}

/**
 * The three checks together, for one document offered to the registry.
 *
 * `raw` is the document as supplied and `entry` is the same document after
 * `AppRegistrationSchema` parsing; the caller parses, because the schema lives
 * in `app-registration.ts`. `bundled` is the bundled entry for the same slug,
 * or `null` for an app that has none: G9 binds only the legacy slugs that
 * I1A-pinned `specialists/config.ts` still reads from the bundled file.
 */
export function appRegistryAdmissionIssues(input: {
  raw: unknown;
  entry: AppRegistration;
  bundled: AppRegistration | null;
}): AppRegistryAdmissionIssue[] {
  const slug = input.entry.specialist.id;
  const issues: AppRegistryAdmissionIssue[] = [];
  if (hasPrivateAgentSources(input.raw)) {
    issues.push({
      code: "agent_sources_forbidden",
      message: `${slug}: a registry document must not include private agentSources (Guardrail G8)`,
    });
  }
  if (input.bundled) {
    const diffs = stagedSpecialistConfigDiffs(input.bundled, input.entry);
    if (diffs.length > 0) {
      issues.push({
        code: "specialist_config_mismatch",
        message: `${slug}: document differs from the bundled entry on I1A-pinned specialist config fields (${diffs.join(", ")}) (Guardrail G9)`,
      });
    }
  }
  for (const message of appRegistrationGlyphIssues(input.entry)) {
    issues.push({ code: "glyph_invalid", message });
  }
  return issues;
}
