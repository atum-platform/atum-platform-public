import assert from "node:assert/strict";
import test from "node:test";

import { collectArtifactResourceRef } from "./resource-refs.ts";

const artifact = {
  artifact_id: "reading-1",
  type: "reading",
  title: "Natal chart",
  url: "https://moon.example/atum/embed/reading/signed-token",
  status: "ready" as const,
  embed: {
    url: "https://moon.example/atum/embed/reading/signed-token",
    kind: "interactive_view" as const,
    expires_at: "2026-08-02T12:10:00Z",
  },
};

test("collectArtifactResourceRef retains only exact URL-free identity", () => {
  assert.deepEqual(collectArtifactResourceRef([], artifact), [{
    kind: "artifact",
    resource_id: "reading-1",
    type: "reading",
    title: "Natal chart",
    status: "ready",
  }]);
});

test("collectArtifactResourceRef retains typed presentation intent without a URL", () => {
  assert.deepEqual(collectArtifactResourceRef([], {
    ...artifact,
    presentation: { intent: "open" },
  }), [{
    kind: "artifact",
    resource_id: "reading-1",
    type: "reading",
    title: "Natal chart",
    status: "ready",
    presentation: { intent: "open" },
  }]);
});

test("collectArtifactResourceRef drops unsafe ids without failing the specialist reply", () => {
  for (const artifact_id of ["https://evil.test/x", "../secret", "has space", "lá-số"]) {
    assert.deepEqual(collectArtifactResourceRef([], { ...artifact, artifact_id }), []);
  }
});

test("collectArtifactResourceRef ignores identical repeats and rejects conflicts", () => {
  const references = collectArtifactResourceRef([], artifact);
  assert.deepEqual(collectArtifactResourceRef(references, artifact), references);
  assert.throws(
    () => collectArtifactResourceRef(references, { ...artifact, status: "generating" }),
    /conflicting_resource_ref/,
  );
});

test("collectArtifactResourceRef enforces the per-reply bound", () => {
  const references = Array.from({ length: 16 }, (_, index) => ({
    kind: "artifact" as const,
    resource_id: `reading-${index}`,
    type: "reading",
    title: `Reading ${index}`,
    status: "ready" as const,
  }));
  assert.throws(
    () => collectArtifactResourceRef(references, { ...artifact, artifact_id: "reading-17" }),
    /too_many_resource_refs/,
  );
});
