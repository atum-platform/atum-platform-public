const ENTITIES: Record<string, string> = {
  "&": "&amp;",
  "<": "&lt;",
  ">": "&gt;",
  '"': "&quot;",
  "'": "&#39;",
};

/** Escapes a value for HTML text and for double-quoted attributes. Always quote attributes. */
export function escapeHtml(value: unknown): string {
  return String(value ?? "").replace(/[&<>"']/g, (char) => ENTITIES[char]!);
}

/**
 * Fills `{token}` placeholders and returns HTML. The template and every value are escaped, and
 * values are never scanned for further tokens. Tokens named in `wrap` go inside that element,
 * which is how a user-chosen name gets emphasis and bidi isolation. Unknown tokens stay visible.
 */
export function fill(
  template: string,
  values: Readonly<Record<string, string>>,
  wrap: Readonly<Record<string, "bdi">> = {},
): string {
  return escapeHtml(template).replace(/\{(\w+)\}/g, (token, key: string) => {
    if (!Object.hasOwn(values, key)) return token;
    const value = escapeHtml(values[key]);
    const tag = Object.hasOwn(wrap, key) ? wrap[key] : undefined;
    return tag ? `<${tag}>${value}</${tag}>` : value;
  });
}

/**
 * A link target for an error page, or undefined. Only a bare https origin and path is accepted.
 * Queries, fragments and credentials are refused, so a code, state or token cannot be reflected.
 */
export function safeDestination(value: string | undefined): string | undefined {
  if (!value || !URL.canParse(value)) return undefined;
  const url = new URL(value);
  const bare = url.protocol === "https:" && !url.username && !url.password && !/[?#]/.test(value);
  return bare ? url.href : undefined;
}
