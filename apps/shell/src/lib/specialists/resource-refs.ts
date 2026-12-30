import {
  ResourceRefSchema,
  ResourceRefsSchema,
  type ArtifactEventPayload,
  type ResourceRef,
} from "@atum/protocol";

export class ResourceReferenceError extends Error {
  readonly code: "too_many_resource_refs" | "conflicting_resource_ref";

  constructor(code: "too_many_resource_refs" | "conflicting_resource_ref") {
    super(code);
    this.code = code;
  }
}

export function collectArtifactResourceRef(
  references: readonly ResourceRef[],
  artifact: ArtifactEventPayload,
): ResourceRef[] {
  // Artifact v0 allows provider-local identifiers that are not safe to persist
  // as desktop resource pointers. Keep the specialist reply, but omit any ref
  // that could be interpreted as a URL or path by a future client.
  if (!/^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$/.test(artifact.artifact_id)) {
    return [...references];
  }
  const candidate = ResourceRefSchema.parse({
    kind: "artifact",
    resource_id: artifact.artifact_id,
    type: artifact.type,
    title: artifact.title,
    status: artifact.status,
    ...(artifact.presentation ? { presentation: artifact.presentation } : {}),
  });
  const existing = references.find((reference) => reference.resource_id === candidate.resource_id);
  if (existing) {
    if (
      existing.kind === candidate.kind
      && existing.type === candidate.type
      && existing.title === candidate.title
      && existing.status === candidate.status
      && existing.presentation?.intent === candidate.presentation?.intent
    ) return [...references];
    throw new ResourceReferenceError("conflicting_resource_ref");
  }
  if (references.length >= 16) throw new ResourceReferenceError("too_many_resource_refs");
  return ResourceRefsSchema.parse([...references, candidate]);
}
