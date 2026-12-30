# `atum.bot-api/1.2` additive rich presentation contract

- **Status:** frozen additive amendment, 2026-12-08.
- **Protocol module:** `@atum/protocol/bot-api` (`packages/protocol/src/bot-api-rich.ts`).
- **Wire profile:** remains `atum.bot-api/1.1` (matching the 0350 app-origin amendment).
- **Database migrations required:** none.

## Contract

1. **Frozen v1 key + sibling rich block:** `io.atum.bot_api` (`io.atum.bot_api/1`) is never modified. All additive presentation data lives in sibling key `io.atum.bot_api.rich` (`version: "io.atum.bot_api.rich/1"`), preserving 100% compatibility with shipped iOS and Desktop clients.
2. **Authoritative lease hydration:** Shell validates bounds, declared session-required routes (via `atum.app_launch_declaration`), and registered web origins before `outbound_reserve`, storing a reserve-time presentation template (`BotApiRichTemplateSchema`). At claim/publish, Shell hydrates `bot_id` and Postgres-allocated `public_message_id` from the outbound lease into `io.atum.bot_api.rich`.
3. **Zero per-app hardcoding:** The rich block carries no app slug, app name, or app id. Clients derive app authority strictly from matching the verified Matrix sender to the signed catalog.
4. **Generic primitives:**
   - **Typed buttons:** `url` (HTTPS, no credentials), `route` (`atum_route: { route_id, start_param? }` + mandatory fallback `url` on registered web origin, launching `atum.app-launch/2` with client-appended `#atum_start_param=` after response validation), and `reply` (`atum_reply: { text? }`, enabled only in the exact 1:1 bot DM on the newest bot message).
   - **Lean generic cards (`cards[]`, 1–6):** `eyebrow?`, `title`, `subtitle?`, `fields?` (1–6 label/value pairs), `badge?` (`neutral | positive | warning | critical`), `footer?`, `action?`, `buttons?` (1–3), `layout?: "stack" | "carousel"`. Text cards only at launch; single visuals continue to use `sendPhoto`.
   - **Notifications & link previews:** `disable_notification: true` maps to `notify: "silent"` (device best-effort `.passive` / `silent: true`); optional `push_preview` (≤160 UTF-16 units, applied only when sender matches the room's expected catalog bot sender); `link_preview` defaults to `{ mode: "off" }` for all bot messages.
5. **Reader rules (R1–R7):** Valid v1 authorization first; `bot_id` + `public_message_id` must match v1; unknown `requires` discards the rich block; unknown top-level keys ignored; unknown element `kind`s degrade alone (`url` fallback if valid, else drop); malformed known shapes discard the rich block (never the v1 message); render clean `text_html` when present else plain `body`, never drawing the v1 `formatted_body` fallback tail.

## Conformance

Golden request, hydration, reader R1–R7, unknown-app, and leak vectors live in `packages/protocol/conformance/bot-api-rich-v1.json` and are verified by `packages/protocol/test/bot-api-rich.test.ts` and shared by iOS and Desktop parsers.
