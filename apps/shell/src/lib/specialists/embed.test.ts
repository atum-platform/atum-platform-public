import assert from "node:assert/strict";
import test from "node:test";
import type { Artifact } from "@atum/protocol";
import { isAllowedSpecialistEmbedUrl, sanitizeArtifactEmbeds } from "./embed.ts";

const baseUrl = new URL("https://moon.example");
const artifact: Artifact = {
  artifact_id: "reading-1",
  type: "reading",
  title: "Reading",
  url: "https://moon.example/s/public",
  status: "ready",
  embed: {
    url: "https://moon.example/atum/embed/reading/signed-token",
    kind: "interactive_view",
    expires_at: "2026-08-02T12:10:00Z",
  },
};

test("specialist embeds are constrained to the configured origin and route", () => {
  assert.equal(isAllowedSpecialistEmbedUrl(baseUrl, artifact.embed!.url), true);
  assert.equal(isAllowedSpecialistEmbedUrl(baseUrl, "https://evil.example/atum/embed/reading/token"), false);
  assert.equal(isAllowedSpecialistEmbedUrl(baseUrl, "https://moon.example/readings/1"), false);
  assert.equal(isAllowedSpecialistEmbedUrl(baseUrl, "https://moon.example/atum/embed/reading/token?next=https://evil.example"), false);
});

test("unnegotiated, expired, and invalid embeds are stripped without losing the fallback artifact", () => {
  const beforeExpiry = Date.parse("2026-08-02T12:09:00Z");
  assert.equal(sanitizeArtifactEmbeds([artifact], baseUrl, true, beforeExpiry)[0]?.embed?.kind, "interactive_view");
  assert.equal(sanitizeArtifactEmbeds([artifact], baseUrl, false, beforeExpiry)[0]?.embed, undefined);
  assert.equal(sanitizeArtifactEmbeds([artifact], baseUrl, true, Date.parse("2026-08-02T12:10:00Z"))[0]?.embed, undefined);
  assert.equal(sanitizeArtifactEmbeds([{ ...artifact, embed: { ...artifact.embed!, url: "https://evil.example/atum/embed/reading/token" } }], baseUrl, true, beforeExpiry)[0]?.embed, undefined);
  assert.equal(sanitizeArtifactEmbeds([artifact], baseUrl, false, beforeExpiry)[0]?.url, artifact.url);
});
