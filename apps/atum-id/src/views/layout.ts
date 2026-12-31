import { escapeHtml } from "./escape.js";

export interface LanguageSwitch {
  /** Same-origin path of this page, or "" for a query on the current URL. */
  path: string;
  label: string;
  hint?: string;
}

/**
 * The document shell shared by every hosted page. `title`, `brand`, `language` and `lang` are plain
 * text. `main` and `footer` are finished HTML.
 *
 * Referrer policy is set per route in the HTTPS handler.
 */
export function page(p: {
  lang: string;
  title: string;
  brand: string;
  language?: LanguageSwitch;
  main: string;
  footer?: string;
}): string {
  const other = p.lang === "vi" ? "en" : "vi";
  const language = p.language
    ? `<a class="language" href="${escapeHtml(p.language.path)}?lang=${other}" hreflang="${other}"${
        p.language.hint ? ` title="${escapeHtml(p.language.hint)}"` : ""
      }><span lang="${other}">${escapeHtml(p.language.label)}</span></a>`
    : "";
  return `<!doctype html>
<html lang="${escapeHtml(p.lang)}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="robots" content="noindex">
<title>${escapeHtml(p.title)}</title>
<link rel="icon" type="image/svg+xml" href="/atum-mark.svg">
<link rel="stylesheet" href="/atum-id.css">
</head>
<body>
<div class="page">
<header class="top">
<span class="brand"><img src="/atum-mark.svg" width="28" height="28" alt="">${escapeHtml(p.brand)}</span>
${language}
</header>
<main>
${p.main}
</main>
${p.footer ? `<footer>${p.footer}</footer>` : ""}
</div>
</body>
</html>
`;
}
