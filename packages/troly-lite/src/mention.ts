function escapeRegExp(value: string) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export type MentionMatch = { matched: boolean; addressed: boolean };

/**
 * The one mention grammar used at every boundary.  Offsets are Unicode code
 * points (the same unit Postgres `substring` uses), never JS UTF-16 indices.
 */
export type AssistantMentionSpan = MentionMatch & {
  token: string;
  startOffset: number;
  endOffset: number;
};

export function findAssistantMention(message: string, assistantName: string | null): AssistantMentionSpan | null {
  const names = [...new Set([assistantName?.trim(), "Trợ lý"].filter((name): name is string => Boolean(name)))];
  for (const name of names.sort((left, right) => right.length - left.length)) {
    const pattern = new RegExp(`(^|[\\s,.;:!?()])(@?${escapeRegExp(name)})(?=$|[\\s,.;:!?()])`, "iu");
    const match = pattern.exec(message);
    if (!match) continue;
    const prefix = match[1] ?? "";
    const token = match[2] ?? "";
    const startIndex = (match.index ?? 0) + prefix.length;
    const endIndex = startIndex + token.length;
    const explicitAt = token.startsWith("@");
    const suffix = message.slice(endIndex).trimStart().toLocaleLowerCase("vi");
    if (!explicitAt && /^(của|of)\b/iu.test(suffix)) continue;
    const remainder = `${message.slice(0, startIndex)} ${message.slice(endIndex)}`
      .replace(/[@\s,.;:!?()]+/gu, " ")
      .trim();
    return {
      matched: true,
      addressed: remainder.length > 0,
      token,
      startOffset: [...message.slice(0, startIndex)].length,
      endOffset: [...message.slice(0, endIndex)].length,
    };
  }
  return null;
}

export function detectAssistantMention(message: string, assistantName: string | null): MentionMatch {
  const mention = findAssistantMention(message, assistantName);
  return mention ? { matched: mention.matched, addressed: mention.addressed } : { matched: false, addressed: false };
}
