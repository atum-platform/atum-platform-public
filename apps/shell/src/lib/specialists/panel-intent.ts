const PANEL_ACTION = /\b(open|show|view)\b|(?:mở|hiện|xem|cho xem)/iu;
const PANEL_ARTIFACT = /\b(chart|reading)\b|(?:lá số|bản đọc|biểu đồ)/iu;
const PANEL_NEGATION = /\b(?:do not|don't|dont|never)(?:\s+\S+){0,2}\s+(?:open|show|view)\b|(?:không(?:\s+cần)?|đừng|chưa\s+cần)(?:\s+\S+){0,2}\s+(?:mở|hiện|xem|cho\s+xem)/iu;

/** Protocol-v0 compatibility for Moon only. Never use this as a generic app intent parser. */
export function requestsMoonArtifactPanel(message: string): boolean {
  const normalized = message.trim();
  return !PANEL_NEGATION.test(normalized)
    && PANEL_ACTION.test(normalized)
    && PANEL_ARTIFACT.test(normalized);
}

/**
 * Whether a submitted turn may auto-open the workspace on the last resource of the reply
 * (the legacy last-resource heuristic). Named compatibility for Moon's protocol-v0
 * chart/reading journey only (Plug-and-Play P-a10). It is keyed on the Moon slug and
 * deliberately ignores negotiated capabilities: declaring `panel.artifact` never enables
 * it for any other app. Every other app opens the workspace only by typed
 * `presentation.intent`.
 */
export function allowsMoonLegacyArtifactFallback(specialistId: string | null | undefined, message: string): boolean {
  return specialistId === "moon" && requestsMoonArtifactPanel(message);
}
