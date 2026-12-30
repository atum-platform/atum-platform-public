import type { Artifact } from "@atum/protocol";

export function isAllowedSpecialistEmbedUrl(baseUrl: URL, candidate: string): boolean {
  try {
    const url = new URL(candidate);
    return (url.protocol === "http:" || url.protocol === "https:")
      && url.origin === baseUrl.origin
      && url.username === ""
      && url.password === ""
      && url.hash === ""
      && url.search === ""
      && url.pathname.startsWith("/atum/embed/");
  } catch {
    return false;
  }
}

export function sanitizeArtifactEmbeds(
  artifacts: Artifact[],
  baseUrl: URL,
  embedNegotiated: boolean,
  nowMs = Date.now(),
): Artifact[] {
  return artifacts.map((artifact) => {
    const expiresAt = artifact.embed ? Date.parse(artifact.embed.expires_at) : Number.NaN;
    if (
      embedNegotiated
      && artifact.embed
      && Number.isFinite(expiresAt)
      && expiresAt > nowMs
      && isAllowedSpecialistEmbedUrl(baseUrl, artifact.embed.url)
    ) {
      return artifact;
    }
    const { embed: _embed, ...fallback } = artifact;
    return fallback;
  });
}
