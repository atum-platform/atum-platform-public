# Bot API text amendment: `html_full` and `link_preview_default`

- **Status:** frozen text amendment, 2026-12-10.
- **Amends:** `spec/bot-api/v1.2` (`atum.bot-api-rich-presentation/1.2`) and, for parse modes,
  §5 of `spec/bot-api/v1/README.md` (`atum.bot-api/1.1`). Both base packs are unchanged.
- **Pack version 1.4** is simply the next free Bot API document version (`atum.bot-api/1.3` is the
  chat-chips spec level, which has no pack). The `getCapabilities.spec_level` values are unchanged;
  these behaviours are negotiated only through `getCapabilities.features` and the rich block's
  `requires`.
- **Protocol module:** `@atum/protocol/bot-api` (`BOT_API_RICH_FEATURE_HTML_FULL`,
  `BotApiFeatureNameSchema`, `BotApiRichLinkPreviewStyleSchema`).
- **Database migrations required:** none.

Both features are **off by default**. A Matrix event is shared by every client, so the Shell cannot
send different HTML to different clients. Each feature is enabled globally by its Shell flag only
after the Desktop and iOS renderers that understand it have shipped. With a flag off, Shell output is
byte-identical to the base packs, including the base `400` errors.

| Feature (`getCapabilities.features`) | Shell flag | Effective when |
|---|---|---|
| `html_full` | `BOT_API_HTML_FULL_EMIT=true` | the flag **and** `BOT_API_RICH_EMIT=true` are on (wider HTML must always travel with `requires: ["html_full"]`) |
| `link_preview_default` | `BOT_API_LINK_PREVIEW_EMIT=true` | the flag **and** `BOT_API_RICH_EMIT=true` are on (the preview travels in the rich block) |

## A1. `parse_mode: "HTML"` accepts the supported Matrix subset (`html_full`)

