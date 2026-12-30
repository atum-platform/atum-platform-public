# `atum.mobile-native-api/1.5`: app disconnect on iOS (text amendment to `/1.4`)

- **Row:** Standard Account and Settings sections in every integrated app — slice 1 (L1).
- **Base:** `atum.mobile-native-api/1.4` at `spec/mobile-native-api/v1.4`, pinned
  `997d4aed5a3507f0b9fc7ac65bf5493031c355b1d8308ceb8ca6bca2930adc20`. `/1` through `/1.4`
  remain unchanged.
- **Related contracts:** `atum.mobile-native-api/1.3` (pin
  `172b5643573b7e3d14c226427a9b95611c2f1b8750814d503e4114846fe1b067`), `atum.app-bots/1.1`,
  `atum.claims/2.1`, and `atum.canonical-room/1` (pin
  `664b6d4df6fbe9834e8a6b58d043806ffad8881aec0612b8c2112cfe234d751f`).
- **Status:** frozen when merged. A text amendment over `/1.4` plus slice 1 wire fixtures
  under `fixtures/wire/` (captured from the real Matrix domain route handlers against a
  disposable local database clone). This amendment adds no route, field, migration, server
  behaviour, AASA entry, deployment, or production state.

## iOS admission

The configured iOS native domain client (`ios_domain`, from `/1` §6) and combined client
(`ios_combined`) are admitted to the already-defined app disconnect operation under
`/api/matrix/v1`, alongside the consent-revocation operation already admitted in `/1.3`:

| Operation | Method & body | Contract / status |
|---|---|---|
| `POST /apps/{slug}/disconnect` | `POST`, `Content-Type: application/json`, body `{}` | **Newly admitted in `/1.5`.** Ends the authenticated owner's Atum connection to `{slug}` and returns `{state, proxyCleanup}`. |
| `DELETE /apps/{slug}/bot/consent` | `DELETE`, zero-byte body (`""`), no query string | **Already admitted in `/1.3`; retained unchanged.** Revokes the authenticated owner's chat disclosure consent and returns the updated `atum.app-bot-status/1` status. |

Admission uses the same exact MAS introspection, issuer/subject binding, configured-client
separation, no-cookie/no-`Origin`, `Cache-Control: no-store`, server-derived principal,
server-derived `ios` transport, middleware allow-list, and per-principal surface budget as
`/1` and `/1.3`.

## Request rules and refusals

- **Unauthorized clients (`401`):** tokens for the iOS Matrix client (`ios_matrix`), any
  browser client, any dynamically registered client, or tokens missing/empty `client_id`
  are refused `401` before principal resolution or handler execution.
- **Browser origin (`403`):** requests carrying an `Origin` header are refused `403` before
  introspection.
- **Unsupported HTTP methods (`405`):**
  - `/api/matrix/v1/apps/{slug}/disconnect` exports `POST` only; any other HTTP method
    (`GET`, `DELETE`, `PUT`, `PATCH`) is answered `405 Method Not Allowed` by the Next.js
    route dispatcher before entering `handleMatrixDomain`.
  - `/api/matrix/v1/apps/{slug}/bot/consent` exports `POST` and `DELETE` only; any other
    HTTP method (`GET`, `PUT`, `PATCH`) is answered `405 Method Not Allowed` by the Next.js
    route dispatcher before entering `handleMatrixDomain`.
  - Defense-in-depth inside the internal domain handler also refuses mismatched methods
    with `400` if a resource is invoked directly.
- **`POST /apps/{slug}/disconnect` (`400`):**
  - Body MUST be the empty JSON object `{}` with `Content-Type: application/json`. Any
    non-empty object (including fields naming an owner, principal, app, or link), non-object
    JSON, or missing/wrong `Content-Type` is refused `400` before
    `matrix_member_disconnect_app_account` executes.
- **`DELETE /apps/{slug}/bot/consent` (`400`):**
  - Body MUST be zero bytes (`""`) and the URL MUST carry no query string. Any non-empty
    body or any query string is refused `400` before `app_bot_consent_revoke` or
    `app_bot_status` executes.

## Response shapes and semantics

- **`POST /apps/{slug}/disconnect` (`200`, `Cache-Control: no-store`):**
  - Returns `{ "state": "unlinked" | "never_linked", "proxyCleanup": "complete" | "pending" | "unconfirmed" }`
    (with `proxyCleanup` populated by the Matrix domain handler's app-proxy drain).
  - Never exposes pairwise subjects, installation IDs, link epochs, or internal error
    reasons.
  - Unlinking starts asynchronous lifecycle delivery (`link.unlinked`) only when
    `state === "unlinked"`; a subsequent `GET /apps/{slug}/connection` reflects provider
    delivery receipt state (`cleanup: "pending" | "complete" | "unconfirmed"`).
  - For guest-enabled apps, disconnecting also revokes chat consent in the same database
    transaction (`0266_skinexa_guest_authority.sql`), leaving the app in
    `guest.state === "start_required"` until the person agrees again.
  - Disconnecting ends the Atum connection only: it does not sign the person out inside the
    app and does not delete the app account.
- **`DELETE /apps/{slug}/bot/consent` (`200`):**
  - Revokes consent and re-reads `atum.app-bot-status/1` with `consent.state === "revoked"`,
    `consent.locale === null`, and canonical `room_id` (or explicit `null`).
  - If the follow-up status read fails after revocation commits, the route answers `503`;
    clients treat non-200 or undecodable outcomes as unknown and re-read both projections.

## Wire fixtures

Exact raw HTTP response bytes (captured directly via `Response.arrayBuffer()`, without
re-serialization or added whitespace) for all 20 slice 1 cases are declared once in
`contract.json` (`pack_files` and `fixtures`) and captured separately for the desktop
domain client and the iOS domain client from the real Matrix domain route handlers in
`apps/shell/test/integration/app-registration.test.ts` via:

```bash
node scripts/run-app-registration-seam.mjs --write
```

Captures are generated once, committed, and pinned in `PINNED-SHA256`. Normal verify runs
never re-pin; they require all 20 declared fixture files, compare parsed live responses
against committed fixtures with only the explicit volatile fields normalized, validate
published bot descriptors against `@atum/protocol` `AppBotSchema` and canonical `room_id`,
and verify the frozen pack digest via `spec/_tools/contract_pack.mjs` and
`spec/_tools/contract_pack.py`.

See `fixtures/wire/README.md` for the exact fixture filenames, volatile-field list, and
capture status.
