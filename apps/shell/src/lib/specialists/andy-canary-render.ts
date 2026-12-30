// Andy canary render authority — the shell half of the I1A assembly.
//
// This module is byte-pinned by `releases/i1a-andy-canary-assembly.lock.json`. Changing it fails
// `pnpm verify:i1a-assembly` in CI until the lock is re-pinned AND the change is reviewed against
// the Andy canary render authority. See `docs/operations/i1a-andy-canary-assembly.md`.
//
// It exists as its own file specifically so that ordinary shell UI work does not trip that lock.
// These symbols previously lived at the bottom of `components/shell-layout.tsx`, a ~1,700-line file
// owning the roster, chat header, composer, and workspace aside; every unrelated UI edit there
// invalidated the pin. Keep this module free of shell chrome so the pin stays narrow.
//
// The server half is `supabase/migrations/0043_andy_canary_render_authority.sql`, whose
// `atum.persist_andy_canary_turn_reply` owns the content-free `andy_memory` projection written into
// message metadata. `projectAndyMemory` below is the only sanctioned reader of that field.

import { messages, type Locale } from "@/i18n/messages";

type ShellCopy = (typeof messages)[Locale]["shell"];

export type AppTurnFailureKind = "memory_changed" | "timeout" | "incompatible" | "authority" | "invalid_response" | "generic";
export type AndyMemoryProjection = "supplied" | "granted_empty" | "not_authorized" | "revoked";
export type AndyMemoryProjectionResult = AndyMemoryProjection | "unknown" | null;

export function classifyAppTurnFailure(dispatch: unknown): AppTurnFailureKind | null {
  if (!dispatch || typeof dispatch !== "object") return null;
  const state = "state" in dispatch ? dispatch.state : null;
  const code = "error_code" in dispatch ? dispatch.error_code : null;
  if (state !== "failed" || typeof code !== "string") return state === "failed" ? "generic" : null;
  if (code === "changed_during_turn") return "memory_changed";
  if (["provider_timeout", "specialist_upstream_408", "specialist_upstream_504"].includes(code)) return "timeout";
  if (["specialist_upstream_426", "specialist_protocol_header_missing", "andy_version_unavailable", "andy_context_invalid", "andy_remote_service_required", "app_version_unavailable", "app_context_invalid", "app_remote_service_required"].includes(code)) return "incompatible";
  if (["specialist_upstream_401", "specialist_upstream_403", "andy_installation_revoked", "andy_identity_changed", "app_installation_revoked", "app_identity_changed", "app_not_linked"].includes(code)) return "authority";
  if ([
    "empty_terminal_text",
    "canonical_text_mismatch",
    "incomplete_turn",
    "event_after_terminal",
    "unnegotiated_capability_event",
    "malformed_provider_stream",
  ].includes(code)) return "invalid_response";
  return "generic";
}

export function projectAndyMemory(value: unknown): AndyMemoryProjectionResult {
  if (value === null || value === undefined) return null;
  if (typeof value !== "object") return "unknown";
  const projection = value as { v?: unknown; outcome?: unknown; used?: unknown };
  if (projection.v !== 1 || typeof projection.used !== "boolean") return "unknown";
  if (projection.outcome === "supplied" && projection.used) return "supplied";
  if (projection.outcome === "granted_empty" && !projection.used) return "granted_empty";
  if (projection.outcome === "not_authorized" && !projection.used) return "not_authorized";
  if (projection.outcome === "revoked" && !projection.used) return "revoked";
  return "unknown";
}

export function turnFailureCopy(copy: ShellCopy, kind: AppTurnFailureKind, appName: string): string {
  if (kind === "memory_changed") return copy.turnFailedMemoryChanged.replaceAll("{app}", appName);
  if (kind === "timeout") return copy.turnFailedTimeout.replaceAll("{app}", appName);
  if (kind === "incompatible") return copy.turnFailedIncompatible.replaceAll("{app}", appName);
  if (kind === "authority") return copy.turnFailedAuthority.replaceAll("{app}", appName);
  if (kind === "invalid_response") return copy.turnFailedInvalidResponse.replaceAll("{app}", appName);
  return copy.turnFailed;
}
