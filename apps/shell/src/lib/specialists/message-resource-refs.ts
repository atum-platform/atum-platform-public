import type { ResourceRef } from "@atum/protocol";

// Keep this browser parser dependency-free instead of bundling Zod through the
// protocol package. Its parity with ResourceRefsSchema and migration 0016 is
// pinned by matching valid/invalid fixture tests in both packages and pgTAP.
export function parseMessageResourceRefs(value: unknown): ResourceRef[] {
  if (!Array.isArray(value) || value.length > 16) return [];
  const seen = new Set<string>();
  const references: ResourceRef[] = [];
  for (const item of value) {
    if (!item || typeof item !== "object" || Array.isArray(item)) return [];
    const candidate = item as Record<string, unknown>;
    const presentation = candidate.presentation;
    const presentationIsValid = presentation === undefined || (
      presentation !== null
      && typeof presentation === "object"
      && !Array.isArray(presentation)
      && Object.keys(presentation).length === 1
      && (presentation as Record<string, unknown>).intent === "open"
    );
    if (
      candidate.kind !== "artifact"
      || typeof candidate.resource_id !== "string"
      || candidate.resource_id.length < 1
      || candidate.resource_id.length > 200
      || typeof candidate.type !== "string"
      || typeof candidate.title !== "string"
      || (candidate.status !== "generating" && candidate.status !== "ready")
      || !presentationIsValid
      || Object.keys(candidate).some((key) => !["kind", "resource_id", "type", "title", "status", "presentation"].includes(key))
      || seen.has(candidate.resource_id)
    ) return [];
    seen.add(candidate.resource_id);
    references.push(candidate as ResourceRef);
  }
  return references;
}
