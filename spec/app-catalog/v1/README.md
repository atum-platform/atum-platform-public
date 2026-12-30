# App catalog and native workspace v1

Status: S3 implementation contract, 2026-09-23; amended 2026-10-05 (descriptors gain
`verification`, the owner's verification tiers); amended 2026-10-20 (per-app read
failures no longer blank the whole catalog); amended 2026-10-21 (optional
`roster_state` and effective owner-scoped roster presentation); amended 2026-10-28
(signed app-bot `transport_mode`). Canonical schemas:
`packages/protocol/src/app-catalog.ts`, package `@atum/protocol@0.7.55`.
This adds no provider protocol, registration backend, chat adapter or authority.
Frozen `atum.remote-app-manifest/1`, `atum.app-launch/1`, `atum.claims/2` remain
unchanged. The new profiles are `atum.app-catalog/1` and `atum.app-workspace/1`.

## Ownership and native endpoints

All paths are under `/api/matrix/v1`. MAS dedicated native **domain** access token
only: existing exact client ID, `openid` scope, active/type/expiry/nbf/issuer
validation. Matrix SDK access tokens, ID tokens, browser origins and legacy
cookies cannot authorize these endpoints. The existing server boundary resolves
the product principal; no caller-provided actor, issuer or account is accepted.

- `GET /apps`: `{profile:"atum.app-catalog/1",apps:[descriptor]}`. At most 100
  eligible approved remote-runtime registrations; internal execution apps are
  not browser destinations. A genuine empty catalog is valid. A per-app
  registry/DB/link-state read failure omits only that app (one closed-vocabulary
  `[apps] catalog_omitted app=<slug> reason=lookup_failed` log line per app
  state), and the healthy apps are still served with the unchanged response
  shape. When every app is momentarily unreadable the response is unavailable
  (503), never a fabricated empty catalog. Ineligible,
  disabled, unapproved or digest-mismatched registrations are omitted.
- `GET /apps/{slug}/manifest`: `{profile:"atum.app-workspace/1",descriptor,
  manifest,web_origin,network_origins}`. The manifest is unchanged v1 and retains
  route IDs, labels, icon aliases, placements and session requirements. Its
  identity, version, verification, availability and link facts must agree with
  the descriptor. Approved origins and route paths stay in native main.
- `POST /apps/{slug}/launch`: strict JSON `{app_version_id,route_id}`. Native
  main supplies the version it just validated; never a renderer-supplied URL,
  origin, path, issuer or principal. Response is unchanged
  `{launch_url,expires_at}` from `atum.app-launch/1`, for main only. The renderer
  continues to send only app/route selection to main. Issuance uses the existing
  SQL/signer/redemption path; there is no automatic retry or launch on read.

Every response is `no-store`, `nosniff`, `no-referrer`. Errors retain the existing
`{error:"matrix_<status>"}` envelope, with a bounded
`details.launch_error` from `AppLaunchIssueErrorCodeSchema` for launch refusals.
400 malformed input; 401 wrong/missing credential; 403 denied/current-version
refusal; 429 existing rate budget exhausted; 503 gate/config/data unavailable.
Raw database errors and account/link identity material never escape. Consumers
must not fall back to old authentication after any refusal.
Rate-limit responses include `Retry-After` in seconds. A busy identity/app lock
is an unavailable read, not an empty catalog. Consumers must retain that
distinction and use bounded backoff rather than aggressively polling the shared
120/hour app-surface budget. Issuance has its existing additional budgets.

## Descriptor and reviewed registration

`app_id` is the stable platform UUID. `app` is its validated slug, used by the
existing native controller and partition path. `app_version_id` is the exact
approved version. Descriptors contain:

- `name`, nullable `subtitle`/`description`: locale maps (up to 16 locales, up
  to 1000 characters/value). Requested locale, then English; final name fallback
  is slug, optional text fallback empty. Existing bilingual v1 route labels are
  deliberately unchanged.
- `icon`: existing digest-bound HTTPS icon or null; UI falls back to an initial.
- `accent`: optional six-digit hex color, for avatar tint/ring only.
- `affiliation`: `first_party`, `partner` or null. Unknown future values render
  no affiliation label. Independent `verified` is platform-owned and stays for the
  manifest agreement check, but no longer draws a mark. Neither value grants
  authority.
