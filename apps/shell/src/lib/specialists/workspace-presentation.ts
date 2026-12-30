import type { ResourceRef } from "@atum/protocol";

/**
 * Selects one exact resource from a completed foreground Turn.
 * Typed app intent is authoritative. The fallback exists only for Moon's
 * protocol-v0 chart/reading journey and must never be enabled generically.
 */
export function selectWorkspacePresentationResource(
  resources: readonly ResourceRef[],
  allowMoonLegacyFallback: boolean,
): ResourceRef | null {
  const typed = [...resources].reverse()
    .find((resource) => resource.presentation?.intent === "open");
  return typed ?? (allowMoonLegacyFallback ? resources.at(-1) ?? null : null);
}
