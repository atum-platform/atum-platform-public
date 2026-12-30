import { sha256 } from "./envelope";
export function botReplyParts(text: string): string[] {
  if (!text.trim() || text.length > 16000 || /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(text)) throw new Error("invalid_reply");
  const parts: string[] = []; let remaining = Array.from(text);
  while (remaining.length > 6000) {
    const window = remaining.slice(0, 6000).join("");
    const paragraph = window.lastIndexOf("\n\n"), line = window.lastIndexOf("\n");
    let offset = paragraph >= 0 ? paragraph + 2 : line >= 0 ? line + 1 : 0;
    if (!offset) { const whitespace = [...window.matchAll(/\s/gu)].at(-1); offset = whitespace ? whitespace.index! + whitespace[0].length : window.length; }
    const count = Array.from(window.slice(0, offset)).length;
    parts.push(remaining.splice(0, count).join(""));
  }
  if (remaining.length) parts.push(remaining.join(""));
  if (parts.length > 4) throw new Error("invalid_reply");
  return parts;
}
export const botPartHashes = (text: string) => botReplyParts(text).map(sha256);
