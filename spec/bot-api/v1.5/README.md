# Bot API chat chips amendment: server-filled icons, one glyph vocabulary, chip `lang`

- **Status:** frozen text amendment, 2026-12-11.
- **Amends:** the chat-chips wire at spec level `atum.bot-api/1.3` (`@atum/protocol/bot-api`,
  `bot-api-chips.ts`), which has no earlier pack. **Pack version 1.5** is the next free Bot API
  document version after `spec/bot-api/v1.4`, which is unchanged.
- **Agreed with** Moon and Mobile, 2026-12-11.
- **Protocol module:** `@atum/protocol/bot-api` (`BotApiChipLangSchema`, `BotApiStoredChatChipSchema`,
  `reviewedChipLabelOrder`, `pickReviewedChipLabel`, `filterEffectiveChatChips`) and `app-glyphs.ts`
  (`APP_GLYPH_ALIASES`, `APP_GLYPH_APP_REVIEW_EXCLUDED`, `resolveAppGlyph`, `appGlyphIssue`,
  `chipFillGlyph`).
- **Database migration:** `0627_bot_api_chat_chips_lang_read`, additive. Chips stay Shell-composed
  JSON objects; 0627 only makes the stored `lang` an opt-in read, so a Shell rollback keeps reading
  (A3). The migration deploys before the Shell.
- **Negotiation:** none. `getCapabilities` is unchanged (`spec_level` stays `atum.bot-api/1.3`, no new
  feature name): every change below is an optional input key or a Shell projection. An app that
  sends `lang` or a reply `route_id` to a Shell older than this pack gets the base
  `400 Bad Request: invalid parameters`, so the Shell deploys first.

## A1. `icon` is optional and server-filled

`setChatChips` chips keep `icon` optional. When a chip omits it, the Shell fills it from the app's
**approved** registration (the same digest-verified surface that approves chat chips):

| Chip | Icon source |
|---|---|
| route (`atum_route.route_id`) | that route's declared icon |
| reply with the new optional top-level `route_id` (chip-id shaped, `^[A-Za-z0-9_:.~-]{1,64}$`) | the declared item it names |
| url | none |

The declared items, first declaration winning: `surface.panel_menu` and `surface.composer_actions`
routes by `id` (an `ios_route` variant inherits its parent's icon), then route `starter_chips` by
their target `route_id`, then `starter_chips` by their own `id`.

The declared name is projected through the glyph vocabulary (A2). A name that does not resolve, or
resolves to an App-Review-excluded glyph, fills nothing: the chip keeps exactly today's icon-less
shape. An explicit `icon` always wins. The reply `route_id` is **icon-only**: it never makes the chip
a route chip, is never validated as a launch target, and is never stored or echoed.

The icon is filled at write time, and only within the existing stored byte budget: an inherited
icon that would push the stored payload over it is left out (in chip order), so a payload sized to
the budget before 1.5 is never refused because of a filled icon. The stored row is bound to the approved app version, so the
idempotency digest hashes the input. The 1.5 keys join the digest only when they are present, so
every pre-1.5 payload keeps its digest.

## A2. One glyph vocabulary for every app-declared surface

Two vocabularies existed: chip, starter-chip and panel-page glyphs used the curated Phosphor set
(`spec/app-panel/v1/glyphs.json`, `APP_PANEL_GLYPHS`), while registration route icons used older
Tabler-style names (`hearts`, `book-2`, `clock-search`, `coin`, `message`, `report`). Desktop and
iOS each carried the same alias table to render the older names.

The one vocabulary is the curated Phosphor set plus that alias table, promoted here to a
**platform-level, versioned** table: `glyph-vocabulary.json`, version `atum.app-glyphs/1`. It is never
per app. Resolution: trim and lowercase; a curated name resolves to itself; otherwise an alias
resolves to its target; otherwise the name is unresolved, and clients render `app-window`.

`app_review_excluded` lists curated glyphs the iOS binary leaves out for App Review (`gift`; iOS
renders it as `app-window`).

**Declarations.** A newly introduced registration's panel, composer and starter-chip icons must
resolve and must not be excluded. The Shell checks this in CI over the bundled registrations
(`appRegistrationGlyphIssues`, `scripts/app-registration.mjs --check`). The check is **not** in the
runtime registration parser, so an already approved registration, including one supplied through
`ATUM_APP_REGISTRATIONS_JSON`, is never rejected. Adding a legacy name means a new version of
the alias table, never an app-specific branch.

## A3. Chip `lang` (input only)

Each chip kind accepts an optional `lang`: a lowercase BCP-47 primary language subtag
(`^[a-z]{2,3}$`, for example `vi` or `en`). It is stored with the chip and read back only by the Shell,
through the opt-in read `matrix_app_bot_chat_chips_read(..., p_include_langs => true)` (0627). The
legacy four-argument read strips `lang`, so a Shell rolled back to before this pack still decodes
every row with its closed schema.

On the client chips `GET`, a **route** chip that carries `lang` and has an operator-reviewed label
set shows a reviewed label, never app text, on every platform. The candidates are `chip_labels` for
its `id`, then the reviewed labels of its route, each in this order: the label in `lang`, else the
label in the request locale (`Accept-Language`), else the other reviewed label. On iOS the base
authorization still applies first: the route must be a reviewed non-commerce route, and the raw
`url` is omitted.

Without `lang`, behaviour is unchanged. Reply and url chips always keep the app's text.

## A4. Strict-decode compatibility (binding)

iOS 1.0.12–1.0.16 decode chips with **closed** key sets, and a chip with an unknown key is dropped.
The `atum.chat-chips/1` response therefore keeps exactly:

- envelope: `profile`, `revision`, `cleared`, `chips`;
- each chip: `instance_id`, `id`, `kind`, `label`, `tone`, `icon`, `expires_at`, `dismissible`, plus
  `text` (reply), `route_id`, `start_param` and `url` (route), or `url` (url).

`lang` and the reply `route_id` are input only and are never echoed. `filterEffectiveChatChips`
strips `lang`, and validates every projected reviewed label per chip against the chip `label` rule
(single line, at most 40 UTF-16 units; a registration route label may be up to 120): an invalid
label is skipped for the next reviewed candidate, and a route chip with no valid one is dropped
alone, never the strip. The Shell then re-validates every response against the closed
`AppBotChatChipsResponseSchema` as a backstop before sending it. Any new response field needs a new opt-in profile.
None is added here.

## Conformance

- Protocol: `packages/protocol/test/bot-api-chips-1.5.test.ts`. It checks that the glyph vocabulary
  equals `glyph-vocabulary.json`, that the base pin is correct, that the input schemas accept the new
  keys (a chip-id-shaped reply `route_id` such as `daily.box`), that the response key sets are
  closed, the label choice for `lang`, and the per-chip label validation.
- Shell: `apps/shell/src/lib/bot-api/chips-icons-lang.test.ts`. It covers icon projection and fill,
  digest stability, `setChatChips` over the wire, the `GET` label choice and the exact response key
  sets for desktop and iOS, the glyph check on bundled registrations, an overlong reviewed label
  dropping only its chip, the icon budget, and a 1.5 write read back through the pre-1.5 read path.
- Database: `supabase/tests/0627_bot_api_chat_chips_lang_read.test.sql` (legacy read never returns
  `lang`; the opt-in read does; grants are service-role only).