With `html_full` on, HTML mode accepts **the supported Matrix subset**: the tags and attributes
listed below. They are drawn from the
[Matrix v1.19 suggested HTML subset](https://spec.matrix.org/v1.19/client-server-api/#mroommessage-msgtypes),
with only the attributes that section permits. Everything in the base Telegram subset keeps working
and produces the same `formatted_body`. With `html_full` on, the plain `body` differs in one way:
links keep their destination (`label (url)`, below).

| Tag | Attributes accepted | Notes |
|---|---|---|
| `h1`–`h6`, `p`, `div`, `br`, `hr`, `sup`, `sub` | none | `br`/`hr` may be written `<br>`, `<br/>` or `<br />` |
| `ul`, `li` | none | `li` only directly inside `ul`/`ol`; lists hold only `li` |
| `ol` | `start` (integer, at most 9 digits) | |
| `table`, `caption`, `thead`, `tbody`, `tr`, `th`, `td` | none | the table's structure is enforced; `tfoot` is not in the Matrix subset |
| `details`, `summary` | none | `summary` only directly inside `details` |
| `span` | `data-mx-color`, `data-mx-bg-color` (`#RRGGBB`), `data-mx-spoiler` (bare or a reason of at most 120 characters), `class="tg-spoiler"` (Telegram) | `class="tg-spoiler"` becomes `data-mx-spoiler` |
| `font` | `color`, `data-mx-color`, `data-mx-bg-color` (`#RRGGBB`) | deprecated since Matrix v1.10: always emitted as the equivalent `span` |
| `code` | `class="language-…"` (`[A-Za-z0-9_+#.-]{1,32}` after `language-`) | e.g. Telegram's `<pre><code class="language-python">` |
| `a` | `href` (`http:`, `https:`, `mailto:`; base rules), `target` (`_blank`, `_self`, `_parent`, `_top`) | `ftp:` and `magnet:` stay refused |

Deliberately omitted from the Matrix suggested subset:

- `img` and `mxc://` sources. An app never learns an `mxc://` URI, because the host uploads photo
  bytes, so there is no app-uploaded source to admit. Send images with `sendPhoto`.
- `data-mx-maths` on `span` or `div`.
- `ftp:` and `magnet:` link schemes. Links keep the base `http:`, `https:` and `mailto:`.

Also not accepted: inline `style`, any other attribute or tag, unquoted or duplicated attributes, nesting deeper than 100
levels, `blockquote expandable` and the `tg-emoji`/`tg-time` tags. Each is
`400 Bad Request: can't parse entities`, as in the base.

The plain-text `body` mirrors the structure: each heading, paragraph, `div`, `details`, `summary`,
`caption` and table row is on its own line; list items are `• ` or `N. ` lines (counting from
`start`), nested lists are indented two spaces per level, table cells are separated by ` | `,
`br` is a newline and `hr` is a `---` line. A link keeps its destination as `label (url)` (just
the URL when the label equals it or is empty). Whitespace between list and table elements is
dropped.

With `html_full` on, text and attribute values are entity-decoded **exactly once, in a single pass**,
as a native HTML parser does: `&amp;` separates query parameters as written, and `&#38;amp;` stays
the literal `&amp;`. The one decoded `href` is what is validated, emitted and used for preview
selection. A reference to a surrogate (`&#xD800;`) or past U+10FFFF is
`400 Bad Request: can't parse entities`. With `html_full` off, the base path keeps its existing
decoding and raw `href` validation, byte-identical to v1.1.

Because escaping and these projections can make output longer than its input, the final `body`
(4096 UTF-16 units for a message, 1024 for a caption) and `formatted_body` (16,384 UTF-16 units)
are checked before reserve, before rate charging and before media preparation. So is the
`formatted_body` after the host appends URL keyboard links (16,384 units, the same projection rich
composition enforces), including input that normalizes to base tags and composes no rich block.
Oversized output is `400 Bad Request: message is too long` (or `caption is too long`). An output
whose plain `body` is empty or only whitespace (e.g. a lone `<br>`) is
`400 Bad Request: message text is empty` (or `caption is empty`).

Whenever the formatted body uses anything outside the base Telegram subset, the rich block carries
`requires: ["html_full"]`. A rich block is always composed for such a message, and `html_full`
is never effective without `BOT_API_RICH_EMIT`. Under Reader Rule R3, a reader that does not support `html_full`
discards the rich block and falls back to its v1 rendering.

`Markdown` and `MarkdownV2` are unchanged and remain Telegram-exact.

## A2. Telegram default link previews (`link_preview_default`)

This supersedes, while the feature is on, the base rule that `link_preview` defaults to
`{ "mode": "off" }` for every bot message. It follows Telegram's
[`LinkPreviewOptions`](https://core.telegram.org/bots/api#linkpreviewoptions) semantics:

- With no `link_preview_options` (or options without `url`) and `disable_web_page_preview` not
  `true`, the Shell previews the **first eligible link of the message itself**: inline-link targets
  and bare `http(s)://` URLs in visible text, in reading order. Link labels and `code`/`pre`
  content are never scanned, and nothing else is.
- `link_preview_options.is_disabled: true` or `disable_web_page_preview: true` turns it off.
- An explicit `link_preview_options.url` wins. If that URL is ineligible the preview is off; it is
  never swapped for a text link.
- **Eligible** means HTTPS, no credentials, no credential-shaped query parameter, and an origin
  that is not one of the sending app's own registered web origins. Clients have no own-origin rule,
  so this Shell check is the only one. If the app's own origins cannot be verified, the preview is
  off. A default preview (no options, or valid options without `url`) is best effort: an origin
  lookup failure means no preview, and the send still succeeds. Only an explicit `url` keeps the
  base fail-loud lookup.
- A preview is optional: if adding it would push the message past the content bounds, the
  preview is dropped and the message sends without it.
- The decision is emitted as an explicit `link_preview: { "mode": "url", "url": … }` in the rich
  block. Clients render exactly what the payload says and fetch nothing themselves beyond Synapse's
  authenticated `preview_url`. The Shell never fetches the URL. A message that needs the rich block
  only for a default preview, and has no eligible link, keeps its exact non-rich shape.
- Layout hints travel in the new optional top-level rich key `link_preview_style`
  (`show_above_text`, `prefer_small_media`, `prefer_large_media`; only `true` values, only beside a
  `url` preview). As in Telegram, the media-size hints apply only when `url` was given explicitly,
  and a conflicting pair is dropped. Older 1.2 readers ignore the key (R4). The reference reader
  exposes a valid style as `linkPreviewStyle` and drops an invalid one without discarding the block.

Photo captions never get a link preview, as in Telegram.

## Conformance

Shell behaviour: `apps/shell/src/lib/bot-api/formatting.test.ts` and the
`html_full + link_preview_default` block of `apps/shell/src/lib/bot-api/rich.test.ts`. Protocol and
reader: the `html_full + link_preview_default protocol additions` block of
`packages/protocol/test/bot-api-rich.test.ts`. The base parse-mode vectors in
`packages/protocol/conformance/bot-api-v1.json` are asserted byte-identical with `html_full` both off
and on.