- `verification`: `official`, `verified` or null (the default). It is the platform's
  tier for the app, `atum.apps.verification_tier` (migration 0012), with `unverified`
  as null; never registration bytes or anything a provider says about itself. The
  owner's rule of 2026-10-05 replaces "no verification tick/chip in roster rows":
  `official` (Atum's own apps, such as Moon and Andy) draws the filled mark,
  `verified` (later: verified third-party apps) the hollow mark, and null nothing.
  A verified partner never looks first-party. The mark is inline after the name,
  never a chip, never the accent colour, and never in message text or notifications.
  The same tiers mark accounts (`spec/official-accounts/v1`). An older producer omits
  the field and an older parser strips it; either way no mark is drawn.
- `roster_default` (false unless curated), `roster_order` (existing registry
  order). Sorting ties use UUID. Defaults are suggestions, not user preference,
  authorization, automatic connection or room creation.
- `roster_state`: optional, closed `available` or `coming_soon` (amendment
  2026-10-21). Absent is the legacy/available presentation; older producers omit
  it and older parsers strip it. `coming_soon` draws an inert row and grants no
  bot, room, launch route, scope, consent or link operation; `availability`
  remains the executable-availability authority and is `unavailable` for a
  presentation-only entry. A client's Matrix account-data hide/show and
  `m.favourite` pin always win over server defaults.
- nullable `bot`: when present, its additive `transport_mode` is the closed
  `legacy_turn|bot_api` authority read from `atum_private.bot_api_apps`, the
  same table and column used by the authenticated host catalog. The SQL
  producer always publishes it; a new parser defaults an absent older catalog
  to `legacy_turn`, and an older parser ignores it. Desktop and phone use the
  field to choose ordinary Matrix messaging before the first authenticated Bot
  API reply. It does not grant room membership, change message-format
  authentication, or recreate Start, consent, or Connect as a prerequisite.

### Effective owner-scoped presentation (amendment 2026-10-21)

`roster_default` and `roster_order` in the served answer are effective values
for the authenticated owner, resolved by the platform from an authenticated
fact: an explicit operator audience assignment (`internal`), else `public`.
There is no request parameter, query, header or renderer flag that selects an
audience. The server sends one boolean/order/state per entry, never a cohort or
policy rule. An explicit operator row is required for every override; a new app
or the public audience is never auto-enabled, and absent a row the reviewed
registration/base presentation is the fallback. Presentation-only entries
(VNeID, VssID, eTax Mobile, Thật Space) reuse stable platform IDs and owned
hashed icons, exist only while the resolved audience's policy says
`coming_soon`, and are not `atum.apps`/version/bot/eligibility rows, so manifest
and launch resolution refuses them. Migration 0271 owns storage and the
dry-run-by-default operator command; no client binary change is needed to
change a default, order or coming-soon state.
- `has_surface`, `supported_modes`, `availability`, `link`. Modes describe
  provider protocol support, **not** completed Matrix app-chat integration.
  Menu/pane availability does not require fake chat. Composer integration remains
  later addressed-app-chat work.

`link.state` is not launch readiness. Before presenting a session-required route
as ready, the native consumer reads `/apps/{slug}/connection` and checks
`connection.readiness`; `linked` with a pending provider receipt is still
pending. SQL independently rechecks readiness on issuance.

The existing strict operator-reviewed registration accepts an optional
`presentation` object containing name/subtitle/description/accent/affiliation/
roster_default, and nothing about verification: the tier is read from the
registry row beside it, so adding `verification` left every approved digest
unchanged. No parsing defaults are inserted, so absent fields leave every
existing approved digest unchanged. Any added/changed presentation is part of
the registration digest and needs reviewed version approval/repin before it can
appear. This is not a live provider-editable manifest. Existing bundled Moon/
Andy defaults are not silently activated or relabelled by this implementation.

Recognized profile decoders strip unknown optional presentation fields. Unknown
profile hides the app section with an unavailable notice, never a partial
interpretation of trust. Unknown icons use a generic labelled icon. App roster
preferences belong to Matrix account-data, not this API.

## Atomic launch and rollback

Migration 0138 adds service-only `matrix_issue_app_launch_code_for_version`.
Lock order is the existing principal -> identity -> app -> launch order. It
checks the expected version under the app row lock and invokes the canonical
principal issuer in the same transaction; a concurrent repin cannot silently
mint for a different version. Existing approval, eligibility, route, link,
provider-receipt, key, suspension, one-time use and signature rules still apply.
No frontend execute grants or new tables. Wire signatures remain unchanged.

`ATUM_MATRIX_DOMAIN_ENABLED` retains the global MAS boundary. The default-off
`ATUM_MATRIX_APP_WORKSPACE_ENABLED` gates catalog, manifest and launch. Launch
also requires existing `ATUM_APP_LAUNCH_ENABLED`; the retiring GoTrue cohort
environment variable does not identify Matrix principals. Existing database app
eligibility still applies, and legacy cohort-gated apps deny Matrix principals.
Rate budgets reuse the existing counters with a `matrix:<principal>` namespace.

Disable workspace/launch or enrollment gates to stop new grants while retaining
authenticated `connection` and `disconnect`. Those two link endpoints resolve
only the known app UUID, not an active-version prerequisite; they still require
the domain boundary and canonical owner check. Status returns public connection/
initiation state and slug, not a stale descriptor. Turning off the whole domain
necessarily removes native authentication too; it is not the rollback switch
for app enrollment. Provider cleanup may remain pending, never reported as done.
Native initiation status selects the unique live `issued`/`bound` attempt before
terminal history, so a wall-clock change cannot let an older cancelled attempt
hide an active consent. Terminal history ordering is informational; actual link
readiness still comes from the connection authority.
Keep the app's registration/UUID configured until withdrawal and cleanup are
complete. Roll back with DB status or feature gates, **not** by deleting the
registration; unknown app slugs cannot address cleanup endpoints.

This is a source/contract checkpoint. Real provider v2 claim adoption, native
listener/confirmation, SDK roster preferences and native pane assembly remain
dependent desktop/provider work. No production activation or installed result
is implied by API/unit/database tests.
