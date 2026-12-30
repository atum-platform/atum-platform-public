import type { BotApiParseMode } from "@atum/protocol/bot-api";

import { BotApiHttpError } from "./errors";

const esc = (value: string) => value.replace(/&/gu, "&amp;").replace(/</gu, "&lt;").replace(/>/gu, "&gt;");
const attr = (value: string) => esc(value).replace(/"/gu, "&quot;");
const bad = () => new BotApiHttpError(400, "Bad Request: can't parse entities");

function decodeHtmlText(value: string): string {
  return value
    .replace(/&#x([0-9a-f]+);/giu, (_match, hex: string) => String.fromCodePoint(Number.parseInt(hex, 16)))
    .replace(/&#([0-9]+);/gu, (_match, decimal: string) => String.fromCodePoint(Number.parseInt(decimal, 10)))
    .replace(/&lt;/giu, "<")
    .replace(/&gt;/giu, ">")
    .replace(/&quot;/giu, "\"")
    .replace(/&amp;/giu, "&");
}

function safeInlineUrl(value: string): string {
  let url: URL;
  try { url = new URL(value); } catch { throw bad(); }
  if (url.username || url.password) throw bad();
  if (url.protocol === "http:" || url.protocol === "https:") return value;
  if (url.protocol === "mailto:" && /^mailto:[^@\s]+@[^@\s]+$/u.test(value)) return value;
  throw bad();
}

interface ParsedText { body: string; formattedBody: string }

const htmlTags: Record<string, { open: string; close: string }> = {
  b: { open: "<strong>", close: "</strong>" },
  strong: { open: "<strong>", close: "</strong>" },
  i: { open: "<em>", close: "</em>" },
  em: { open: "<em>", close: "</em>" },
  u: { open: "<u>", close: "</u>" },
  ins: { open: "<u>", close: "</u>" },
  s: { open: "<del>", close: "</del>" },
  strike: { open: "<del>", close: "</del>" },
  del: { open: "<del>", close: "</del>" },
  "tg-spoiler": { open: "<span data-mx-spoiler>", close: "</span>" },
  blockquote: { open: "<blockquote>", close: "</blockquote>" },
  code: { open: "<code>", close: "</code>" },
  pre: { open: "<pre>", close: "</pre>" },
};

/** Own-key lookup: tag names never resolve to inherited prototype members. */
function own<T>(table: Readonly<Record<string, T>>, key: string): T | undefined {
  return Object.hasOwn(table, key) ? table[key] : undefined;
}

const legacyHtmlTagNames = new Set([...Object.keys(htmlTags), "a"]);

/**
 * `html_full` (BOT_API_HTML_FULL_EMIT): the rest of the Matrix
 * `org.matrix.custom.html` suggested subset (spec v1.19 §m.room.message
 * msgtypes). `img` is deliberately absent: apps never learn an `mxc://` URI
 * (the host uploads photo bytes), so there is no Bot API-uploaded source to
 * admit. `div[data-mx-maths]` / `span[data-mx-maths]` are not admitted either.
 */
type HtmlFullKind = "inline" | "block" | "list" | "item" | "table" | "section" | "row" | "cell" | "void";
const htmlFullTags: Record<string, { kind: HtmlFullKind; attrs: readonly string[] }> = {
  h1: { kind: "block", attrs: [] }, h2: { kind: "block", attrs: [] }, h3: { kind: "block", attrs: [] },
  h4: { kind: "block", attrs: [] }, h5: { kind: "block", attrs: [] }, h6: { kind: "block", attrs: [] },
  p: { kind: "block", attrs: [] },
  div: { kind: "block", attrs: [] },
  details: { kind: "block", attrs: [] },
  summary: { kind: "block", attrs: [] },
  caption: { kind: "block", attrs: [] },
  ul: { kind: "list", attrs: [] },
  ol: { kind: "list", attrs: ["start"] },
  li: { kind: "item", attrs: [] },
  table: { kind: "table", attrs: [] },
  thead: { kind: "section", attrs: [] },
  tbody: { kind: "section", attrs: [] },
  tr: { kind: "row", attrs: [] },
  th: { kind: "cell", attrs: [] },
  td: { kind: "cell", attrs: [] },
  sup: { kind: "inline", attrs: [] },
  sub: { kind: "inline", attrs: [] },
  span: { kind: "inline", attrs: ["data-mx-color", "data-mx-bg-color", "data-mx-spoiler", "class"] },
  font: { kind: "inline", attrs: ["data-mx-color", "data-mx-bg-color", "color"] },
  code: { kind: "inline", attrs: ["class"] },
  a: { kind: "inline", attrs: ["href", "target"] },
  br: { kind: "void", attrs: [] },
  hr: { kind: "void", attrs: [] },
};
const containerChildren: Record<string, ReadonlySet<string>> = {
  ul: new Set(["li"]),
  ol: new Set(["li"]),
  table: new Set(["caption", "thead", "tbody", "tr"]),
  thead: new Set(["tr"]),
  tbody: new Set(["tr"]),
  tr: new Set(["th", "td"]),
};
const requiredParent: Record<string, ReadonlySet<string>> = {
  li: new Set(["ul", "ol"]),
  caption: new Set(["table"]),
  thead: new Set(["table"]),
  tbody: new Set(["table"]),
  tr: new Set(["table", "thead", "tbody"]),
  th: new Set(["tr"]),
  td: new Set(["tr"]),
  summary: new Set(["details"]),
};
const MAX_HTML_DEPTH = 100;
const HEX_COLOR = /^#[0-9a-f]{6}$/iu;
const CODE_LANGUAGE_CLASS = /^language-[A-Za-z0-9_+#.-]{1,32}$/u;
const OL_START = /^-?(?:0|[1-9][0-9]{0,8})$/u;
const LINK_TARGET = /^_(?:blank|self|parent|top)$/u;
const MAX_SPOILER_REASON_UTF16 = 120;

interface HtmlFrame {
  source: string;
  close: string;
  /** html_full only: decoded link target and where its label starts in the plain body. */
  href?: string;
  labelStart?: number;
  kind?: HtmlFullKind;
  next?: number;
  cells?: number;
}

/** Plain-text projection with block-aware line breaks (html_full only). */
class PlainProjection {
  private value = "";
  private atLineStart = true;
  private boundaryAtEnd = false;
  text(value: string): void {
    if (!value) return;
    this.value += value;
    this.atLineStart = value.endsWith("\n");
    this.boundaryAtEnd = false;
  }
  prefix(value: string): void {
    this.value += value;
    this.atLineStart = true;
    this.boundaryAtEnd = false;
  }
  line(): void {
    if (!this.value || this.atLineStart) return;
    this.value += "\n";
    this.atLineStart = true;
    this.boundaryAtEnd = true;
  }
  get length(): number {
    return this.value.length;
  }
  since(start: number): string {
    return this.value.slice(start);
  }
  finish(): string {
    return this.boundaryAtEnd ? this.value.slice(0, -1) : this.value;
  }
}

function parseHtmlFullAttributes(raw: string): Map<string, string | true> {
  const attrs = new Map<string, string | true>();
  for (const match of raw.matchAll(/\s+([A-Za-z][A-Za-z0-9-]*)(?:="([^"]*)"|='([^']*)')?/gu)) {
    const name = match[1]!.toLowerCase();
    if (attrs.has(name)) throw bad();
    attrs.set(name, match[2] ?? match[3] ?? true);
  }
  return attrs;
}

function stringAttr(value: string | true | undefined): string | undefined {
  if (value === undefined) return undefined;
  if (value === true) throw bad();
  return value;
}

function colorAttr(value: string | true | undefined): string | undefined {
  const color = stringAttr(value);
  if (color === undefined) return undefined;
  if (!HEX_COLOR.test(color)) throw bad();
  return color.toLowerCase();
}

/** Validate one `html_full` start tag and return its canonical Matrix HTML. */
/**
 * html_full entity decoding: every reference is decoded exactly once, in a
 * single pass, as a native HTML parser does (`&#38;amp;` stays the literal
 * `&amp;`). References to surrogates or past U+10FFFF are refused. The frozen
 * path keeps its chained `decodeHtmlText`, byte-identical to v1.1.
 */
function decodeHtmlEntitiesOnce(value: string): string {
  return value.replace(/&(?:#x([0-9a-f]+)|#([0-9]+)|(lt|gt|quot|amp));/giu, (_match, hex?: string, decimal?: string, named?: string) => {
    if (named !== undefined) return ({ lt: "<", gt: ">", quot: "\"", amp: "&" } as Record<string, string>)[named.toLowerCase()]!;
    const codePoint = hex !== undefined ? Number.parseInt(hex, 16) : Number.parseInt(decimal!, 10);
    if (!(codePoint <= 0x10ffff) || (codePoint >= 0xd800 && codePoint <= 0xdfff)) throw bad();
    return String.fromCodePoint(codePoint);
  });
}

/**
 * html_full decodes an `href` once (`decodeHtmlEntitiesOnce`) before
 * validation, so `&amp;` separates query parameters as written; that one
 * result is validated, emitted and used for previews. The frozen path keeps
 * validating the raw value, byte-identical to v1.1.
 */
function decodedInlineUrl(raw: string): string {
  return safeInlineUrl(decodeHtmlEntitiesOnce(raw));
}

function htmlFullOpen(name: string, attrs: Map<string, string | true>): { open: string; close: string; href?: string } {
  const legacy = own(htmlTags, name);
  if (legacy && (attrs.size === 0 || !own(htmlFullTags, name))) {
    if (attrs.size) throw bad();
    return legacy;
  }
  const spec = own(htmlFullTags, name);
  if (!spec) throw bad();
  for (const key of attrs.keys()) if (!spec.attrs.includes(key)) throw bad();
  if (spec.kind === "void") return { open: `<${name}>`, close: "" };
  if (name === "ol") {
    const start = stringAttr(attrs.get("start"));
    if (start !== undefined && !OL_START.test(start)) throw bad();
    return { open: start === undefined ? "<ol>" : `<ol start="${Number(start)}">`, close: "</ol>" };
  }
  if (name === "code") {
    const language = stringAttr(attrs.get("class"));
    if (language === undefined || !CODE_LANGUAGE_CLASS.test(language)) throw bad();
    return { open: `<code class="${attr(language)}">`, close: "</code>" };
  }
  if (name === "a") {
    const href = stringAttr(attrs.get("href"));
    if (href === undefined || !href) throw bad();
    const target = stringAttr(attrs.get("target"));
    if (target !== undefined && !LINK_TARGET.test(target)) throw bad();
    const targetAttr = target === undefined ? "" : ` target="${target}"`;
    const url = decodedInlineUrl(href);
    return { open: `<a href="${attr(url)}"${targetAttr}>`, close: "</a>", href: url };
  }
  if (name === "span" || name === "font") {
    // `font` is deprecated since Matrix v1.10; it is normalized to the
    // equivalent `span` so new events never carry the deprecated tag.
    const legacyColor = colorAttr(attrs.get("color"));
    const mxColor = colorAttr(attrs.get("data-mx-color"));
    if (legacyColor !== undefined && mxColor !== undefined) throw bad();
    const color = mxColor ?? legacyColor;
    const background = colorAttr(attrs.get("data-mx-bg-color"));
    const className = stringAttr(attrs.get("class"));
    if (className !== undefined && className !== "tg-spoiler") throw bad();
    // `data-mx-spoiler` may be bare or carry a reason (Matrix spoiler
    // messages); Telegram's `class="tg-spoiler"` maps to the bare form.
    const spoilerRaw = attrs.get("data-mx-spoiler");
    let spoiler = "";
    if (typeof spoilerRaw === "string" && spoilerRaw !== "") {
      let reason: string;
      reason = decodeHtmlEntitiesOnce(spoilerRaw);
      if (reason.length > MAX_SPOILER_REASON_UTF16 || /[\u0000-\u001f\u007f]/u.test(reason)) throw bad();
      spoiler = ` data-mx-spoiler="${attr(reason)}"`;
    } else if (spoilerRaw !== undefined || className === "tg-spoiler") spoiler = " data-mx-spoiler";
    const colorAttrs = `${color === undefined ? "" : ` data-mx-color="${color}"`}${background === undefined ? "" : ` data-mx-bg-color="${background}"`}`;
    return { open: `<span${colorAttrs}${spoiler}>`, close: "</span>" };
  }
  return { open: `<${name}>`, close: `</${name}>` };
}

/**
 * Telegram-compatible HTML parse mode. With `htmlFull` off (the default) this
 * is byte-identical to the frozen v1 Telegram subset, including its 400s.
 */
function html(input: string, htmlFull = false): ParsedText {
  const stack: HtmlFrame[] = [];
  const plain = new PlainProjection();
  const formatted: string[] = [];
  const top = () => stack[stack.length - 1];
  const listDepth = () => stack.filter((frame) => frame.kind === "list").length;
  const assertChild = (name: string) => {
    const parent = top()?.source;
    const allowedChildren = parent ? own(containerChildren, parent) : undefined;
    if (allowedChildren && !allowedChildren.has(name)) throw bad();
    const parents = own(requiredParent, name);
    if (parents && !(parent && parents.has(parent))) throw bad();
    if (stack.length >= MAX_HTML_DEPTH) throw bad();
  };
  for (const token of input.split(/(<[^>]*>)/gu)) {
    if (!token) continue;
    if (!token.startsWith("<")) {
      let decoded: string;
      try { decoded = htmlFull ? decodeHtmlEntitiesOnce(token) : decodeHtmlText(token); } catch { throw bad(); }
      const parent = top()?.source;
      if (htmlFull && parent && own(containerChildren, parent)) {
        // Lists, tables and table rows hold elements only; formatting
        // whitespace between them carries no meaning in either body.
        if (/^[ \t\r\n]*$/u.test(decoded)) continue;
        throw bad();
      }
      plain.text(decoded);
      formatted.push(esc(decoded));
      continue;
    }
    const close = /^<\/([a-z][a-z0-9-]*)>$/iu.exec(token);
    if (close) {
      const source = close[1]!.toLowerCase();
      if (!legacyHtmlTagNames.has(source) && !(htmlFull && own(htmlFullTags, source))) throw bad();
      const current = stack.pop();
      if (!current || current.source !== source) throw bad();
      formatted.push(current.close);
      if (current.href !== undefined) {
        // Plain-text fallback keeps the destination: "label (url)".
        const label = plain.since(current.labelStart ?? 0);
        if (!label) plain.text(current.href);
        else if (label !== current.href) plain.text(` (${current.href})`);
      }
      if (current.kind && current.kind !== "inline" && current.kind !== "cell") plain.line();
      continue;
    }
    const open = /^<(b|strong|i|em|u|ins|s|strike|del|tg-spoiler|blockquote|code|pre)>$/iu.exec(token);
    if (open) {
      const source = open[1]!.toLowerCase();
      const mapped = htmlTags[source];
      if (!mapped) throw bad();
      if (htmlFull) assertChild(source);
      stack.push({ source, close: mapped.close });
      formatted.push(mapped.open);
      continue;
    }
    const link = /^<a\s+href=(?:"([^"]+)"|'([^']+)')>$/iu.exec(token);
    if (link) {
      const raw = link[1] ?? link[2]!;
      const href = htmlFull ? decodedInlineUrl(raw) : safeInlineUrl(raw);
      if (htmlFull) assertChild("a");
      stack.push(htmlFull ? { source: "a", close: "</a>", href, labelStart: plain.length } : { source: "a", close: "</a>" });
      formatted.push(`<a href="${attr(href)}">`);
      continue;
    }
    if (!htmlFull) throw bad();
    const generic = /^<([A-Za-z][A-Za-z0-9-]*)((?:\s+[A-Za-z][A-Za-z0-9-]*(?:="[^"]*"|='[^']*')?)*)\s*(\/)?>$/u.exec(token);
    if (!generic) throw bad();
    const source = generic[1]!.toLowerCase();
    const kind = own(htmlFullTags, source)?.kind ?? (own(htmlTags, source) ? undefined : "invalid");
    if (kind === "invalid") throw bad();
    if (generic[3] && kind !== "void") throw bad();
    assertChild(source);
    const tag = htmlFullOpen(source, parseHtmlFullAttributes(generic[2] ?? ""));
    formatted.push(tag.open);
    if (kind === "void") {
      if (source === "br") plain.text("\n");
      else { plain.line(); plain.text("---"); plain.line(); }
      continue;
    }
    const frame: HtmlFrame = {
      source,
      close: tag.close,
      ...(kind ? { kind } : {}),
      ...(tag.href !== undefined ? { href: tag.href, labelStart: plain.length } : {}),
    };
    if (kind === "list") {
      plain.line();
      frame.next = source === "ol" ? Number(/start="(-?[0-9]+)"/u.exec(tag.open)?.[1] ?? "1") : 0;
    } else if (kind === "item") {
      const list = top()!;
      plain.line();
      const marker = list.source === "ol" ? `${list.next!}. ` : "• ";
      if (list.source === "ol") list.next! += 1;
      plain.prefix(`${"  ".repeat(Math.max(0, listDepth() - 1))}${marker}`);
    } else if (kind === "row") {
      plain.line();
      frame.cells = 0;
    } else if (kind === "cell") {
      const row = top()!;
      if (row.cells! > 0) plain.text(" | ");
      row.cells! += 1;
    } else if (kind && kind !== "inline") {
      plain.line();
    }
    stack.push(frame);
  }
  if (stack.length) throw bad();
  // html_full output is well-formed Unicode: raw lone surrogates are refused by
  // the request schema, and decodeHtmlEntitiesOnce refuses surrogate references.
  return { body: plain.finish(), formattedBody: formatted.join("") };
}

const markdownV2Reserved = new Set(["_", "*", "[", "]", "(", ")", "~", "`", ">", "#", "+", "-", "=", "|", "{", "}", ".", "!"]);

function markdownInline(input: string, v2: boolean): ParsedText {
  const plain: string[] = [], formatted: string[] = [];
  let index = 0;
  while (index < input.length) {
    if (input[index] === "\\") {
      if (index + 1 >= input.length) throw bad();
      const literal = input[index + 1]!;
      plain.push(literal);
      formatted.push(esc(literal));
      index += 2;
      continue;
    }
    if (input.startsWith("```", index)) {
      const end = input.indexOf("```", index + 3);
      if (end < 0) throw bad();
      const literal = input.slice(index + 3, end);
      plain.push(literal);
      formatted.push(`<pre><code>${esc(literal)}</code></pre>`);
      index = end + 3;
      continue;
    }
    if (input[index] === "`") {
      const end = input.indexOf("`", index + 1);
      if (end < 0) throw bad();
      const literal = input.slice(index + 1, end);
      plain.push(literal);
      formatted.push(`<code>${esc(literal)}</code>`);
      index = end + 1;
      continue;
    }
    if (input[index] === "[") {
      const match = /^\[([^\r\n]+?)\]\(([^\s)]+)\)/u.exec(input.slice(index));
      if (!match) throw bad();
      const label = markdownInline(match[1]!, v2);
      const href = safeInlineUrl(match[2]!);
      plain.push(label.body);
      formatted.push(`<a href="${attr(href)}">${label.formattedBody}</a>`);
      index += match[0].length;
      continue;
    }
    const choices: readonly [string, string, string][] = v2
      ? [["||", "<span data-mx-spoiler>", "</span>"], ["__", "<u>", "</u>"], ["*", "<strong>", "</strong>"], ["_", "<em>", "</em>"], ["~", "<del>", "</del>"]]
      : [["*", "<strong>", "</strong>"], ["_", "<em>", "</em>"]];
    const choice = choices.find(([delimiter]) => input.startsWith(delimiter, index));
    if (choice) {
      const [delimiter, open, close] = choice;
      const end = input.indexOf(delimiter, index + delimiter.length);
      if (end <= index + delimiter.length) throw bad();
      const nested = markdownInline(input.slice(index + delimiter.length, end), v2);
      plain.push(nested.body);
      formatted.push(`${open}${nested.formattedBody}${close}`);
      index = end + delimiter.length;
      continue;
    }
    const literal = input[index]!;
    if (v2 && markdownV2Reserved.has(literal)) throw bad();
    plain.push(literal);
    formatted.push(esc(literal));
    index += 1;
  }
  return { body: plain.join(""), formattedBody: formatted.join("") };
}

function markdown(input: string, v2: boolean): ParsedText {
  if (v2 && input.startsWith("> ")) {
    const parsed = markdownInline(input.slice(2), true);
    return { body: parsed.body, formattedBody: `<blockquote>${parsed.formattedBody}</blockquote>` };
  }
  return markdownInline(input, v2);
}

export interface FormattedText { body: string; formattedBody?: string }
export interface BotApiFormatOptions {
  /** `html_full` capability (BOT_API_HTML_FULL_EMIT). Off: frozen Telegram subset. */
  htmlFull?: boolean;
}
export function formatBotApiText(body: string, mode?: BotApiParseMode, options: BotApiFormatOptions = {}): FormattedText {
  if (!mode) return { body };
  return mode === "HTML" ? html(body, options.htmlFull === true) : markdown(body, mode === "MarkdownV2");
}

const MAX_TEXT_BODY_UTF16 = 4096;
const MAX_CAPTION_BODY_UTF16 = 1024;
const MAX_FORMATTED_BODY_UTF16 = 16_384;

/**
 * html_full output can grow past its input (escaping, `label (url)`, list and
 * rule projections). Check the final `body` (Telegram's 4096/1024 limits,
 * which SQL also enforces) and `formatted_body` (the publisher's 16,384 UTF-16
 * bound) before reserve, with the Bot API's existing too-long errors.
 */
export function assertHtmlFullRenderedLimits(rendered: FormattedText, kind: "message" | "caption"): void {
  // A projection can leave only whitespace (e.g. a lone `<br>`), which the
  // publisher refuses: Telegram's empty-text wording, or its caption twin.
  if (!rendered.body.trim()) {
    throw new BotApiHttpError(400, kind === "message" ? "Bad Request: message text is empty" : "Bad Request: caption is empty");
  }
  const maxBody = kind === "message" ? MAX_TEXT_BODY_UTF16 : MAX_CAPTION_BODY_UTF16;
  if (rendered.body.length > maxBody || (rendered.formattedBody?.length ?? 0) > MAX_FORMATTED_BODY_UTF16) {
    throw new BotApiHttpError(400, `Bad Request: ${kind} is too long`);
  }
}

// Exactly the canonical tags the frozen Telegram subset can emit (HTML and
// Markdown modes). Anything else in a formatted body needs `html_full`.
const FROZEN_SUBSET_TAG = /^<(?:\/?(?:strong|em|u|del|blockquote|code|pre|a)|\/span|span data-mx-spoiler|a href="[^"]*")>$/u;

/** True when a rendered formatted body uses any tag outside the frozen subset. */
export function formattedBodyRequiresHtmlFull(formattedBody: string | undefined): boolean {
  if (formattedBody === undefined) return false;
  return (formattedBody.match(/<[^>]*>/gu) ?? []).some((tag) => !FROZEN_SUBSET_TAG.test(tag));
}

const RUN_PRESERVING_TAGS = new Set(["strong", "em", "u", "del", "span", "sup", "sub"]);
const BARE_URL = /https?:\/\/[^\s<>"'`]+/giu;

function decodeOwnHtml(value: string): string {
  return value.replace(/&quot;/gu, "\"").replace(/&lt;/gu, "<").replace(/&gt;/gu, ">").replace(/&amp;/gu, "&");
}

function trimBareUrl(candidate: string): string {
  let url = candidate.replace(/[.,;:!?]+$/u, "");
  for (const [open, close] of [["(", ")"], ["[", "]"], ["{", "}"]] as const) {
    while (url.endsWith(close) && url.split(open).length < url.split(close).length) url = url.slice(0, -1);
    url = url.replace(/[.,;:!?]+$/u, "");
  }
  return url;
}

/**
 * Links in a rendered message, in reading order: inline-link targets
 * (`<a href>` / Markdown `[label](url)`) and bare `http(s)://` URLs in visible
 * text. Code/pre content and link labels are never scanned. Input is only the
 * message's own rendered text (our canonical HTML or the plain body), so a
 * preview candidate is never scraped from anything else.
 */
export function collectBotApiMessageLinks(rendered: FormattedText): string[] {
  const links: string[] = [];
  const scan = (text: string) => {
    for (const match of text.matchAll(BARE_URL)) {
      const url = trimBareUrl(match[0]);
      if (/^https?:\/\/[^/?#]/iu.test(url)) links.push(url);
    }
  };
  if (rendered.formattedBody === undefined) {
    scan(rendered.body);
    return links;
  }
  let run = "";
  let literalDepth = 0;
  let inLink = false;
  const flush = () => { scan(run); run = ""; };
  for (const token of rendered.formattedBody.split(/(<[^>]*>)/gu)) {
    if (!token) continue;
    if (!token.startsWith("<")) {
      if (literalDepth === 0 && !inLink) run += decodeOwnHtml(token);
      continue;
    }
    const tag = /^<(\/?)([a-z0-9-]+)/u.exec(token);
    const closing = tag?.[1] === "/";
    const name = tag?.[2] ?? "";
    if (RUN_PRESERVING_TAGS.has(name)) continue;
    flush();
    if (name === "code" || name === "pre") literalDepth += closing ? -1 : 1;
    else if (name === "a") {
      inLink = !closing;
      const href = closing ? undefined : /\shref="([^"]*)"/u.exec(token)?.[1];
      if (href !== undefined && literalDepth === 0) links.push(decodeOwnHtml(href));
    }
  }
  flush();
  return links;
}
