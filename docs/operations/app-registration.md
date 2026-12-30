# Registering an app

Atum uses one reviewed declaration and the existing app/version, credential,
connection and group protocols. Moon and Andy follow the same runtime path as
another registered app. Registration remains an operator task; an app cannot
approve its own manifest or create a member's linked account.

## Declaration and approval

1. Add an entry to `apps/shell/src/lib/app-registrations.json`, using the app's
   stable `atum.apps.id` and slug. This contains presentation, optional intake,
   ordinary Turn profile, bounded platform-memory policy, connection entry URL,
   and optional web surface. Use existing protocol capabilities only. A chat-only
   app can set `surface: null`; a group-only app sets `ordinaryProfile: null`.
   A deployment may supply the complete reviewed list through
   `ATUM_APP_REGISTRATIONS_JSON`. Invalid JSON fails closed; it never falls back.
2. For a new external chat app, implement Bot API v1.1 as the default direct
   transport. Token issuance calls `atum.bot_api_app_register`; a newly created
   authority row starts in `bot_api`, while an existing row is never rewritten.
   `legacy_turn` is an explicit compatibility exception selected through the
   audited operator mode RPC. Existing Turn profiles remain available for that
   compatibility path and for private/shared groups. Keep models, app memory,
   business operations and billing in the app. Never advertise a capability
   before its conformance and audience-boundary tests pass. Native agents
   continue through the Hermes runner and their existing owned assistant identities.
3. Run the existing protocol conformance and adapter checks. Retain their real
   evidence and hash it for `app_versions.conformance_evidence_digest`. Compute
   the reviewed declaration digest using the shared validator:

   ```bash
   node --conditions=react-server --experimental-strip-types scripts/app-registration.mjs moon andy
   ```

   No argument prints all configured entries. This is read-only and prints no
   runtime credentials. `manifest_digest` is the SHA-256 of the validated
   declaration's canonical JSON. `config_digest` continues to identify the
   separately reviewed provider deployment/configuration; it is not a secret.
   Changing an existing entry follows [the promotion recipe](#changing-a-registration-promotion-recipe)
   below, including recording the digest in `app-registration-approvals.json`.
4. Provision a new `atum.app_versions` row with the stable app ID, unique
   version, runtime kind/base URL, protocol header version `0`, declaration
   digest and real conformance evidence. Approve and activate it through the
   existing privileged operator database path. Approved version bytes are
   immutable: changes require a new version, never editing the old digest.
   Set only the supported existing `apps.advisory_context_profile` and
   `apps.room_context_profile` values. Unapproved, failed, disabled, mismatched
   and unreadable authority cannot invoke the provider.
5. Provision directional credentials with the existing
   `app_service_credentials` scope/expiry/rotation controls and server-only
   `ATUM_APP_SERVICE_CREDENTIALS` inventory. Configure the existing lifecycle
   credential inventory when implementing account connections. Register exact
   claim return URIs for the new version; configure launch endpoints/network
   declarations only if the app needs them. Follow
   [the claims runbook](atum-claims-v1-platform.md) and
   [explicit connection operations](explicit-app-connections.md). Keep each
   project's secrets in its own secret boundary.
6. A Bot API chat must accept the first ordinary message without a platform
   Start, consent or Connect prerequisite. Synthetic `/start` is the app-owned
   first-contact signal. Provider login may be offered later inside chat, but it
   is not the transport gate. Existing linked installations, pairwise subjects
   and link epochs remain authority only for capabilities that actually require
   a linked provider account; registration does not replace or relink them.

### Bot API registration checklist

New external chat registrations require a Bot API token and HTTPS webhook,
durable acknowledgement before work, set-based update deduplication, stable
outbound idempotency keys, reserved-success handling, bounded `429` retry,
tokenless file-capability URLs, DM text/photo support, health checks and an
audited rollback to `legacy_turn`. Groups, callbacks and native keyboards are
not part of Bot API v1.1. Guest-first/no-consent is the default experience; a
regulated or paid provider may request login in chat only after a useful first
response. The signed `descriptor.bot.transport_mode` tells desktop and phone
which direct rooms use ordinary Matrix sending before the first Bot API reply.

`memoryContext: consented` restricts direct platform memory to the declared
categories and the owner's current grants. The category list itself grants
nothing. The bounded decision uses the existing ledger and is frozen on retry;
revocation fences publication. `not_supplied` sends no platform memory while
the app can retain its own authorized private context. Shared turns continue
using the existing shared-context contract and cannot inherit private memory.

The optional host intake uses its existing five canonical field names; apps
with other onboarding needs keep those steps in their own connection surface.
Do not add domain-specific host UI or a parallel enrollment protocol.

### Declared glyphs (one vocabulary, 2026-12-11)

Every glyph a registration declares (`surface.panel_menu[].icon`,
`surface.composer_actions[].icon`, `surface.starter_chips[].icon`) must resolve in
the one shared vocabulary: a curated Phosphor name from `APP_PANEL_GLYPHS`, or a
legacy name in the platform alias table `atum.app-glyphs/1`
(`packages/protocol/src/app-glyphs.ts`, `spec/bot-api/v1.5/glyph-vocabulary.json`).
It must also not be App-Review-excluded (`gift`). `scripts/app-registration.mjs --check` and
`apps/shell/src/lib/bot-api/chips-icons-lang.test.ts` enforce this on the bundled
file. The runtime parser does not, so an already approved registration is never
rejected. The same projection gives an icon-less Bot API chip its route's
icon (`spec/bot-api/v1.5`). Prefer curated names in new declarations. A new
legacy name is a reviewed new version of the alias table, never an app-specific
mapping.

## Changing a registration (promotion recipe)

The registration digest binds `apps/shell/src/lib/app-registrations.json` to the
database. The Shell serves an app only while the digest of its bundled entry equals
the `manifest_digest` of `atum.apps.active_version_id`. **Any change to an entry is a
promotion**: a new `app_versions` row, its declarations, a pin move, and a record in
the repo. If the bytes change without that, the app stops being served: `/apps` omits
it, turns fail before the provider is called, and `link/start` refuses it. Moon was
down exactly this way from the 2026-10-15 Shell deployment until 2026-10-17: PR #564
(merged 10-13) added a `history` block to its entry and no successor version existed.

What moves the digest: every field the schema accepts, including copy, `presentation`,
`rosterOrder`, intake, `surface` routes and origin, `connection.authorizeUrl`, `history`
and `specialist.avatarSrc` (the **path**, not the file's bytes). What does not: the bytes
of a file served from `public/specialists/` at an unchanged path, the verification tier
(`atum.apps.verification_tier`), and the platform bot's portrait
(`atum_private.app_bots.avatar_path` / `avatar_sha256`, database state outside the
registration). Replacing a PNG in place or updating the bot's portrait needs no
promotion. Pointing `specialist.avatarSrc` at a new file does.

A provider can declare `"intake_profile": "atum.app-intake-direct/1"` at the
top level of its registration. The declaration requires a connected remote app
with an exact HTTPS web origin and changes the approval digest. Promote it only
with working provider endpoints and compatible setup clients. An intake-only
declaration addition can be staged ahead of the pin when removing that field
reproduces the previous approved digest exactly. The previous version keeps
legacy behavior until the new digest is active. The authenticated catalog
and negotiated Matrix manifest then expose direct intake, and legacy endpoints
return a client-upgrade outcome before reading answers. See the
[native provider form contract](../../spec/app-intake-direct/v1/README.md) for
the provider credential, fixed paths, retry and room rules, and test vectors.

### iOS reviewed surface

On iOS anything that navigates must be operator-reviewed. Three optional
`surface` declarations carry that review; each changes the approval digest, so
adding one is a promotion like any other field. With none of them declared and
no client sending the opt-in header, every response is byte-identical to before.

- `ios_non_commerce_route_ids` lists the route ids iOS may show and open.
  Starter chips that open a route must name a listed id.
- `ios_route: { id, path }` on a `panel_menu` / `composer_actions` item declares
  the commerce-free "reader" variant iOS shows **in place of** that item. Label,
  icon and placement come from the item. The variant id must be listed in
  `ios_non_commerce_route_ids`, unique across every surface route id (parents and
  other variants), and declared identically when the item appears in both menu
  and composer. A parent that declares a variant cannot itself be listed. A
  starter chip may name a variant.
- `chip_labels: { <chip id>: { vi, en } }` (at most 32) gives a reviewed label per
  Bot API chip id. Each label obeys the chip label rules (single line, at most 40
  UTF-16 units) and refuses every Unicode control character (general category
  Cc: U+0000–U+001F and U+007F–U+009F), because the iOS decoder
  (`AppBotChatChips.swift` `singleLine`) refuses a whole chips response otherwise.

When `ios_non_commerce_route_ids` is declared, the reviewed set (listed parents
and listed variants) is also validated against what the iOS client does:

- **No commerce.** No reviewed route may be iOS commerce, by id or by any path
  segment. Classification is `isIosCommerceRoute` in
  `apps/shell/src/lib/app-registration.ts`, a mirror of the iOS client's
  `LinkPolicy.isCommerceRoute` (`IOS_COMMERCE_ROUTE_IDS`, compared lowercased
  with `_` read as `-`, so `top_up` and `TopUp` are commerce).
- **Reviewed and unreviewed paths are disjoint.** iOS holds in-app navigation by
  URL to reviewed route paths and their sub-paths, so a reviewed page must be
  told apart from an unreviewed one by its path alone. No reviewed path may equal,
  or be a segment-prefix of, the path of any unreviewed route (unlisted parents,
  including the parents of variants and commerce routes), nor the reverse:
  `/a` and `/a/b` collide, `/a` and `/ab` do not. Paths compare lowercased (as
  iOS does) and a trailing slash is insignificant. The root `/` collides with
  everything, so a reviewed `/` beside any unreviewed route is refused, and an
  unreviewed `/` beside any reviewed route is refused. Reviewed paths may nest
  with each other. A variant therefore lives on its own path, never on or under
  its parent's.
- **Reader flows live under their reviewed path.** A reviewed route that is
  navigation-only (no menu or composer placement) is not supported in this
  version; every page a reader reaches must be at or under a declared reviewed
  route's path.

The Matrix catalog (`GET /api/matrix/v1/apps`) gives every caller each app's
approved `web_origin` (the manifest's value, from `surface.web_origin`; absent
for an app without a surface), so iOS can hold an app's own-origin links at cold
start, before any manifest read. Clients that do not know the key ignore it
(the desktop overlay's `parseAppCatalog` reads known fields only).

The app's purchase route is not in the registration (the platform sets
`descriptor.bot.purchase_route_id`); declare it as an ordinary unlisted route so
the disjoint-path rule covers it.

What each reader receives:

- **Chips** (`GET …/bot/chips`, by trusted transport only, as before). Desktop is
  unchanged. On iOS `url` chips are dropped; a `route` chip survives only when its
  route is listed and has a reviewed route label, loses its fallback `url`, and
  shows the reviewed chip label for its id, else the reviewed route label. A
  variant's reviewed route label is its parent item's label.
- **Manifest and launch** (`GET …/manifest`, `POST …/launch`). An iOS build that
  sends `Atum-App-Route-Review: ios-non-commerce/1` (see the
  [negotiation note](../../spec/app-route-review/negotiation/README.md)) receives
  the listed routes after each item's variant replaces it, **plus hold-only
  routes**: the purchase route (`purchase_route_id`) and every iOS-commerce route,
  each unchanged, so a freshly started iOS app can still learn and hold their
  paths. iOS never draws or launches hold-only routes. Launch is an explicit
  allow-list of the listed ids (after substitution): any other route id,
  including a hold-only route or the parent of a variant, is refused as
  `route_unknown` before the launch budget is spent and before a code is minted.
  A variant launches only once the active launch endpoint lists it in its session
  route ids, which is set by the catalog version that declares it. Starter chips
  and app panel pages for that reader may name listed routes only. Every other
  caller keeps the legacy projection, in which variants do not appear and a
  starter chip naming a variant opens its parent.

Before an app's catalog version declares variants or chip labels, make sure the
routes iOS readers must open (for example the bot's `open_route_id`, often
`chat`) are listed: once iOS sends the header, an unlisted route is not
launchable, and an app panel naming an unlisted page is withheld from that
reader. A listed route that is also the purchase route stays launchable by the
Shell; the iOS client still holds it by its own `holdsAppRoute` rule.

### About and management declarations (`presentation.about`, `surface.manage`)

Two optional registration blocks power the standard **About**, **Account**, and
**Settings** sections in every integrated app's side panel without per-app
hardcoding (`spec/app-catalog/v1.2`, `spec/app-manage/v1`). Both have no parser
defaults and move `manifest_digest`, so adding or changing either requires a
standard successor promotion using the six-declaration recipe below (including
for an `about`-only promotion).

- **`presentation.about`**: optional strict object with at least one of
  `developer_name` (trimmed string, 1–120 UTF-16 units) and canonical public
  HTTPS URLs `website_url`, `privacy_url`, `terms_url`, `support_url`
  (`AppPublicUrlSchema`, frozen cross-language vectors in
  `spec/app-catalog/v1.2/fixtures/public-urls.json`). Projected as flat optional
  fields on catalog descriptors (`GET /api/matrix/v1/apps`) only, never inside
  the manifest's embedded descriptor. An invalid registration fails parse hard
  (`scripts/app-registration.mjs --check` / `appRegistrations()`); a runtime
  projection mismatch omits every About field for that app and logs
  `[apps] about_invalid app=<slug>`.
- **`surface.manage`**: optional strict object with at least one of
  `account_route_id` (the app's own account page) and `settings_route_id` (the
  app's preferences page). Both ids must name distinct `panel_menu` routes and
  neither may be an iOS commerce id (`isIosCommerceRoute`). Projected as the
  negotiated manifest sibling `app_manage` (`profile: "atum.app-manage/1"`)
  only when the caller sends `Atum-App-Manage-Profile: atum.app-manage/1`, and
  on iOS transport only when `Atum-App-Route-Review: ios-non-commerce/1` is
  also active (mapping through `ios_route` when declared). Every emitted role
  must be a menu-placed, non-open, `session: "required"` route.

**Adopter preconditions for `surface.manage`:**

- Include each management route id **and** its `ios_route` variant id (when
  declared) in the successor's launch `session_route_ids` for whichever launch
  registrar matches the outgoing version (`atum.register_app_launch_endpoint`
  for v1 `atum.app-launch/1`, or `atum.register_bot_panel_launch` for v2
  `atum.app-launch/2`).
- **Transport eligibility (lock-free fail-closed Rule 5)**: management roles
  require an explicit `atum.app_bot_catalog` transport row:
  - **`transport_mode = legacy_turn`**: eligible on `atum.app-launch/1` or
    `atum.app-launch/2`.
  - **`transport_mode = bot_api`**: eligible only when the active version
    carries `atum.app-launch/2` (registered via `atum.register_bot_panel_launch`
    with `approved_audience` and `embed_host`) **and** both the parent route id
    and any launchable `ios_route` variant are listed in `session_route_ids`
    (same rule on desktop and iOS).
  - **Apps without an explicit catalog transport** (non-bot apps,
    unbound/hidden bots, unknown transport, or lookup failure): fail closed with
    no management roles emitted on v1 or v2 (soft omission, logged payload-free
    as `app-manifest: app_manage role dropped`), because v2 signed-launch
    issuance (`0630`) requires a registered Bot API app.
- **iPhone visibility**: list the id iOS receives (the `ios_route` variant, or
  the parent route when no variant exists) in `ios_non_commerce_route_ids`;
  otherwise the role is omitted on iPhone.
- **Rehearsal before first adopter**: rehearse the promotion on a clone inside
  `BEGIN ... ROLLBACK` (using `docs/operations/moon-promote-reader-20261211.sql:205-241`
  as structural guide) and verify `approved_audience` on the versioned
  `atum.app_launch_endpoints` row, `atum.app_panel_declaration` continuity (same
  pages, order, and default), `atum.app_launch_declaration` continuity (profile,
  embed, and new `session_route_ids`; `atum.app_launch_declaration` does not
  return `approved_audience`), and — on a committed disposable clone when
  separate HTTP connections must see the successor — manifest emission of
  `app_manage` with `session: "required"`, signed launch issuance for each role
  route, consent withdrawal refusal (`0630`), and `route_unknown` refusal for
  unreviewed ids on iOS reviewed requests.

Recipe, in this order (automated by `pnpm app:promote`, which enforces every rule below):

### Promotion CLI (`pnpm app:promote`)

Use the generic promotion CLI (`scripts/app-promote.mjs`) backed by the slug-free
SQL readback (`scripts/sql/app-promote-readback.sql`) and promotion body
(`scripts/sql/app-promote-body.sql`):

```bash
# Export DATABASE_URL (and ATUM_CATALOG_AUTH_TOKEN for apply/rollback) in your shell
# environment rather than passing --db-url "$DATABASE_URL" in process argv.

# 1. Inspect bundled digest, approvals record, and read-only production census
pnpm app:promote status <slug>

# 2. Generate an immutable plan (optionally importing a strict --submission <dir> bundle
#    or a legacy --surface <file>) and update apps/shell/src/lib/app-registration-approvals.json
pnpm app:promote plan <slug> \
  [--submission <path/to/submission-dir> | --surface <path/to/surface.json>] \
  --tag <word> \
  [--launch v1|v2|absent] [--launch-state disabled|enabled] [--launch-routes a,b,c] \
  [--embed | --no-embed] [--panel <file> | --no-panel] \
  [--window-bot-state paused] \
  (--provider-unchanged | --provider-changed --config-sha <hex> --evidence-sha <hex>) \
  --evidence-record docs/operations/promotions/<name>.evidence.md \
  [--prior-unlink-max <n>] [--prior-unlink-forward <uuids>] [--prior-unlink-rollback <uuids>]

# 3. Rehearse target DB rollback proofs, plan-specific local PG17 sequence (in a fresh
#    rehearsal-owned ephemeral DB, never mutating the target or template DB), and prepared revert tree checks
pnpm app:promote rehearse docs/operations/promotions/<name>.plan.json --op promote

# 4. Deploy the merged Shell revision (deploy/builder/shell.sh emits shell-deploy-<dpl_id>.json
#    bound to the immutable deploy response, alias match, and runtime override),
#    switch the provider pin, then apply with builder deployment proof, confirmation token,
#    and authenticated catalog verification (origin-bound to the verified Shell domain)
pnpm app:promote apply docs/operations/promotions/<name>.plan.json \
  --confirm <slug>@<successor_digest12> \
  --shell-commit <40-hex-sha> \
  --shell-deployment <dpl_id> \
  --deployment-record <path/to/shell-deploy-<dpl_id>.json> \
  --catalog-url https://api.atumplatform.com/api/desktop/v1/apps \
  [--look <path/to/look/submission.json>]

# 5. Rollback (redeploy predecessor Shell FIRST, rehearse --op rollback, run SQL rollback,
#    restore provider pin, and prepare the Git revert restoring BOTH registrations & approvals)
pnpm app:promote rehearse docs/operations/promotions/<name>.plan.json --op rollback
pnpm app:promote rollback docs/operations/promotions/<name>.plan.json \
  --confirm <slug>@<outgoing_digest12> \
  --shell-commit <predecessor-40-hex-sha> \
  --shell-deployment <predecessor-dpl_id> \
  --deployment-record <path/to/shell-deploy-<predecessor-dpl_id>.json> \
  --catalog-url https://api.atumplatform.com/api/desktop/v1/apps
pnpm app:promote rollback docs/operations/promotions/<name>.plan.json \
  --confirm <slug>@<outgoing_digest12> \
  --shell-commit <predecessor-40-hex-sha> \
  --prepare-git-revert
```

What `pnpm app:promote` enforces automatically:

- **Immutable plan, digest equality, & bound SQL execution**: `plan` writes an immutable
  `docs/operations/promotions/<name>.plan.json` pinning `sql_body_sha256` and an `observed`
  read-only snapshot. Both the CLI and SQL body assert digest equality between top-level
  `successor.manifest_digest` and `expected.version.manifest_digest`. `rehearse`, `apply`, and
  `rollback` pass plan JSON and expected transition strictly as bound `psql` variables outside
  the `DO` body — never spliced — and pass database credentials only via libpq env + mode-0600
  temporary `PGPASSFILE` (never in process argv or unsanitized errors).
- **No defaulted provider evidence**: `--provider-unchanged` or
  `--provider-changed --config-sha <hex> --evidence-sha <hex>` plus `--evidence-record`
  are mandatory.
- **Strict `--submission <dir>` bundle import (Slice P1c)**: mutually exclusive with
  `--surface <file>`. Walks `<dir>` safely (refusing symlinks anywhere in the ancestor
  chain or inside `<dir>`, path traversal, portable case/NFC collisions, NUL/control
  characters, non-regular files, and unexpected or missing files) while reading every
  file once into a single verified byte snapshot. Parses `submission.json` and
  `conformance-report.json` strictly with the frozen `@atum-platform/app-protocol` schemas
  (`AppSubmissionSchema`, `AppConformanceReportSchema`), enforces layout-specific
  inventories (flat vs `MANIFEST.json`, reserved metadata filenames, exact layer-referenced
  look assets), recomputes every file listed in `conformance-report.json` (never skipping
  missing `atum/*` source files), validates content-sniffed SVG canonical bytes and raster
  metadata, and fail-closed hashes every local platform vector file on disk against
  `packages/app-protocol/vectors/manifest.json` for the pinned protocol version. Requires a
  complete clean-tree L2 report with only `pass` / `platform_side` checks (zero `fail` or
  `unavailable`), compares `declared_origin` against the operator-reviewed
  `surface.web_origin` without ever adopting it or any operator-only field, carries
  operator-reviewed launch `enabled`/`embed` only from a matching outgoing profile (refusing
  implicit first enablement without `--launch-state` and never silently granting
  `embed: true` without `--embed`), preserves explicit empty `session_route_ids` /
  `--launch-routes` for refusal rather than falling back to defaults, and enforces the
  conformance evidence boundary (`--evidence-record` must be an existing regular non-symlink
  file outside `<dir>` whose exact raw SHA-256 equals `--evidence-sha`, failing closed on
  malformed JSON and validating the full S2 `atum.app-conformance-evidence/1` attestation
  contract).
- **Legacy `--surface <file>` pre-parse adapter**: compares `web_origin` (if present)
  against the operator-reviewed `surface.web_origin` (refusing on mismatch), discards it,
  merges only allowed surface fields (`panel_menu`, `composer_actions`,
  `ios_non_commerce_route_ids`, `chat_chips`, `starter_chips`, `chip_labels`,
  `chip_label_instance_routes`, `manage`), and refuses every operator-only key.
- **Six-declaration validation, catalog-eligible manage rules & parity**: validates `app_panel`
  and `surface.manage` against both desktop and reviewed iOS projections using the shared Shell
  helpers (`apps/shell/src/lib/app-manifest-projection.ts`), matches Shell's `app_bot_catalog`
  eligibility (`matrix_user IS NOT NULL` and matching `app_bot_devices` generation) in both
  readback and SQL body, refuses `--no-panel` (`panel_loss`) on any app with a healthy or prior
  activated panel, keeps launch `absent`/`disabled`/`enabled` distinct, verifies v2
  `approved_audience === surface.web_origin`, and asserts raw-row parity for all six
  declarations before moving the pin.
- **Directional coverage (C1–C5) & drain (D1–D4) under `SELECT ... FOR UPDATE`**: checks
  active links and requeueable dead-lettered envelopes (`0058:815-835`) against
  direction-specific `current` and `prior_unlink_version_ids`, requires enabled lifecycle
  endpoints with usable credentials and matching `accepted_profiles`, and checks the exact
  four-case `0309` turn predicate (`state IN ('dispatching','answered') OR (state='reconciling' AND reconciliation_resolution IS NULL)`).
- **Lock-parity state machine (`P-1..P-3`, `R-1..R-3`), durable receipts & idempotent `--look`**:
  safe retries (`already_promoted`, `already_rolled_back`, `not_applied`), exact per-cycle
  transition tokens for lost-acknowledgement recovery (`recovered: true` even across reapply
  cycles), pre-mutation receipt validation with `O_CREAT | O_EXCL` lock + `fsync` + atomic
  rename, idempotent `--look` checking live catalog head digest before and after import, and
  closed refusal reasons (`third_pin`, `successor_unactivated`, `successor_history_missing`,
  `successor_divergent`, `outgoing_drift`, `context_drift`, `transition_changed`, `panel_loss`).
- **Complete rehearsal gate, builder-emitted Shell proof & postcommit catalog check**: `rehearse`
  verifies and binds in the receipt: (a) all 4 DB rollback proofs against the target DB, (b) the
  plan-specific local PG17 sequence (`P-1 -> P-2 -> R-1 -> R-2 -> P-3`) seeded from `plan.observed`,
  and (c) prepared rollback-tree checks (`app-registration.mjs --check` + approvals test). `apply`
  and `rollback` refuse any rehearsal receipt omitting (a), (b), or (c), require a builder-emitted
  `atum.shell-deploy-record/1` record with deployment-bound + project-bound override checks
  (via `scripts/ops/with-shell-prod-env.sh`, never falling back to bundled registrations), and
  verify live authenticated catalog service after commit (exiting non-zero if omitted or mismatched).

### Staged successor workflow (Slice P3, Guardrails G1–G10)

To eliminate the Shell deploy-to-SQL outage window while keeping the two-key trust boundary,
Slice P3 adds an explicit, git-reviewed staged bundle at
`apps/shell/src/lib/app-registrations.staged.json` (initialized to `[]` at rest).

```bash
# 1. Generate a staged promotion plan (`staged: true`): keeps apps/shell/src/lib/app-registrations.json
#    and the active approval untouched, writes the candidate to app-registrations.staged.json (without
#    private agentSources), and appends a distinct `state: "staged"` record in approvals.
pnpm app:promote plan <slug> --stage \
  [--submission <path/to/submission-dir> | --surface <path/to/surface.json>] \
  --tag <word> ...

# 2. Merge & deploy the Shell carrying BOTH active and staged entries.
#    No outage occurs because the DB still pins the active digest.

# 3. Rehearse and apply SQL cutover (`apply` proves BOTH active & staged entries exist in the
#    deployed Shell commit and that ATUM_APP_REGISTRATIONS_JSON is absent per G5).
pnpm app:promote rehearse docs/operations/promotions/<name>.plan.json --op promote
pnpm app:promote apply docs/operations/promotions/<name>.plan.json \
  --confirm <slug>@<successor_digest12> \
  --shell-commit <40-hex-sha> --shell-deployment <dpl_id> \
  --deployment-record <path/to/shell-deploy-<dpl_id>.json> \
  --catalog-url https://api.atumplatform.com/api/desktop/v1/apps \
  [--look <path/to/look/submission.json>]

# 4a. Zero-Shell-redeploy SQL rollback (while both active & staged remain deployed):
pnpm app:promote rehearse docs/operations/promotions/<name>.plan.json --op rollback
pnpm app:promote rollback docs/operations/promotions/<name>.plan.json \
  --confirm <slug>@<outgoing_digest12> \
  --shell-commit <40-hex-sha> --shell-deployment <dpl_id> \
  --deployment-record <path/to/shell-deploy-<dpl_id>.json> \
  --catalog-url https://api.atumplatform.com/api/desktop/v1/apps

# 4b. Explicit cleanup after the rollback window (G10):
#     - Both commands verify live DB pin evidence (`--db-url` or `--readback-json`) bound to `--plan`
#       and refuse to delete any Shell entry still selected by the database.
#     - If the promotion stays live: promote staged -> active (preserving private agentSources),
#       mark outgoing `superseded` and staged `active`, and remove from app-registrations.staged.json.
pnpm app:promote finalize <slug> \
  --plan docs/operations/promotions/<name>.plan.json \
  --db-url "$DATABASE_URL" \
  --rollback-window-closed "<soak/window note>" \
  --confirm-finalize <slug>@<successor_digest12>
#     - If abandoned or rolled back: remove staged entry from app-registrations.staged.json
#       (pass --mark-superseded when the staged version was activated in production then rolled back).
pnpm app:promote unstage <slug> \
  --plan docs/operations/promotions/<name>.plan.json \
  --db-url "$DATABASE_URL" \
  [--mark-superseded]
```

Enforced P3 guardrails:

- **G1 (Two-key boundary preserved)**: every staged entry is git-reviewed, CI-checked, and
  separately approved; `atum.apps.active_version_id` remains the sole runtime selector. Zero
  migrations, grants, or I1A-pinned edits.
- **G2 (Identity lock)**: every staged entry must carry the exact same `specialist.id` (slug) and
  `appId` as an active entry in `app-registrations.json`.
- **G3 (Cardinality & distinctness)**: at most one active entry and at most one staged entry per
  app, with distinct approval records (`state: "staged"`, own `appVersionId`, `digest`, `label`,
  `record`). Staged digest equal to active digest is refused.
- **G4 (Symmetric CI checks)**: `checkBundledRegistrations` and `scripts/app-registration.mjs --check`
  require active <-> `active` approval, staged <-> `staged` approval (both directions), digest12 in
  every label, and glyph validity for both active and staged entries.
- **G5 (Env override isolation)**: when `ATUM_APP_REGISTRATIONS_JSON` is set,
  `app-registrations.staged.json` is ignored completely (zero staged fallback). Staged deployed-Shell
  proof refuses any deployment carrying `ATUM_APP_REGISTRATIONS_JSON`.
- **G6 (No intake derivation from staged)**: the active entry's intake-only staging derivation keeps
  its single existing meaning on the active entry and is never applied to a staged entry.
- **G7 (Pin-selected reads everywhere)**: history (`app-history.ts`), authorize URLs (`app-match.ts`),
  connections (`app-connections.ts`), roster placeholders, chips, workspace, desktop apps route, and
  `scripts/look-pack.mjs` (`--apply` via `resolveAppRegistration`; dry-run `--staged` or
  `--manifest-digest`) all resolve from the DB-pin-selected entry.
- **G8 (Private `agentSources` excluded)**: `agentSources` are strictly refused in
  `app-registrations.staged.json` and preserved on the active entry during `finalize`.
- **G9 (I1A `specialists/config.ts` parity)**: every `specialist.*` field consumed by I1A-pinned
  `apps/shell/src/lib/specialists/config.ts` must be deeply identical between active and staged
  entries; changing them requires a separately reviewed lock change, not P3 staging.
- **G10 (Explicit cleanup & dual-entry proof)**: `plan --stage`, `unstage`, and `finalize` manage
  staged lifecycle cleanly; staged `apply`/`rollback` verify both active and staged entries in the
  deployed Shell commit while keeping provider directional coverage (§3.3) independent.

### First-activation workflow (`--first`, Slice P1b)

An app bundled in `app-registrations.json` with `"versions": []` in `app-registration-approvals.json`
and `atum.apps.active_version_id IS NULL` has no outgoing version, no prior digest, and no predecessor
pin to roll back to. Ordinary `plan <slug>` refuses a null pin and requires `--first`, which produces
a separate plan kind (`kind: "first"`) executed by its own dedicated, generic SQL body
(`scripts/sql/app-promote-first-body.sql`).

Every field of a `kind: "first"` plan is explicit — **zero defaults**, **zero copied app literals**,
and `--provider-unchanged` / `--stage` are strictly refused:

- `source_draft`: reviewed draft version ID and exact pre-activation draft invariants (`remote`,
  protocol `0`, `draft`, `untested`, no evidence, never approved/retired/activated).
- `expected`: all six initial declarations written out in full (`return_uris`, `lifecycle`, `launch`,
  `network_origins`, `action_capabilities`, `panel`, plus `manage` when declared).
- `grants` (operator-owned, required & never inherited): `verification_tier`, `launch_policy`,
  `eligibility` (`{ enabled, cohort_gated, reason }`), `roster` (`{ audience, default, state, order, note }`),
  `bot_state`, and `operator`.
- `evidence`: fresh 64-hex `config_digest`, `evidence_digest`, and committed `docs/...` `evidence_record`.
- `credentials`: exact expected set of live scoped credentials by `id`, `direction`, and `scopes`.
- `bot`: provisioned and `paused` bot with current device published and not retired, explicit
  `direct_profile`, `guest_enabled`, `groups_enabled`, `retrieval_enabled`, and `acceptance_principals`.
- `prior` & `restored`: explicit pre-activation snapshot and explicit post-`F-4` restored snapshot
  (`disabled`, pin `NULL`, `launch_policy = 'disabled'`, prior `verification_tier` and `roster`, bot
  `paused`, zero eligibility/cohort rows, disabled launch & lifecycle endpoints).

```bash
# 1. Generate the immutable kind="first" plan (supports --surface <file> or --submission <dir>)
#    and append the initial `state: "active"` record to app-registration-approvals.json:
pnpm app:promote plan <slug> --first \
  --first-config <path/to/first-config.json> \
  [--submission <path/to/submission-dir> | --surface <path/to/surface.json>] \
  [--tag first] \
  --db-url "$DATABASE_URL" \
  --out docs/operations/promotions/<slug>-first-<yyyymmdd>.plan.json

# 2. Rehearse: proves all 4 target-DB rollback proofs, seeds an ephemeral local PG17 database and
#    executes F-1 -> F-2 -> F-4 -> F-5 -> F-3 (verifying the restored snapshot row-by-row with
#    retained activated history and byte-identical F-3 reactivation), and verifies the revert tree
#    (restoring approvals to versions: [] passes app-registration.mjs --check & approvals vitest):
pnpm app:promote rehearse docs/operations/promotions/<slug>-first-<yyyymmdd>.plan.json \
  --op activate \
  --db-url "$DATABASE_URL"

# 3. Activate (F-1 first_activate; idempotent retry F-2 already_first_activated; reactivation F-3 first_reactivate):
pnpm app:promote activate docs/operations/promotions/<slug>-first-<yyyymmdd>.plan.json \
  --confirm <slug>@<successor_digest12> \
  --shell-commit <40-hex-sha> --shell-deployment <dpl_id> \
  --deployment-record <path/to/shell-deploy-<dpl_id>.json> \
  --catalog-url https://api.atumplatform.com/api/desktop/v1/apps \
  --db-url "$DATABASE_URL" \
  [--look <path/to/look/submission.json>]

# 4. Rollback (F-4 first_rollback; idempotent retry F-5 already_first_rolled_back):
#    Requires D1-D4 drained AND zero active links (`first_rollback_active_links`) AND zero
#    requeueable lifecycle envelopes (`first_rollback_requeueable_lifecycle`) under lock.
#    Clears active_version_id to NULL, disables app/endpoints/eligibility, pauses bot, restores
#    roster & prior tier, retains successor row/declarations/first_activated_at/trust events,
#    and verifies the app is omitted from the live catalog.
pnpm app:promote rehearse docs/operations/promotions/<slug>-first-<yyyymmdd>.plan.json --op rollback --db-url "$DATABASE_URL"
#    Verify the deployed successor before clearing the pin. There is no predecessor digest.
pnpm app:promote rollback docs/operations/promotions/<slug>-first-<yyyymmdd>.plan.json \
  --confirm <slug>@<successor_digest12> \
  --shell-commit <40-hex-sha> --shell-deployment <dpl_id> \
  --deployment-record <path/to/shell-deploy-<dpl_id>.json> \
  --catalog-url https://api.atumplatform.com/api/desktop/v1/apps \
  --db-url "$DATABASE_URL"
```

The first-activation readback requires explicit opt-in. Ordinary successor rehearsals retain their
original projection and fingerprint. A missing pin field, eligibility summary, cohort count, roster,
or other-app list cannot stand in for an empty snapshot. Supply explicit `true` or `false` values
for `--eligibility-enabled`, `--cohort-gated`, and `--roster-default`.

Retrying a committed rollback can recover the disable event even with an empty receipt file history.
The catalog probe rejects a matching slug or app ID regardless of availability. Run
`bash scripts/test-app-promote-native.sh` for the PG17 fingerprint, interruption, drain, rollback,
and reactivation checks. Rebuild any first-activation plan and rehearsal pinned to an earlier SQL body.

### Underlying six-declaration rules (enforced by the CLI)

1. **Edit the entry and compute its digest.**
   `node --conditions=react-server --experimental-strip-types scripts/app-registration.mjs <slug>`
   prints `manifest_digest` (`approved: false` until step 6 is done).
2. **Choose the successor.** A new lowercase v4 UUID for the version and a label that
   carries the first twelve hex characters of the digest, for example
   `moon-brand-v7+registration.<digest12>+declarations.<yyyymmdd>`. CI refuses a record
   whose label does not contain its digest.
3. **Write the promotion SQL** and keep it under `docs/operations/`, headed with when it
   ran. Use `moon-version-fix-20261010.sql` (or `moon-promote-reader-20261211.sql` for a
   v2 Bot-Panel launch) as the structural template, and include the app-panel replication
   below. The successor is a copy of the active version in every field except `version`
   and `manifest_digest` (`config_digest`, `conformance_evidence_digest` and the runtime
   fields carry over unless the provider also changed). Every version-scoped declaration
   is frozen once a version is first activated, so replicate **all six** before the pin
   moves, from the active version:
   - **Claim return URIs** (`atum.app_claim_return_uris`).
   - **Lifecycle endpoint** (`atum.app_lifecycle_endpoints`, inserted disabled and
     enabled after the pin moves).
   - **Launch endpoint** (`atum.app_launch_endpoints`, inserted disabled as required
     before activation by `guard_app_launch_endpoint`; its declaration digest binds the
     version id). **Preserve the outgoing version's `enabled` state** after the pin
     moves: enable the successor launch endpoint **only** if the outgoing launch
     endpoint was `enabled = true`, or if the promotion explicitly approves enabling it
     (never unconditionally re-enable a deliberately disabled launch endpoint):
     - **v1 (`atum.app-launch/1`, `0079`)**: re-register through
       `atum.register_app_launch_endpoint(p_app, p_version, p_path, p_routes, p_digest)`.
     - **v2 Bot-Panel launch (`atum.app-launch/2`, `0403`)**: re-register through
       `atum.register_bot_panel_launch(p_app, p_version, p_path, p_routes, p_audience, p_embed)`,
       which wraps `atum.register_app_launch_endpoint` and sets
       `launch_profile = 'atum.app-launch/2'`, `approved_audience`, and `embed_host`.
   - **Network origins** (`atum.register_app_version_network_origin`).
   - **Action capabilities** (`atum.app_version_action_capabilities`).
   - **App panel declaration** (`atum.app_panels`, `0415`) via
     `atum.register_app_panel(p_app, p_version, p_panel)`: immutable per version (an
     identical retry is a no-op; any different payload raises `app_panel_immutable`) and
     **must run before first activation** (`v.first_activated_at is not null` raises
     `app_panel_version_already_activated`, so an omitted row cannot be backfilled onto
     an activated version and requires another successor). Copy the active version's
     `atum.app_panels.panel` block whenever one exists (for example,
     `PERFORM atum.register_app_panel(p_app, p_new, p.panel) FROM atum.app_panels p WHERE p.app_id = p_app AND p.app_version_id = p_outgoing;`),
     unless intentionally updating the panel block for the successor. **Validate both
     copied and edited `app_panel` blocks** against the successor registration's emitted
     routes with `appPanelSchemaForRoutes` before registering and activating the
     successor (including `ios_non_commerce_route_ids` for iOS readers and verifying
     that `default_page` does not match `atum_private.app_bots.open_route`): if a
     promotion renames or removes a route, an unvalidated copied panel passes SQL
     registration yet is rejected by `appPanelSchemaForRoutes` in
     `apps/shell/src/lib/app-manifest.ts` and silently omitted from the manifest.
     Because `atum.app_panel_declaration` joins `atum.apps.active_version_id`, omitting
     this declaration likewise drops the negotiated `app_panel` from desktop and Matrix
     manifests.

   Leave the outgoing lifecycle endpoints enabled so in-flight envelopes still deliver.
   Prechecks must refuse a second run. Run the file wrapped in `BEGIN ... ROLLBACK`
   first, then for real.
4. **Move the app's own pin first.** Moon's `ATUM_APP_VERSION_ID` must equal the new
   version before the pin commits, with the previous ids in
   `ATUM_LIFECYCLE_PRIOR_APP_VERSION_IDS` (Moon accepts at most four), then redeploy
   Moon. Otherwise it rejects `claim.redeemed`, launches and history for the new version.
5. **Cut over with the smallest window.** The Shell and the pinned version change
   together; there is no overlap in which both digests are accepted. Build the Shell as
   usual (linux/amd64 prebuilt, see `shell-linux-amd64-prebuilt.md`), then run the
   committed SQL immediately after the deployment goes live. Between the two the app is
   unavailable and the logs show `[apps] catalog_omitted app=<slug> reason=fingerprint_mismatch`.
   The intake-only staging rule above permits shipping that one additive
   declaration ahead of the pin.
6. **Record it in the same PR.** In `apps/shell/src/lib/app-registration-approvals.json`
   set the old version to `"state": "superseded"` and append the new one with
   `appVersionId`, `digest`, `label`, `"state": "active"` and `record` set to the path
   of the SQL from step 3 (an existing file under `docs/`). An app that is bundled but
   never promoted keeps `"versions": []`. Confirm with
   `node --conditions=react-server --experimental-strip-types scripts/app-registration.mjs --check`
   and `pnpm --filter shell exec vitest run src/lib/__tests__/app-registration-approvals.test.ts`.
7. **Verify against production, read-only.** A file that starts with a statement (a
   leading `--` comment breaks the inline form), run with `supabase db query --linked -f`:

   ```sql
   select a.slug, a.active_version_id, v.version, v.manifest_digest, v.status, v.conformance_status
   from atum.apps a left join atum.app_versions v on v.id = a.active_version_id
   order by a.slug
   ```

   Every promoted app's `manifest_digest` must equal the `approved` digest the script
   prints for the commit being deployed. Do this **before** deploying any Shell build
   that touches `app-registrations.json`, and again after.

   Also check `atum.app_panels` continuity and active `launch_profile` before and after
   every successor promotion using
   `supabase db query --linked -f docs/operations/check-active-app-panels.sql`:

   ```sql
   SELECT
     atum.apps.slug,
     atum.apps.active_version_id,
     v.version AS active_version,
     v.first_activated_at AS active_first_activated_at,
     l.launch_profile,
     l.enabled AS launch_enabled,
     (p.app_version_id IS NOT NULL) AS active_has_panel,
     panels.prior_activated_panel_count,
     panels.staged_unactivated_panel_count,
     panels.later_activated_panel_count,
     CASE
       WHEN p.app_version_id IS NOT NULL THEN 'ok'
       WHEN panels.prior_activated_panel_count > 0 THEN 'MISSING_APP_PANEL'
       WHEN panels.later_activated_panel_count > 0 THEN 'rolled_back_to_panelless_version'
       WHEN panels.staged_unactivated_panel_count > 0 THEN 'staged_only'
       ELSE 'none'
     END AS panel_status
   FROM atum.apps
   LEFT JOIN atum.app_versions v
     ON v.id = atum.apps.active_version_id AND v.app_id = atum.apps.id
   LEFT JOIN atum.app_launch_endpoints l
     ON l.app_id = atum.apps.id AND l.app_version_id = atum.apps.active_version_id
   LEFT JOIN atum.app_panels p
     ON p.app_id = atum.apps.id AND p.app_version_id = atum.apps.active_version_id
   LEFT JOIN LATERAL (
     SELECT
       count(*) FILTER (
         WHERE pv.first_activated_at IS NOT NULL
           AND v.first_activated_at IS NOT NULL
           AND pv.first_activated_at < v.first_activated_at
       )::integer AS prior_activated_panel_count,
       count(*) FILTER (WHERE pv.first_activated_at IS NULL)::integer AS staged_unactivated_panel_count,
       count(*) FILTER (
         WHERE pv.first_activated_at IS NOT NULL
           AND v.first_activated_at IS NOT NULL
           AND pv.first_activated_at > v.first_activated_at
       )::integer AS later_activated_panel_count
     FROM atum.app_panels pp
     JOIN atum.app_versions pv
       ON pv.id = pp.app_version_id AND pv.app_id = pp.app_id
     WHERE pp.app_id = atum.apps.id
       AND pp.app_version_id IS DISTINCT FROM atum.apps.active_version_id
   ) panels ON true
   WHERE atum.apps.active_version_id IS NOT NULL
   ORDER BY (p.app_version_id IS NULL AND panels.prior_activated_panel_count > 0) DESC, atum.apps.slug;
   ```

   Only a panel-bearing version activated strictly earlier than the active version
   (`pv.first_activated_at IS NOT NULL` and `pv.first_activated_at < v.first_activated_at`)
   flags `panel_status = 'MISSING_APP_PANEL'`; a never-activated staged successor panel
   reports `staged_only` and a rollback to an older panel-less predecessor reports
   `rolled_back_to_panelless_version`. Before prescribing a successor promotion, compare
   `active_version_id` and `panel_status` against the recorded outgoing pin in
   `apps/shell/src/lib/app-registration-approvals.json`—never prescribe a new promotion
   during an intentional rollback to a panel-less predecessor. When a forward promotion
   genuinely reports `MISSING_APP_PANEL`, recovering requires promoting a new successor
   version with `atum.register_app_panel` called before activation. Note that this SQL
   verifies `atum.app_panels` row presence only and does not replace validating both
   copied and edited panel blocks against the successor's routes with
   `appPanelSchemaForRoutes`.

Rollback is the same pair in reverse: re-pin the previous version in SQL and deploy the
Shell commit whose registration hashes to it, and flip the two `state` fields back in the
manifest. Approved versions are never edited or deleted.

### What CI enforces, and what it cannot see

`apps/shell/src/lib/__tests__/app-registration-approvals.test.ts` runs in the Shell's
normal `vitest` suite (`pnpm test`). It computes each bundled entry's digest and requires
it to equal the one version marked `active` for that app in
`app-registration-approvals.json`, or the app to be listed with no versions. It also
requires every listed record to be an existing file, one active version per app, and each
label to carry its digest. The manifest is a record for review and CI; the Shell never
reads it at run time and the database remains the only authority. CI cannot see
production, so step 7 is the other half: the manifest says what was promoted, and the
`SELECT` says what is pinned. A deployment that supplies its registrations through
`ATUM_APP_REGISTRATIONS_JSON` bypasses the bundled file and this check; run the script
with that variable set to check what it actually serves.

### The `catalog_omitted` log line

Whenever the Shell refuses a registered app it prints one structural line, once per app and
reason change rather than once per request: a steady condition (an app that was never
promoted, an outage) prints once and stays quiet until a different reason is printed for
that app. The line carries no user data, version id or digest:

`[apps] catalog_omitted app=<slug> reason=<reason>`

| Reason | Meaning |
| --- | --- |
| `fingerprint_mismatch` | The bundled entry no longer hashes to the active version's `manifest_digest`. Promote the successor (this page) or redeploy the matching Shell. |
| `no_active_version` | The app has no `active_version_id` (never promoted, as Ben and Taylor today). |
| `app_missing`, `app_id_mismatch`, `app_inactive` | The `atum.apps` row is absent, has another id, or is not `active`. |
| `version_missing`, `version_mismatch`, `runtime_kind_invalid`, `version_not_approved`, `conformance_not_passed` | The pinned `app_versions` row is absent, belongs elsewhere, has an unknown runtime, or is not approved and conformance-passed. |
| `lookup_failed` | A database read failed. Nothing about the registration was judged. |
| `connection_unavailable` | The member's connection state for the app is unavailable (`/apps`, manifest). |
| `bot_row_invalid` | The member's `app_bot_catalog` row for the app does not decode. The catalog omits that app only; every other app is still served (`/apps`). |
| `pinned_version_changed`, `runtime_mismatch`, `runtime_unusable` | Runtime resolution for a turn found a repin, a runtime row that disagrees with the registration, or an unusable runtime (missing credential, disallowed URL). |
| `turn_config_mismatch` | The resolved config disagrees with the frozen bot turn (app, version or profile). |
| `registry_mode_invalid`, `registry_trust_config_invalid` | `ATUM_APP_REGISTRY_MODE` is not `off`, `shadow` or `enforce`, or the mode needs `ATUM_APP_REGISTRY_TRUST` and it is absent or invalid. A configuration error: every app is unavailable (503) until it is fixed, and `app=unknown`. |
| `registry_document_invalid` | `enforce`: the stored registration document is missing where an approval needs it, does not hash to the pinned `manifest_digest`, fails the schema, or names another app. |
| `registry_approval_missing` | `enforce`: the pinned version has never had an approval and is not on the legacy allowlist. |
| `registry_approval_withdrawn`, `registry_approval_revoked` | `enforce`: the current approval was withdrawn in the database, or its signed `approval_id` is on the trust configuration's deny list. |
| `registry_key_unknown`, `registry_signature_invalid`, `registry_statement_mismatch` | `enforce`: the current approval names a key the Shell does not trust, does not verify, or does not match the stored row, this deployment's environment and project, or the live tuple (a declaration or runtime field changed after approval). |
| `declaration_mismatch` | `enforce`: a launch, network or panel projection in the snapshot is not the declaration that was verified. Answered as unavailable (503), not as a denial. |

`app=unknown` appears when the failure happened before the slug was resolved, for example
an unparsable `ATUM_APP_REGISTRATIONS_JSON`. An internal-runtime app (Troly) is left out
of the Matrix `/apps` catalog by design and is not logged.

## Lifecycle delivery receipt

This is the response an app's lifecycle endpoint must return. The SDK starter and its
conformance check must implement this contract in C3. Line numbers refer to
`apps/shell/src/lib/lifecycle-delivery.ts` at `f9831ef2f`.

```json
{ "event_id": "<uuid>", "outcome": "applied" }
```

`outcome` is `"applied"` or `"replayed"`.

**The request the app receives** (`lifecycle-delivery.ts:100-124,228-241`) is one `POST` to the
version's `delivery_url`, with `authorization: Bearer <lifecycle credential>`,
`content-type: application/json`, `atum-protocol-version`, and `idempotency-key` set to the
envelope's `event_id`. The body is the signed lifecycle envelope. The Shell waits 8 seconds
and does not follow redirects.

**What the Shell requires of the response**, in the order it checks:

| Rule | Enforced at | If it fails |
| --- | --- | --- |
| The status is 2xx | `lifecycle-delivery.ts:245-249` | `receiver_unavailable` for 5xx, retried after 30 s; `receiver_rejected` for anything else, retried after 300 s |
| The body is at most 16,384 bytes, by `content-length` and by the bytes actually read, and is valid UTF-8 | `lifecycle-delivery.ts:148-172`, called at `:254` | `invalid_receipt` |
| The body parses as JSON and is an object, not an array or a scalar | `lifecycle-delivery.ts:255` with `record()` at `:47-51` | `invalid_receipt` |
| The object has exactly the two keys `event_id` and `outcome`. One more key, or one fewer, fails | `lifecycle-delivery.ts:259-260` | `invalid_receipt` |
| `event_id` is the string in the delivered envelope's `event_id` | `lifecycle-delivery.ts:261` | `invalid_receipt` |
| `outcome` is exactly `"applied"` or `"replayed"` | `lifecycle-delivery.ts:262` | `invalid_receipt` |

`invalid_receipt` is settled at `lifecycle-delivery.ts:257` and `:263`: the delivery is
retried after 300 seconds and the attempt is counted, so an endpoint that keeps answering
with the wrong shape ends as a dead letter. Key order and whitespace in the body do not
matter; the keys are sorted before they are compared.

**What the two outcomes mean.** `applied`: the app applied this event now. `replayed`: the
app had already applied the event with this `event_id` and changed nothing. The Shell
settles both as delivered (`lifecycle-delivery.ts:266-278`) and stores the HTTP status, the
receipt's `event_id` and the SHA-256 of the decoded response text through
`atum.settle_app_lifecycle_delivery` (`0055`). It returns the outcome to its caller. A
delivery can repeat, for example when the app's answer is lost, so an app should answer an
duplicate with `replayed` and the same `event_id`. The Shell accepts either outcome on any
attempt. An invalid receipt counts against the delivery's attempts.

A `200` with any other body is a failed delivery. The app should return the receipt only
after it has checked the envelope and has durably applied or recognized the event, because
the Shell stops delivering once it accepts one.

Covered by `apps/shell/src/lib/actions/lifecycle-delivery.test.ts`.

## Registry approval contract (frozen; enforced only when the mode says so)

The database-backed app registry replaces the bundled registration files with rows the
Shell verifies. Its contract is frozen in code, so the signer and the verifier share one
implementation. **With `ATUM_APP_REGISTRY_MODE` unset or `off`, the default, nothing reads
it at run time:** `resolveAppRegistration` and every route behave exactly as before. The
resolver that applies it in `shadow` and `enforce` is described under
[Registry resolver and cutover modes](#registry-resolver-and-cutover-modes-wave-b--b2).
This section describes the contract; the promotion recipes above still apply.

| File | Holds |
| --- | --- |
| `apps/shell/src/lib/app-registry-statement.ts` | The statement schema, signing input, encoding checks, verifier, declarations digest, trust configuration schema and legacy allowlist schema |
| `apps/shell/src/lib/app-registry-admission.ts` | Guardrails G8 and G9 and the glyph check, moved unchanged out of `app-registration.ts`, which re-exports them |
| `apps/shell/src/lib/__fixtures__/app-registry-statement/vectors.json` | 37 statement vectors, 4 declarations vectors, a trust configuration and legacy allowlist decisions |

### The approval statement

Profile `atum.app-registration-approval/1`. An approval is an Ed25519 signature over one
statement. The statement is canonical JSON (`canonicalJson` from `@atum/protocol`: NFC,
sorted keys, no whitespace, safe integers) of a strict object. All twenty-one keys are
required and an unknown key fails.

| Key | Rule |
| --- | --- |
| `profile` | `atum.app-registration-approval/1` |
| `environment` | `atum-prod` or `atum-nonprod`; equals the Shell's trust configuration |
| `project` | `^[a-z0-9][a-z0-9-]{2,62}$`; equals the Shell's trust configuration |
| `approval_id` | UUID chosen by the signer; the approval row's primary key |
| `generation` | Integer from 1 |
| `supersedes` | `approval_id` of the previous generation for the same version, or `null` |
| `key_id` | `^[A-Za-z0-9._-]{1,64}$`; names a key in the trust configuration |
| `signer` | `^[a-z0-9][a-z0-9._@-]{2,127}$` |
| `origin` | `legacy_backfill`, `operator` or `submission` |
| `slug`, `app_id`, `app_version_id` | The app's slug and the two row ids |
| `manifest_digest` | 64 hex; the version row and the SHA-256 of the stored document |
| `runtime_kind`, `runtime_base_url` | `remote` with a URL, or `internal` with `null`. Any other pairing fails |
| `protocol_version` | Integer from 0 through 32,767 (`0025_app_trust_runtime.sql:13`) |
| `config_digest`, `evidence_digest` | 64 hex; the version row's `config_digest` and `conformance_evidence_digest` |
| `declarations_digest` | 64 hex; see below |
| `review_digest` | 64 hex, and `null` exactly when `origin` is `legacy_backfill` |
| `issued_at` | `YYYY-MM-DDTHH:MM:SSZ`, a real instant |

UUIDs are the lower-case text PostgreSQL prints, because statement fields are compared with
rows as text. Remote base URLs follow `0025_app_trust_runtime.sql:38-52`. Verification
compares the original spelling. The ten fields from `slug` through `declarations_digest`
in this table form the **tuple**. A statement binds it, the legacy allowlist lists
it, and the resolver builds it from the live rows.

**Signing input.** The 33 ASCII bytes of `atum.app-registration-approval.v1`, one `0x00`
byte, then the statement's UTF-8 bytes. Pure Ed25519, no prehash. The signer signs the
exact text it stores and never reserializes it.

**Encoding rules**, checked by `verifyAppRegistrationApproval` on every verification:

1. The statement is at most 4,096 bytes, is well-formed UTF-8 with no byte-order mark, and
   `canonicalJson(JSON.parse(statement))` equals it byte for byte. That one comparison
   refuses whitespace, unsorted or duplicate keys, non-NFC text, needless escapes and
   numbers that are not safe integers in shortest form.
2. The parsed object passes the strict schema.
3. The public key is 43 unpadded base64url characters that decode to exactly 32 bytes and
   re-encode to the same text. The signature is 86 characters, 64 bytes, same rule.
4. `crypto.verify(null, input, key, signature)`, with the key imported as the JWK
   `{ kty: "OKP", crv: "Ed25519", x }`.

**Order and reasons.** `verifyAppRegistrationApproval` requires a stored row. Only the
promotion tool uses `verifyAppRegistrationSidecar` before a row exists. After the four
encoding rules, the stored verifier checks row equality (the `approval_id`, `app_id`, `app_version_id`,
`generation`, `supersedes`, `manifest_digest`, `key_id` and `signer` columns equal the
signed values, and `statement_sha256` is the digest of the statement text); the deny list;
the environment and project; the ten tuple fields against the live tuple. It returns a
closed `reason` and a `detail` naming the rule.

| `reason` | `detail` |
| --- | --- |
| `registry_signature_invalid` | `statement_too_large`, `statement_not_utf8`, `statement_bom`, `statement_not_json`, `statement_not_canonical`, `statement_schema`, `public_key_encoding`, `signature_encoding`, `signature_mismatch` |
| `registry_key_unknown` | `key_unknown` |
| `registry_statement_mismatch` | `row_missing`, `row_mismatch:<column>`, `environment_mismatch`, `project_mismatch`, `tuple_mismatch:<key>` |
| `registry_approval_revoked` | `approval_revoked` |

Withdrawal is database state and is the resolver's check, not this function's.

### `declarations_digest`

`appVersionDeclarationsDigest` is the SHA-256 of the canonical JSON of:

```json
{ "profile": "atum.app-version-declarations/1", "app_version_id": "…",
  "return_uris": [], "lifecycle": null, "launch": null,
  "network_origins": [], "action_capabilities": [], "panel": null }
```

It covers a version's six declarations as immutable binding fields only. Enablement flags
and timestamps are excluded, because activation and rollback change them; passing one is an
error.

- `return_uris`, `network_origins` (with each entry's `kinds`), `action_capabilities` and
  `lifecycle.accepted_profiles` are sets. They are sorted by UTF-16 code unit, so row order
  never changes the digest, and a repeated member is an error. No rows is `[]`.
- `lifecycle`, `launch` and `panel` are single declarations and are `null` when the version
  has none. `null` and an empty object are different digests.
- `launch.session_route_ids` and arrays inside `panel` keep their declared order.
  Canonical JSON sorts object keys.
- `lifecycle` is `issuer`, `audience`, `delivery_url`, `credential_id`, `accepted_profiles`.
  `launch` is `profile`, `path`, `session_route_ids`, `audience`, `embed`. A v1 launch has a
  `null` audience and is digested with `embed: false`, whether the caller passes `false`
  (the stored column) or `null` (the plan's spelling). An action capability is
  `action_kind`, `action_domain`, `executor_kind` and `policy_expires_at` in the promotion
  bodies' form, `YYYY-MM-DDTHH:MM:SS.ffffffZ`.

The function throws on a malformed binding projection. A caller treats that as
"cannot verify", never as an empty set. Promotion still validates the declarations
themselves. The full digest vector uses synthetic panel content and network kinds to
exercise ordering. Only `connect` is currently admitted by `RemoteAppNetworkOriginSchema`.

### Trust configuration and the deny list

`ATUM_APP_REGISTRY_TRUST` will hold the public keys the Shell verifies against:

```json
{"profile":"atum.app-registry-trust/1","environment":"atum-prod","project":"<project id>",
 "keys":[{"key_id":"reg-2026-12-a","public_key":"<43 chars>","state":"signing"}],
 "revoked_approvals":[]}
```

At most 8 keys, with unique ids and unique keys; `state` is `signing` or `verify_only`, and
both verify. `revoked_approvals` holds at most 256 approval ids and can only refuse: an
approval whose **signed** `approval_id` is listed never verifies, whatever the database
says. The list is matched against the id inside the statement, and a stored row must carry
that same id, so relabelling a row does not step around it. There is no allow list; any
other key makes the value invalid. An absent or invalid value is the single reason
`registry_trust_config_invalid`, never an empty configuration. The **trust generation** is
the SHA-256 of the value's exact text.

### Legacy allowlist

`AppRegistryLegacyAllowlistSchema` describes the reviewed tuples for versions promoted
before approvals existed:

```json
{"profile":"atum.app-registry-legacy/1","not_after":"2027-03-01T00:00:00Z",
 "tuples":{"<project id>":[{"slug":"…","app_id":"…","app_version_id":"…","manifest_digest":"…",
   "runtime_kind":"remote","runtime_base_url":"https://…","protocol_version":0,
   "config_digest":"…","declarations_digest":"…","evidence_digest":"…"}]}}
```

Every tuple is complete: all ten keys, `evidence_digest` included. `legacyAllowlistDecision`
answers `listed` only when the complete live tuple equals a listed one for the project and
the time is strictly before `not_after`. A malformed list gives `not_listed`. The resolver
may use this only when the version has never had an approval. Even a withdrawn approval
rules out that fallback. The file is `apps/shell/src/lib/app-registry-legacy-tuples.json`.
It ships with no tuples. `app-promote legacy-tuples` (B5, below) emits them from a live
database for review; until a reviewed file is committed, `enforce` serves only versions
that carry an approval.

### Vectors

`vectors.json` is the cross-language reference for the signer, the SQL seam and the Shell.
Each case carries the exact statement text, the signature, the stored row or `null`, the
live tuple and the expected outcome. Signatures use the two public RFC 8032 §7.1 test keys,
which protect nothing, and each case says which key, which domain prefix and which text was
signed, so any implementation can reproduce them. Refused cases outside the signature rules
carry a signature that is valid over their exact bytes, so each isolates one rule.

```bash
pnpm --filter shell exec vitest run src/lib/__tests__/app-registry-statement.test.ts src/lib/__tests__/app-registry-admission.test.ts
```

### Registry schema and authority functions (Wave B · B1, migration `0651`)

`supabase/migrations/0651_app_registry_authority.sql` adds the database side of the registry.
B3 already calls `look_assets_exist` for content-addressed icons. The registry resolver
(B2) and promotion tool (B5) are separate slices. Rollback is
`supabase/rollbacks/0651_app_registry_authority.down.sql`, which locks all eight tables
before checking that each is empty, and refuses if any holds a row.

**Tables** (all in `atum_private`, row security on, no policy, every privilege revoked from
`public`, `anon`, `authenticated`, `service_role` and the authority role):

| Table | Holds | Insert-only |
|---|---|---|
| `app_registration_documents` | Public projection text, keyed by its SHA-256 | yes |
| `app_registration_approvals` | One row per signed approval generation | yes |
| `app_registration_approval_withdrawals` | At most one withdrawal per approval | yes |
| `app_attestation_evidence` | Evidence record text, keyed by its SHA-256 | yes |
| `app_promotion_records` | Plans, rehearsals, receipts, stops, opens, look pointers | yes |
| `app_registry_actions` | Who reserved an app, put a draft, approved an icon or restored a look | yes |
| `app_agent_sources` | The reviewed private agent-source template per app | no |
| `app_catalog_placeholders` | Presentation-only roster rows with non-issuable identities | no |

Insert-only tables refuse `UPDATE`, `DELETE` and `TRUNCATE` with `app_registry_row_immutable`.
A transaction that holds an `unsigned_rehearsal` promotion record fails at `COMMIT` with
`unsigned_plan_cannot_commit`, so a plan with no approval can be run and reported and never
kept. An unsigned plan **file** or its `plan` audit record is not itself an execution.
The promotion bodies (B5) insert `unsigned_rehearsal` inside the transaction in place of
binding an approval when no sidecar is supplied. The trigger guards that transaction, not
arbitrary owner SQL.

**Operation journal.** A plan digest identifies one immutable plan record. A non-null
operation ID identifies one app and plan across journal steps; each step is append-only.
After a terminal `receipt`, `stop` or `open`, recover it with `app_promotion_record_by_operation`
instead of appending another. For an operator approval, `review_digest` must match the plan.
Write a first `receipt` **after** binding and pinning, under the same operation ID. Supply
`plan_sha256`, `from_state` and `to_state`: `absent → live`, `live → rolled_back` (also
accepted on `stop`), then `rolled_back → live`. Rollback and reactivation use fresh IDs and
the original plan digest; reactivation requires the original version's current unwithdrawn
approval. A multi-version revoke shares one operation ID, app and reason. Encountering an
approval withdrawn by a different operation preserves its original withdrawal.

**Who can call what.** Every entry point is `SECURITY DEFINER` with an empty `search_path`.
Private helpers are invoker-only with no grants.

| Caller | Functions |
|---|---|
| `service_role` (the Shell) | `app_registry_resolve`, `app_registry_active`, `look_assets_exist`, `app_agent_sources_read`, `app_catalog_placeholders_read` |
| `atum_app_registry_authority` | `app_registry_reserve`, `app_registry_document_put` / `_get`, `app_registry_draft_put`, `app_registry_version_read`, `app_attestation_evidence_put` / `_get`, `app_registry_approval_withdraw`, `app_icon_approve`, `look_pack_restore`, `app_agent_sources_put`, `app_catalog_placeholders_put`, `app_promotion_record_append` / `_read` / `_by_operation` |
| Function owner only (the promotion transaction) | `app_registry_approval_bind`, `app_registry_approval_require_current` |

`atum_app_registry_authority` is `NOLOGIN NOINHERIT` and holds schema `USAGE` on `atum`
only. `service_role` is not a member. The migration grants the role to nobody: before
using the B5 commands, grant it to each named operator login, the executor login included
(`grant atum_app_registry_authority to <login>`).
On database reset, an existing cluster role with unsafe attributes or memberships blocks
the migration. Writers check the session login independently of the caller's effective role.
`authenticated_actor` on every row is `session_user`, the login that connected, read after
any `set role`; it is never an argument. `operator_label` is a free-text label of 3 to 200
characters and authorizes nothing.

**What the database checks, and what it leaves to the Shell.** It checks content addresses
(`sha256` of the UTF-8 bytes), the strict statement shape, and equality of every signed field
with the app and version rows under lock, and it copies the approval columns out of the
parsed statement. The Shell owns full registration admission, WHATWG URL parsing, Ed25519
verification and canonical JSON. PostgreSQL checks signature encoding and checks
`declarations_digest`, `environment` and `project` for shape only: the Shell recomputes and
verifies those from `app_registry_resolve` with `verifyAppRegistrationApproval`.

**Reads.**

- `app_registry_resolve(p_slug)` returns `{ app, version, document, declarations, served,
  approval, approval_generations }`, or `null` for an unknown slug. It is one `STABLE` SQL
  statement, so every part comes from one snapshot. `served` holds the launch, network and
  panel projections exactly as `atum.app_launch_declaration`, `atum.app_network_declaration`
  and `atum.app_panel_declaration` return them. Their queries are inlined because the first
  two are `VOLATILE` and would each read a newer snapshot; the migration pins the inlined
  bodies by MD5 and refuses to apply if one changed.
- `app_registry_active()` returns one JSON array of at most 101 active, pinned apps ordered by
  slug, so a reader can tell 100 from more and no row cap applies in between.
- `look_assets_exist(p_sha256 text[])` takes at most 128 digests and returns one entry per
  stored digest, `{ "sha256", "mime", "bytes", "approvals": [{ "publisher_kind", "app_id" }] }`.
  Unknown and not-yet-stored digests are absent; `approvals` lists approved rows only.

**Refusals** are raised as `refused:<code>` (SQLSTATE `22023` for a value that is wrong,
`P0002` for something missing, `PT409` for a conflict with current state) or
`app_registry_invalid:<argument>` for a malformed argument. `app_registry_approval_bind`
names the field: `refused:approval_statement_invalid:<key>` for shape and
`refused:approval_mismatch:<field>` for a value that differs from the locked rows.

```bash
# Disposable PostgreSQL 17: replay through 0650, apply 0651, pgTAP, real-bytes seam,
# rollback and reapply. Needs Node 24 on PATH.
bash scripts/test-app-registry-b1-native.sh
```

### Registry resolver and cutover modes (Wave B · B2)

`apps/shell/src/lib/app-registry.ts` holds `resolveVerifiedApp`, the one place an app is
resolved for use. `resolveAppRegistration` is a thin wrapper over it with its name,
parameters and result unchanged, so the I1A-pinned dispatcher is untouched. No migration.

**`ATUM_APP_REGISTRY_MODE`** is one cutover control for the whole deployment:

| Value | Behavior |
| --- | --- |
| unset, `off` | The bundled rule, unchanged: two table reads, the bundled entry, the staged and intake-less matches. No registry call is made. |
| `shadow` | Serves the bundled result. Also computes the registry result, with no fallback, and records the comparison (below). |
| `enforce` | Serves the registry result. There is no per-request fallback to the bundle. |
| anything else, the empty string included | A configuration error. Every resolution is unavailable with `registry_mode_invalid`. |

`shadow` and `enforce` need a valid `ATUM_APP_REGISTRY_TRUST` (above); without one the
registry result is unavailable with `registry_trust_config_invalid` and readiness fails.
`shadow` still serves the bundled result. Both variables are read
from the environment on each resolution, so changing either means a deploy or restart, and
`ATUM_APP_REGISTRY_MODE=off` is the rollback.

A registry resolution is one `atum.app_registry_resolve(slug)` read. A failed read is
unavailable (`lookup_failed`), never a denial. The snapshot is checked in this order:

1. The existing checks with their existing reasons (`app_id_mismatch` against a bundled
   entry of the same slug, `app_inactive`, `no_active_version`, `version_missing`,
   `runtime_kind_invalid`, `version_mismatch`, `version_not_approved`,
   `conformance_not_passed`).
2. The stored document, when present, hashes to the pinned `manifest_digest`, passes
   `AppRegistrationSchema`, and names this slug and app id.
3. The current approval generation, and only it: not withdrawn, then the frozen verifier
   (encoding, key, signature, the stored row equal to the signed statement, the deny list,
   then environment, project and all ten tuple fields, `declarations_digest` recomputed
   from the snapshot's declarations). An older valid generation is never used. The signed
   app-wide generation cannot be lower than the version's approval count, and only a
   version with exactly one approval can have a current statement with `supersedes: null`.
4. With no approval row of any generation for the version, the legacy allowlist; otherwise
   `registry_approval_missing`. Any approval row, a withdrawn one included, rules the
   allowlist out.
5. Binding at use: each launch, network and panel projection present in the snapshot must
   equal the verified declaration for the verified `app_version_id`.

**Declarations bound at use.** In `enforce` the manifest serves the launch, network and
panel projections from that same verified snapshot and makes no call to
`app_launch_declaration`, `app_network_declaration` or `app_panel_declaration`. A
projection that is absent (a launch endpoint switched off, say) is served as not enabled
and is not read again. In `off` the manifest reads the three functions as before; in
`shadow` it also compares each read, absence included, with the snapshot.

**Runtime bound at egress.** `getSpecialistServiceConfig` (unchanged signature) requires
the row `resolve_app_runtime` returns to equal the verified tuple on `runtime_kind`,
`runtime_base_url` (explicit null for an internal runtime; omission fails), `protocol_version` and
`app_version_id`. In `enforce` a difference is `runtime_mismatch` and no call is made; in
`shadow` it is recorded; in `off` the comparison is skipped.

**Identity lookups.** `appIdentityBySlug` and `appIdentityById` answer who an app is from
`atum.apps` in every mode, as `found`, `missing` or `unavailable`, for disabled and
unpinned apps too. Only an explicit no-row result permits bundled fallback. Malformed or
misaddressed rows and failed reads return `unavailable`. Identity is
not capability: anything that serves or calls an app uses `resolveVerifiedApp`.

**Shadow evidence** (`apps/shell/src/lib/app-registry-shadow.ts`) is separate from
`catalog_omitted`. Entry points are `resolve`, `list`, `runtime` and `manifest`.

- `[app-registry] shadow_counts {"window_started_at":…,"window_ms":60000,"counts":[{"slug":…,"entry_point":…,"equal":…,"count":…}]}`
  is one line per Shell instance per minute, for every comparison.
- `[app-registry] shadow_mismatch {"slug":…,"entry_point":…,"detail":…,"bundled":{…},"db":{…},"projection_equal":…}`
  is printed at once for a comparison that is not equal, at most once per slug and entry
  point per minute. At 512 live mismatch keys further keys count without printing until
  a slot expires. Each side carries its status, reason, `app_version_id` and
  `manifest_digest`; `db` adds the registry `source`, `key_id`, `generation`,
  `runtime_url_sha256` (never the URL) and `declarations_digest`. A version with no
  approval shows as `"db":{"status":"feature_unavailable","reason":"registry_approval_missing",…}`.

Equal means the same status and reason and, when both sides are ready, the same pinned version, the
same `manifest_digest` and the same canonical public projection of the registration.
`detail` is `resolution`, `runtime_mismatch:<field>`, `<kind>_lookup_failed` or `<kind>_declaration_drift`.

**Readiness.** `GET /api/admin/apps/registry/readiness` is admin only
(`ATUM_ADMIN_USER_IDS`; anyone else gets 404) and returns what the verifier is configured
with:

```json
{"ready":true,"reason":null,"mode":"enforce","environment":"atum-prod","project":"<project id>",
 "trust_generation":"<sha256>","key_ids":["reg-2026-12-a"],"signing_key_ids":["reg-2026-12-a"],
 "legacy_allowlist_not_after":"2027-03-01T00:00:00Z","build_commit":"<40 hex or null>",
 "statement_profile":"atum.app-registration-approval/1"}
```

It answers 200 when the configuration is usable and 503 with the same body and
`"ready":false` for an invalid mode, or a missing or invalid trust configuration in
`shadow` or `enforce`. Keys are named by id only; no public key, configuration text or
environment value is returned. `build_commit` is `ATUM_SHELL_BUILD_COMMIT`, else
`VERCEL_GIT_COMMIT_SHA`, when it is a full commit id, and `null` otherwise.

```bash
# Disposable PostgreSQL 17 through 0651 and one real Shell process in enforce: a
# database-only app through pin old, pin new, pin old, withdraw, re-approve under a second
# key and an unknown slug, asserting the manifest's HTTP answer each time. Needs Node 24.
bash scripts/test-app-registry-b2-native.sh
```

### Registry listing, typed lookups and consumers (Wave B · B4)

`listRegisteredApps(service, environment, { reserve })` in `apps/shell/src/lib/app-registry.ts`
is the one enumeration of apps. Every catalog lists through it. The Matrix `/apps`
catalog, the desktop `/api/desktop/v1/apps` catalog, the identity connections list and the
member's identity apps all use it. No migration.

| Mode | What it lists |
| --- | --- |
| unset, `off` | The bundled entries in bundled order. No registry call is made, and each entry still resolves through `resolveAppRegistration`, so both catalogs stay byte for byte what they were. The tests pin the SHA-256 of each body, recorded from the pre-B4 code. |
| `shadow` | The `off` listing. Compares the exact bundled resolutions served with one registry snapshot, without a second resolution per slug. |
| `enforce` | One `atum.app_registry_active()` read. Every row is verified exactly like a single-slug resolution, sorted by `(roster_order, app_id)` and cut to `100 - reserve` entries, where `reserve` is the owner's placeholder count. No bundled entry is appended. A legacy app appears only through the allowlist rule. |

**The listing cache.** This is the only cache in the registry. It holds the verified public
snapshot per `(project, mode, trust generation)`. A snapshot is fresh for 15 seconds.
When a read fails, a snapshot up to 60 seconds old is served instead, logging
`[apps] catalog_snapshot_stale age_ms=<n>`. After that the listing is unavailable (503).
Single-slug resolution never reads the cache, and neither do link start, launch, manifest,
turn dispatch, disconnect or any other authorization path. A withdrawn app is therefore
refused at once everywhere it is used, and leaves the catalog within 15 seconds. Per-owner
data (roster policy, bot catalog, link state) is read once per request and never cached.

**Budget and partial failure.** A snapshot with more apps than the budget serves the first
`100 - reserve` (Matrix applies the owner's order before truncation, outside the cache) and logs `[apps] catalog_budget_exceeded count=<n> limit=<m>` once per
change; it never fails the catalog. Each failure is handled by itself:

- A row that cannot be named or verified is omitted, counted as unavailable and logged
  `catalog_omitted ... reason=lookup_failed`.
- A refused row is omitted with its registry reason.
- A member's bot row that does not decode omits only that app (`bot_row_invalid`).

A catalog that is empty only because reads failed is 503, never an empty roster. The
desktop catalog keeps its stricter rule: any unavailable app is 503. Icons for every
content-addressed `avatarSrc` in an `enforce` listing come from one batched
`look_assets_exist` read. An icon shows only when it is stored as a PNG within budget and
approved for that app. A content-addressed bot avatar in that listing must match the
approved icon and its hash; otherwise the app is served without the bot.

**Typed lookups in consumers.** Paths that only need to know who an app is use
`appIdentityBySlug` and `appIdentityById` (`found` / `missing` / `unavailable`). These are
link and proxy authorization, disconnect cleanup, bot chips, the app-bot user and the app
surfaces. A failed read is 503, never a 403 or 404. Disconnect resolves identity, so a
member can always disconnect an app that has been disabled, withdrawn or that exists only
in the database. `apps/shell/src/lib/app-identity-lookup.ts` settles an injected lookup. A
synchronous bundled id is still accepted there, for tests. Agent sources stay bundled in
`off`. In `shadow` and `enforce`, private rows must match the served app and pinned
version. See B6 below for fallback behavior. `/api/platform/messages` is
unchanged: a slug known only to the database is refused there (400).

**Disabled app status (0652).** `atum.app_owner_link_states` accepts exactly one
authenticated owner (`target_user_id` or `target_principal`) and an optional
`target_app_id`. Only `service_role` can call it. The Shell uses the returned app IDs
and public link states for member inventory and inactive individual status. Disabled
links remain visible with launch unavailable. An unlinked installation never counts
as a connection. Existing launch and connection eligibility RPCs remain unchanged.
An inactive membership or lookup error stays distinct from an empty inventory.
Run `bash scripts/test-app-registry-b4-native.sh` to exercise both lanes.

Only `app-registry.ts` and `roster-placeholders.ts` (the legacy placeholder seed)
may import `appRegistrations`. `apps/shell/src/lib/__tests__/app-registry-consumers.test.ts`
enforces this. It also pins the slugs frozen by the I1A `config.ts`.

`resolveLookPackRegistration` can read the registry document by digest in a dry run
when passed an authority client. `app_registry_document_get` is granted to
`atum_app_registry_authority` only. The CLI uses a read-only authority connection for dry-run
digest lookup when `DATABASE_URL` is provided. It uses the service role for `--apply`.
A digest the registry
does not hold falls back to the bundled entry. A stored document that does not hash,
parse or name the slug is refused. `--apply` without `--staged` no longer needs a bundled
entry.

```bash
# Disposable PostgreSQL 17 through 0651 and one real Shell process in enforce: three
# database-only apps. Checks roster order and the approved icon URL, that a withdrawn app
# leaves the catalog once the 15 s snapshot expires (its manifest is refused at once), and
# that a failed snapshot read serves the last good snapshot. Needs Node 24; about 60 s.
bash scripts/test-app-registry-b4-native.sh
```

### Promotion against the registry (Wave B · B5)

`scripts/app-promote.mjs` now runs every promotion through the registry, and adds the
commands an app with no bundled entry needs. The registry half lives in
`scripts/app-promote-registry.mjs`. No migration ships with it.

**Logins.** `--db-url` (or `DATABASE_URL`) is the operator's own login.

| Login | What it needs | Commands |
|---|---|---|
| Executor | Owns the registry functions (the login that applies migrations), **and** is a member of `atum_app_registry_authority` with `SET` | Everything, including `stage`, `sign --db-url`, `resign`, `rehearse`, `apply`, `activate`, `rollback`, `keys audit`, `legacy-tuples`, `status` |
| Authority only | `grant atum_app_registry_authority to <login>` | `reserve`, `document put` / `get`, `evidence put`, `bot_api_app_provision` |

Every authority function is called after `set local role atum_app_registry_authority`, so
the executor login needs that membership too; without it psql reports
`permission denied to set role`. The row's `authenticated_actor` is still the login.
`--operator-label <text>` (or `ATUM_OPERATOR_LABEL`) is the free-text label, 3 to 200
characters.

**Files beside the plan.** A plan `X.plan.json` gets `X.rehearsal.json`, `X.approval.json`
(the sidecar), `X.operations.json` (the operation journal) and `X.receipt.json`. The plan
file is never rewritten after `plan` writes it.

**The order for a new app with no bundled entry.**

```bash
PROMOTE="node --conditions=react-server --experimental-strip-types scripts/app-promote.mjs"

# 0. Once per key: only the public key and key_id are printed. The private key goes to the
#    file you name, created mode 0600. A path inside this repository is refused.
$PROMOTE keys generate --key-id ops-2027-01 --out ~/.atum/keys/ops-2027-01.pem

# 1. Reserve the identity, then provision credentials and the bot as before.
$PROMOTE reserve birch --app-id <uuid> --display-name Birch

# 2. Stage: admits the document (G8, G9, glyphs), stores it, creates the source draft through
#    app_registry_draft_put and reads it back, and records the look and icon pointers the app
#    serves now. --icon writes the canonical PNG to a private directory (default
#    ~/.atum/app-staging/<slug>/icon; never under apps/shell/public). The registration's
#    avatarSrc must name the canonical rendition digest. Nothing is published.
$PROMOTE stage birch --registration-file birch.json --draft-id <uuid> --version birch-v0+draft \
  --runtime-base-url https://birch.example.com --config-sha <hex> [--icon icon.png]

# 3. Retain the attestation evidence. Prints the reference a plan cites.
$PROMOTE evidence put birch --app-id <uuid> --record-file evidence.md
#    -> "evidence_record": "registry-evidence:<evidence_digest>"

# 4. Plan. A slug with no bundled entry is planned from the registry's stored documents (the
#    staged draft's here), and no repository file is read or written for it. evidence_record
#    may be docs/... or registry-evidence:<evidence_digest>; the registry form must name
#    evidence_digest and resolve to this app's stored record.
$PROMOTE plan birch --first --first-config first.json --out X.plan.json

# 5. Unsigned rehearsal: every check runs, the body records unsigned_rehearsal in place of
#    an approval, and the transaction rolls back. It cannot be committed.
$PROMOTE rehearse X.plan.json --op activate --local-template-db-url <loopback template>

# 6. Sign, offline. Reads the plan and the rehearsal, writes only X.approval.json.
$PROMOTE sign X.plan.json --key-file ~/.atum/keys/ops-2027-01.pem --key-id ops-2027-01 \
  --signer <label> --reviewer <other label> --environment atum-prod --project <project> \
  [--icon-file <staged png>]

# 7. Signed rehearsal: verifies the signature locally, then binds it inside the rolled-back
#    transaction and compares the inserted declarations with the statement.
$PROMOTE rehearse X.plan.json --op activate --trust trust.json --local-template-db-url <...>

# 8. For a content-addressed icon, sign with --icon-file above and publish those exact
#    bytes after the signed rehearsal. The upload needs NEXT_PUBLIC_SUPABASE_URL and
#    SUPABASE_SERVICE_ROLE_KEY in the environment.
$PROMOTE publish-assets birch --app-id <uuid> --icon-file <staged png> \
  --approval X.approval.json --trust trust.json

# 9. Activate. A version with no bundled entry needs the serving deployment in enforce,
#    trusting this key for the same environment and project.
ATUM_REGISTRY_READINESS_AUTH='<admin session cookie>' ATUM_CATALOG_AUTH_TOKEN=... \
  $PROMOTE activate X.plan.json --confirm birch@<digest12> --trust trust.json --catalog-url <url>
```

A successor promotion is the same from step 4: `document put` the new registration, then
`plan <slug> --document <manifest_digest>` (the pinned version's stored document is the
current one), `rehearse`, `sign`, `rehearse`, `apply`. `plan --stage` remains the bundled
side-by-side flow and is refused for a slug with no bundled entry. `--trust <file>` is an
`atum.app-registry-trust/1` configuration; `ATUM_APP_REGISTRY_TRUST` is read when the flag
is absent. `--approval <file>` names a sidecar other than `X.approval.json`.

**What `rehearse`, `apply`, `activate` and `rollback` now do.**

- The body requires the SHA-256 of the unsigned plan file and refuses a write transition
  with no approval step: it binds the sidecar's statement (insert), requires the version's
  current generation (reactivation, and the target of a successor rollback), or records
  `unsigned_rehearsal`. The approval step runs after the successor and its six declarations
  exist and before the pin moves. The receipt is appended in the same transaction.
- The signer, signed rehearsal and apply derive the declarations digest from the plan.
  Before running the promotion body, the tool checks the signed tuple, plan hash and
  Ed25519 signature locally. It also compares the signed pass's inserted rows before commit.
  A content-addressed icon must already be stored and approved for this app. Publication
  checks the signed document, PNG digest and recorded signed rehearsal before upload.
- A plan is registry-only when `rehearse` found no bundled or staged entry for the
  successor. Its rehearsal records `rollback_tree_check.registry_only` in place of the
  rollback-tree check, and `apply` requires readiness
  (`GET /api/admin/apps/registry/readiness`: `mode` `enforce`, the key trusted, the same
  `environment` and `project`) in place of the deployed-Shell proof. Clearing the pin of a
  registry-only app (first-activation rollback) waits on neither.
- Readiness is an admin-session route. The credential is read from the environment
  variable named by `--readiness-auth-env` (default `ATUM_REGISTRY_READINESS_AUTH`) and
  sent as a `Cookie`, or as `Authorization` with `--readiness-auth-header authorization`.
  `--readiness-url` must match the serving origin selected by `--shell-domain`. A 503
  always refuses promotion, even when the response body claims readiness.

**Operation ids.** Each of `apply` (and `activate`) and `rollback` journals its operation
id in `X.operations.json` before opening a transaction, and a retry reuses it.

| Situation | What the tool does |
|---|---|
| Retry after a lost acknowledgement (the state is already there) | Returns the latest matching `registry_receipt` after checking the pin. Skips the approval, body, catalog, look and local receipt write. `live_verified` and `receipt_path` are null. Re-signing or withdrawing the approval leaves the receipt unchanged. |
| Reactivating after a rollback, or rolling back a second time | Needs `--new-operation`, allowed only when the plan's last receipt shows `rolled_back` (for `apply`) or `live` (for `rollback`). |
| Reusing a committed id for a new act | `refused:operation_reused`. Nothing is opened. |
| The same id with a different plan | `refused:operation_conflict`. |

Rollback and reactivation use the **original** plan file. Its digest ties the three
receipts together: `absent -> live`, `live -> rolled_back`, `rolled_back -> live`.

**`resign`: a new generation without moving the pin.** Used for key rotation, for
re-approval after `withdraw`, and for the backfill.

```bash
# Re-approve a promoted version (reads its rows, generation and current approval):
$PROMOTE sign X.plan.json --db-url "$DATABASE_URL" --key-file <pem> --key-id <id> --signer <label> \
  --environment atum-prod --project <project> --out X.gen2.approval.json
$PROMOTE resign X.plan.json --approval X.gen2.approval.json --trust trust.json

# Retire a key: fails while any unwithdrawn current approval still depends on it.
$PROMOTE keys audit --retiring ops-2026-12
```

A reactivation needs the sidecar of the version's **current** generation. After a key is
retired, sign and `resign` under a current key first, then
`apply --new-operation --approval <that sidecar>`.

**Backfill of versions promoted before `0651`.**

```bash
# 1. Emit the live tuples of this project, review the file, commit it.
$PROMOTE legacy-tuples --project <project> --not-after 2027-03-01T00:00:00Z \
  --out apps/shell/src/lib/app-registry-legacy-tuples.json
$PROMOTE legacy-tuples --project <project> --check apps/shell/src/lib/app-registry-legacy-tuples.json

# 2. Store each version's document, then sign and bind. Both refuse a tuple the reviewed
#    file does not list for the project.
$PROMOTE document put <slug> --registration-file <file>
$PROMOTE sign --version <app_version_id> --origin legacy_backfill --db-url "$DATABASE_URL" \
  --key-file <pem> --key-id <id> --signer <label> --environment atum-prod --project <project>
$PROMOTE resign --approval <slug>-<app_version_id>.approval.json --trust trust.json
```

The committed `app-registry-legacy-tuples.json` still carries no tuples. `legacy-tuples`
reads them from the database it is pointed at; nobody types one in.

**Before a mode change.**

```bash
ATUM_REGISTRY_READINESS_AUTH='<admin session cookie>' \
  $PROMOTE mode-check --target enforce --trust trust.json --key-id <id> --shell-domain <domain>
# --target off also lists every pinned version with no bundled entry (needs --db-url).
```

**Reading the registry.** `app-promote status <slug> --db-url <url>` adds a `registry`
block (versions, stored documents, current approvals, the last receipt), and reports an app
with no bundled entry as `"bundled": false`. `scripts/app-registration.mjs [slug ...]
--db-url <url> [--trust <file>]` prints the same view per app, and with `--trust` whether
each stored approval verifies. Without `--db-url` it contacts no database.

`stage` and `publish-assets` handle
the icon; a look pack is still applied with `apply --look`, and `rollback` does not restore
a look. A version activated before `0651` has no `absent -> live` receipt, so its old plan
cannot roll it back or reactivate it through the journal
(`refused:receipt_out_of_order`); backfill its approval, then promote a successor.

```bash
# Unit tests (no database), then the disposable PostgreSQL 17 proof: rows 1-9 with signed
# commits, then the B5 registry seam on its own pristine database. Needs Node 24.
node --conditions=react-server --experimental-strip-types --test \
  scripts/app-promote.test.mjs scripts/app-promote-registry.test.mjs
bash scripts/test-app-promote-native.sh
```

### Bot API activation and stop operations (0652, Wave B9)

Apply 0652 before updating the Shell and promotion executor. Keep the plan file
byte-for-byte intact after signing. The executor login owns the promotion functions
and can set the registry authority role. The database records the original login as
`authenticated_actor`. An operator label is optional and carries no authority.

**Start closed**

1. Reserve a disabled app with no pin.
2. Enroll its bot using `atum.app_bot_enroll` with the staged icon digest.
3. Provision the Matrix identity, publish the device and include the slug in fleet
   selection. Verify the fleet configuration separately from the published device.
4. As `atum_app_registry_authority`, run
   `select atum.bot_api_app_provision('operator label', '<app uuid>')`.
5. For a linking app, run `pnpm app:promote lifecycle-credential create <slug>` and
   `pnpm app:promote claim-credential create <slug>`. Transfer the returned claim bearer
   directly to the developer. The CLI prints it once. Only its SHA-256 hash is stored.
   Avoid logging stdout. Revoke that credential with
   `pnpm app:promote claim-credential revoke <slug> --credential-id <uuid>`.
6. Set the roster to `coming_soon` with default false.
7. Stage, attest, plan, rehearse unsigned, sign, rehearse signed and apply as above.
   The first activation pins the approved version and keeps user traffic closed.
8. Issue the Bot API token. The developer must use it and set the HTTPS webhook after
   activation. Only the pinned version's permitted host is eligible.
9. Run `pnpm app:promote open <slug> --plan X.plan.json --operation <uuid>`.
   Keep the operation ID for lost acknowledgements.

The first configuration includes `"transport": "bot_api"`. Set the initial
`grants.bot_state` to `paused`, `grants.launch_policy` to `disabled`,
`grants.eligibility.enabled` to false and the roster to the closed values in step 6.
Include a top-level `open` block in the same file. For example, a reviewed target
with launch enabled can use the following fields.

```json
{
  "transport": "bot_api",
  "open": {
    "bot_state": "active",
    "launch_policy": "active_member",
    "eligibility": { "enabled": true, "cohort_gated": false, "reason": "Approved launch" },
    "roster": { "state": "available", "default": true }
  }
}
```

The open bot may also use `acceptance`. Roster audience, order and note remain those of
the initial grants. For `expected.lifecycle: null`, the credential array must be empty.
With a lifecycle declaration it must contain exactly its `platform_to_app` credential
with only `lifecycle.deliver` and an `app_to_platform` credential with only
`identity.claim.create`. A Bot API token never belongs in this array. Legacy first
plans still require nonempty credentials.

Open checks the plan hash and grants against the first activation receipt, the pin,
current approval, closed state, usable credential IDs and a live token used after
activation. The CLI sends an empty JSON object by guarded HTTPS POST with a random
wrong webhook secret. Only 401 or 403 passes. The transaction checks the URL and
configuration epoch again under the app lock. A concurrent configuration change
requires a fresh probe.

**Stop and recover**

Use a fresh operation UUID for each action and reuse it only to recover the same action.
The following examples assume `DATABASE_URL` selects the executor login.

```bash
pnpm app:promote pause <slug> --operation <uuid>
pnpm app:promote resume <slug> --operation <uuid>
pnpm app:promote withdraw <approval-id> --reason "Review suspended" --pause --operation <uuid>
pnpm app:promote withdraw <approval-id> --reason "Return to prior version" \
  --repin X.successor.plan.json --trust trust.json --operation <uuid>
pnpm app:promote revoke <slug> --confirm <slug> --operation <uuid> --accept-undelivered-lifecycle <count>
```

- Pause stops fresh Bot API admission, reservations and both outbound lease paths.
  Duplicate admissions still replay. Legacy turns retain their own admission path.
  Already leased sends can publish. Resume restores the prior bot state and retries
  paused deliveries. Deduplicate by update ID. Lifecycle delivery continues.
  The pin may move while paused: after a successor promotion, rollback or re-pin,
  resume checks the new pin's current approval and webhook host and restores the
  state the pause recorded. Resume never opens a closed app. It refuses with
  `refused:no_prior_pause` when no pause recorded a serving state, or when a first
  activation, rollback or reactivation since the pause left another version pinned.
- Withdraw an inactive approval without flags. Withdrawing the current approval
  requires a pause or the successor plan whose outgoing version will be re-pinned.
  After a withdrawal, sign and resign before resuming that version.
- Successor rollback and withdrawal with re-pin retain the queue, leases, webhook
  epoch and serving state. An incompatible target aborts the transaction with
  `refused:webhook_host_not_permitted_by_target`. Pause and correct the webhook
  configuration before attempting a compatible switch.
- First rollback requires the existing drain, active-link and requeueable-envelope
  checks. Rehearse and reactivate with a fresh operation. Before open this restores
  closed grants. After open it restores the committed launch and roster settings and
  prior bot state. Only a webhook paused by that rollback resumes.
- **Revoke is terminal.** Run without the count first to read the outstanding lifecycle
  count. Type the exact slug and accept that count to proceed. The transaction checks
  it again, disables the app, preserves the pin, revokes access, ends pending work and
  withdraws remaining approvals under one stop receipt. Recovery requires a new app ID.

The migration down script checks the patched functions and restores the original hashes.
It refuses once B9 operator history exists. Keep the gate installed for those apps.
Run `bash scripts/test-app-promote-native.sh` for rollback, reapply, five PG17 byte
comparisons and the operator scenarios. The local proof supplies simulated HTTP
responses to the probe and uses a disposable lifecycle secret store.

### Lifecycle delivery credentials in AWS SSM (Wave B · B8)

Outbound lifecycle delivery bearers (`atum.app_service_credentials`,
`direction = 'platform_to_app'`, `scopes = ['lifecycle.deliver']`) resolve in
strict source order in `apps/shell/src/lib/app-credentials.ts`:

1. `ATUM_LIFECYCLE_CREDENTIAL_<UUID>` (authoritative per credential ID; fails closed if set and mismatched)
2. `ATUM_APP_LIFECYCLE_CREDENTIALS` and the pre-dedicated directional bundle (legacy rows)
3. AWS SSM Parameter Store `SecureString` at `/atum/<environment>/app-lifecycle/<credential_id>`

Every candidate is verified in constant time against the lease's
`credential_secret_hash` before use; a hash mismatch settles as
`credential_unavailable` (`failure_consumes_attempt = false`) and retries.
Parameter lookups are cached only within a single cron invocation (cleared in
`finally`). Runtime access uses the scoped IAM role and inline policy in
`deploy/shell-lifecycle-ssm/main.tf` (Vercel OIDC federation via
`sts:AssumeRoleWithWebIdentity`, or the quarterly-rotated static-key fallback
attaching the exact same policy), granting only `ssm:GetParameter` on
`arn:aws:ssm:<region>:<account>:parameter/atum/<environment>/app-lifecycle/*`
and `kms:Decrypt` via `ssm.<region>.amazonaws.com`.

Issue and revoke lifecycle credentials with `pnpm app:promote`:

```bash
# Read DATABASE_URL from the operator environment. Keep it out of process arguments.
# Issue 32 random bytes -> write SecureString to SSM -> insert hash row -> print bearer ONCE
pnpm app:promote lifecycle-credential create <slug> \
  --env prod --region ap-southeast-1 [--kms-key-id <arn>]

# Revoke only after three-way retention check under lock passes (all counts = 0):
#   1. active/provisional links whose establishing version uses this credential
#   2. undelivered or requeueable lifecycle envelopes for this version/credential
#   3. active, draft or approved versions bound to this credential
# Refuses with refused:credential_still_required and all three counts if any > 0.
pnpm app:promote lifecycle-credential revoke <credential-id> \
  --env prod --region ap-southeast-1
```

Use the KMS key configured in the runtime policy. Both commands annotate the
credential trust event with PostgreSQL `session_user` and an optional, separate
`--operator-label`. Only dedicated lifecycle credentials can be revoked here.
An SQL rejection rolls back the new parameter. On `create_unconfirmed`, check
the reported ID in `atum.app_service_credentials` before cleanup. If the row
committed but issuance was interrupted, revoke the unused ID before reissuing.
If the row is absent after the transaction has ended, remove the orphaned
parameter. On `revoked_ssm_delete_failed`, retry the same revoke command with
the original database, environment and region. A missing parameter is a success.

Rotation follows the D2 drain and establishing-version rules: drain any pending
lifecycle callbacks first (`refused:drain_d2` blocks cutover otherwise), promote
the successor version referencing the new credential ID while retaining the old
endpoint and credential for active old links, unlink/drain old links under the
old credential ID, retire the old version once the rollback window closes, and
only then run `lifecycle-credential revoke <old-credential-id>`.

### Placeholders, private agent sources and Look Pack seeds (Wave B · B6)

Presentation-only roster placeholders (`atum_private.app_catalog_placeholders`) and
private agent-source templates (`atum_private.app_agent_sources`) are seeded through
the 0651 authority functions by a recorded operator step using
`scripts/seed-app-registry-catalog-data.mjs`. No migration is required.

```bash
# Dry run (default): validate and print the exact canonical payloads and SQL plan without
# connecting to or mutating any database.
node scripts/seed-app-registry-catalog-data.mjs --operator "<your-operator-label>"

# Apply as a database login authorized to assume `atum_app_registry_authority`, and verify
# readback via `service_role` (`atum.app_catalog_placeholders_read()` and
# `atum.app_agent_sources_read()`). Keep database URLs in environment variables, never args.
DATABASE_URL="postgresql://..." \
READBACK_DATABASE_URL="postgresql://..." \
  node scripts/seed-app-registry-catalog-data.mjs --apply --operator "<your-operator-label>"
```

- **Active-pinned placeholders (e.g. Skinexa in production):** `0651` raises
  `refused:placeholder_identity_issuable` (`PT409`) whenever a placeholder's `app_id` is
  already active and pinned in `atum.apps`. The script catches that refusal inside a
  savepoint, verifies via `service_role` `atum.app_registry_resolve(slug)` that the exact
  `app_id` is active and pinned, and records `status: "skipped_active_pinned"` with the
  pinned `active_version_id`. Any unexpected `PT409` (such as a version-ID collision)
  fails and rolls back the transaction. Pass `--strict-placeholders` to refuse even
  active-pinned placeholders.
- **Moon's private `agentSources`:** Bound by default to Moon's active `appVersionId` from
  `apps/shell/src/lib/app-registration-approvals.json`. Pass `--moon-version-id <uuid>`
  in nonproduction environments where Moon's active version differs. Before writing,
  the authority checks `app_registry_version_read` on the same transaction for Moon's
  exact app, slug and approved active version. A stale version rolls back all writes.
  Service-role readback runs after commit. If readback fails, verify the committed rows
  before repeating the operator step.
- **Runtime readers:**
  - `apps/shell/src/lib/roster-placeholders.ts`: in `off`, serves `ROSTER_PLACEHOLDER_APPS`
    unchanged with zero DB reads. In `shadow` and `enforce`, reads
    `atum.app_catalog_placeholders_read()` (15 s TTL cache with in-flight deduplication),
    validating every row strictly and rejecting malformed rows fail-closed. Falls back to
    `ROSTER_PLACEHOLDER_APPS` only when the table is empty or the read fails. Both
    `rosterPlaceholderCount` and `rosterPlaceholderApps` consume the same resolved row
    list so the 100-entry catalog budget reservation matches the rows appended. Content-addressed
    `/api/matrix/v1/look-assets/<64-hex>` placeholder icons resolve through B3's
    `resolveAppIcon` against the listing's batched `look_assets_exist` read (never trusting
    unapproved URLs). Deleting `ROSTER_PLACEHOLDER_APPS` is deferred to a separate
    post-production-readback PR.
  - `apps/shell/src/lib/app-registry.ts` (`agentSourceRegistrations`) +
    `apps/shell/src/lib/matrix-domain-server.ts`: bundled-only in `off`; reads
    `atum.app_agent_sources_read()` in `shadow` and `enforce` (bound to the exact
    resolved `app_id` and `app_version_id`). An absent row or read failure uses the
    bundled fallback. A well-formed row for another version can use bundled templates
    only if the served app ID and public registration digest match the bundle. Malformed
    or duplicate rows for that app suppress its templates.
- **Look Pack seed provenance:** `seed-packs.json` lives at
  `supabase/seeds/look-packs/seed-packs.json` (all 9 packs for migration `0318`).
  `apps/shell/src/lib/look-packs/seeds.ts` is removed. `scripts/look-pack.mjs` dry runs
  read `atum.look_pack_status` when `NEXT_PUBLIC_SUPABASE_URL` and
  `SUPABASE_SERVICE_ROLE_KEY` are configured. Existing packs use their ID and next
  version. Missing packs or absent credentials use a random UUID and version `1`.
  A status read error stops the run. For `--manifest-digest`, only the read-only
  `DATABASE_URL` authority adapter can fetch database-only documents. Without it,
  the CLI matches bundled digests locally. Dry runs make no database or storage writes.

```bash
# Disposable PostgreSQL 17 through 0651 proving seeding as `atum_app_registry_authority`,
# `service_role` readback, active-pinned placeholder conflict handling, and look-pack
# `--manifest-digest` authority dry-run lookup. Needs Node 24.
bash scripts/test-app-registry-b6-native.sh
```

### Self-serve submission intake (Wave C · C2, migration `0653`)

Developers submit a vetted bundle themselves; nothing here promotes it. Promotion stays with
`app-promote` (C4), which reads these rows through the authority functions and finishes with
the executor's apply lock. The wire contract is C1a (`@atum-platform/app-protocol`,
`AppIntake*`, vectors `packages/app-protocol/vectors/app-intake-v1.json`). The plan of record is
§2.12–§2.15 of the plug-and-play platform plan.

**Storage.** Eleven `atum_private` tables (developers, tokens, submissions, file rows, origin
owners, challenges, domain rechecks, review records, budgets, failed-auth windows, an insert-only
event log), row security on, every table privilege revoked including `service_role`. Access is
through functions only. Bytes live in the private Storage bucket `app-submission-quarantine`
(8 MiB object cap, no public access, no client policies) at `<submission_id>/<sha256>`.
Submission rows are kept as audit; cleanup deletes bytes only.

**Developer routes** (all `no-store`, `Authorization: Bearer atumdev_<key id>_<secret>`):

| Route | Behaviour |
| --- | --- |
| `POST /api/apps/v1/submissions` | Strict C1a envelope, 2 MiB JSON cap. The Shell re-derives the canonical submission text, `MANIFEST.json` text, digest and `bundle_id`; the database re-checks the manifest against the submission and freezes one file row per expected file. 201 first, 200 for an idempotent retry of an open `(developer, bundle_id)`. |
| `GET /api/apps/v1/submissions[/{id}]` | Own submissions only (≤100), each listing `expected`, `stored` and `missing` files. |
| `PUT …/{id}/files/{sha256}` | Raw bytes, streamed to the quarantine object, counted and hashed as they arrive, cut at the expected size or the day's remaining byte budget. The receipt is written only after Storage confirms the object; one object satisfies every expected path with that hash. Repairs a `missing` file with the same bytes. Each PUT is one request, so the hosting platform's request-body limit (about 4.5 MB on Vercel functions) caps a single file below the 8 MiB bundle cap; the 4 MiB source archive fits. |
| `POST …/{id}/complete` | `uploading → received` only when every expected file is stored and present; otherwise `409 files_incomplete` with the list. |
| `POST …/{id}/verify-domain` | From `received` (or with `{"reissue":true}`) issues a 32-byte token, shown once, stored as a digest, valid 30 minutes. While awaiting proof it fetches `/.well-known/atum-app-verification/<id>` through the guarded fetch and sends only the body's digest; at most 10 attempts. The first valid proof claims the origin atomically; another developer gets `403 origin_owned`. |
| `POST …/{id}/withdraw` | Any state before `live` becomes `withdrawn`. Once live it is recorded as `withdrawal_requested_at` and changes no live state; the operator acts with `pause` or `rollback`. |

**Guarded fetch** (`apps/shell/src/lib/app-submissions/guarded-fetch.ts`): `new URL(path, origin)`
with an origin-equality check; HTTPS only; one DNS resolution, every answer public (the Shell's
`provider-http` classifier: private, loopback, link-local, metadata, NAT64, mapped and special-use
IPv6 refused); the connection goes to that address with the hostname as SNI and `Host`; certificate
verification on; 10 s for the whole exchange; body cut at 64 KiB; any 3xx fails. A proof needs a
direct 200 with a 1–256-byte body equal to the token.

**Limits.** Per developer across all tokens: 10 submissions a day, 3 open at once, 32 MiB of
stored bytes a day (a repaired object counts again), 8 MiB per submission (C1a). Failed or
unauthenticated requests: 60 per source address per hour, then `429 budget_exceeded`; 20 per key
id per hour, then that key id is refused for the rest of the hour. Every authentication failure is
the same `401 unauthorized` body.

**Operator routes** (look-pack operator pattern: admin session from `ATUM_ADMIN_USER_IDS`, actor
`admin:<user id>`, non-admins see 404, mutations need a same-origin JSON body ≤4 KiB, optional
`operator_label` stored separately and never used for authorization):

```bash
# Register a developer (any active human or organization principal); "state" suspends or restores.
POST /api/admin/apps/developers                     {"principal":"<uuid>","operator_label":"intake desk"}
# Issue a token. The clear token is in this response only; the database keeps sha256(token).
POST /api/admin/apps/developers/<principal>/tokens  {"expires_at":"2027-06-01T00:00:00.000Z"}
# Rotate: the predecessor stays valid until revoke_predecessor_at (≤24 h) or is revoked now (null).
POST /api/admin/apps/developers/<principal>/tokens  {"rotate":{"predecessor_key_id":"<12>","revoke_predecessor_at":null}}
POST /api/admin/apps/tokens/<key_id>/revoke         {}
GET  /api/admin/apps/submissions[?state=pending_review&limit=50]
GET  /api/admin/apps/submissions/<id>               # full record, manifest, owner row, stored review record
POST /api/admin/apps/submissions/<id>/review        {"decision":"accept"} | {"decision":"reject","reason":"policy"}
```

`accept` locks the origin-owner row, then the submission, requires the owner's
`latest_accepted_submission` to equal the submission's `supersedes_submission_id`, and advances
it. Two updates naming the same predecessor cannot both be accepted; the second gets
`409 stale_revision`. `accepted` is a queue marker, not authority: `app-promote sign` re-verifies
everything (§2.12).

**Authority and executor functions (for C4).** `app_submission_read_for_stage`,
`app_submission_mark` (`staged`/`superseded`), `app_origin_bind_app` and `app_origin_transfer`
are granted to `atum_app_registry_authority` and record `session_user` as the actor.
Staging and its retries compare the submission's predecessor with the app's active version.
For an accepted submission, the stage read takes the app id from the bound origin. A direct
apply resolves it again under lock and saves it with the transition to live.
`atum_private.app_submission_lock_for_apply(operation, submission, review_record, statement,
rechecks)` has no grant (the promotion executor only). It checks the record's digest against the
signed statement, locks owner then submission, compares every frozen member (field-named
`refused:review_record_drift:<field>`), requires this submission to be the latest accepted one,
checks the `sign` and `apply` rechecks (apply ≤5 min old), stores the record and both recheck
rows, and moves `accepted`/`staged` (or a `rolled_back` reactivation) to `live`. A withdrawal that
committed first makes it refuse `refused:submission_withdrawn`. In C2 the record's `grants` and
`operator_fields_sha256` are shape-checked only; C4 binds them to the operator fields it stores.
`apps/shell/src/lib/app-submissions/review-record.ts` builds the canonical record and its digest.

**Cleanup.** Vercel cron `/api/cron/app-submission-cleanup` (hourly, `CRON_SECRET`) calls
`atum.app_submission_cleanup`: it expires submissions (24 h without completion, 7 days without
proof, 30 days without a decision), marks vanished uploads `missing`, trims failed-auth windows,
and returns at most 1000 `<submission>/<sha256>` keys to delete (closed submissions and orphans).
The Shell deletes them through the Storage API. Other key shapes, such as C4 renditions, are
never listed.

**Configuration.** No new environment variable: the routes use `SUPABASE_SERVICE_ROLE_KEY`,
`ATUM_ADMIN_USER_IDS` and `CRON_SECRET`. The developer routes bypass the browser-session
middleware by exact path shape (`lib/browser-session-paths.ts`) and authenticate in the route.

**Rollback.** `supabase/rollbacks/0653_app_submission_intake.down.sql` refuses while any intake
row or quarantine object exists, and when 0653 is not applied. Otherwise it removes every 0653
function, table and the bucket row.

**Verification.**

```bash
bash scripts/test-app-intake-c2-native.sh   # PG17 replay, pgTAP as a non-owner superuser, four
                                            # two-session races, C1a seam, rollback, reapply
pnpm --dir apps/shell exec vitest run --maxWorkers=2 src/lib/app-submissions \
  src/app/api/cron/app-submission-cleanup src/app/api/apps/v1 src/app/api/admin/apps/submissions
```

## Verification and rollout

- The disposable third-provider seam is `node scripts/run-app-registration-seam.mjs`.
  It uses a unique cloned local database, isolated auth/REST containers and a
  synthetic HTTP provider, then removes only those resources. Never aim the
  fixture at production. The regular shell tests separately cover approval,
  transport, direct/group jobs and account-filtered projections.
- Desktop and phone read the authenticated Matrix app catalog. For a published
  bot, clients must read `descriptor.bot.transport_mode`; `bot_api` selects the
  ordinary Matrix send path before the first reply, and an absent field from an
  older catalog means `legacy_turn`. Presentation, modes and connection state
  come from approved records; web routes and origins retain
  their existing main-only manifest boundary. New apps require no desktop
  name list, process restart or app-specific navigation/tool implementation.
- Before cutover, verify the deployed declaration digest, outbound credential,
  provider profiles, launch/network/claim records and supported adapter modes
  for each active app. Drain in-flight work before changing versions. Existing
  ordinary/shared jobs and new private jobs pin their invocation version;
  old in-flight work is never silently retargeted.
- After required exact-revision checks and assembly review, promote the
  matching platform build and activate its reviewed versions in a serialized
  rollout. Preserve stable app IDs, installations, links, histories and billing
  ledgers. Match the declaration and active version on rollback too. Retain the
  predecessor deployment/version IDs; never restore authority by relinking users.
- Recheck direct chat, private groups, shared groups, two-owner isolation,
  disconnect, unsupported modes, exact-version refusal, duplicate delivery and
  the installed desktop. Failed reads must display an error or stale state,
  never an empty/unlinked success.

The old Moon/Andy base-URL, web-origin and Andy host-availability switches no
longer authorize runtime behavior. App-specific business features such as
Moon's account matching still belong to their existing domain integration.
The historical Andy memory RPC names remain thin compatibility adapters for
already deployed callers; they do not create another memory ledger.

## Wave C4 · Promote an accepted submission

Use Node 24, the B5 executor login and the same environment-specific trust file. The
operator host needs the Shell's `NEXT_PUBLIC_SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY`
for private Storage. Keep these and the PEM off the runner. Use a private working directory
outside the checkout. An admin accepts the submission through the review route. The
executor reserves a new app first, or uses the bound app for an update.

```bash
promote() { node --conditions=react-server --experimental-strip-types scripts/app-promote.mjs "$@"; }
promote stage --submission "$id" --operator-fields "$work/operator.json" > "$work/stage.json"
promote attest-bundle --submission "$id" --out "$work/vetted"
promote attest-bundle --submission "$id" > "$work/dispatch.json"
jq '{bundle_url,bundle_id,submission_digest,accepted_origin}' "$work/dispatch.json" > "$work/dispatch-inputs.json"
gh workflow run app-submission-attestation.yml --ref main --json < "$work/dispatch-inputs.json"
promote attest-evidence ingest --submission "$id" --run-id "$run" > "$work/evidence.json"
```

The operator file supplies the following fields. Use the reserved UUID and slug, the
reviewed grants and the intended presentation policy. Every field shown is required.
The tool derives `iconAssetSha256` from the canonical PNG. If supplied, it must match.

```json
{
  "appId": "50000000-0000-4000-8000-000000000001",
  "specialist": {
    "id": "birch", "status": "live", "verified": true, "rosterOrder": 31,
    "avatar": null, "protocolCapabilities": ["response.streaming"], "sharedMemoryCategories": []
  },
  "presentation": { "affiliation": null, "roster_default": false },
  "artifactAccess": "linked_subject"
}
```

Staging checks the accepted revision and current pin, reconstructs the complete file set
including the exact manifest, projects the registration, and saves icon and look renditions
privately. `quarantine_object_missing` means a required object is missing or corrupt.
Renditions are kept at `<app_id>/renditions/<sha256>` in the quarantine bucket. The hourly
sweep lists only `<uuid>/<sha256>` keys, so it never removes them between stage and apply.
The starter's 128 px placeholder needs replacement with a square image of at least 256 px
before handoff. Stage prints the nine provisioning steps. Complete the missing prerequisites.
The first draft uses the submission UUID unless `--draft-id` is given. Its build digest is
the bundle ID. Updates use the pinned predecessor and leave `source_draft` null because
0651 permits drafts only for a disabled app with no pin.

For dispatch, pass only `bundle_url`, `bundle_id`, `submission_digest` and `accepted_origin`
from the generated JSON. The URL grants one download target for 900 seconds. Keep it out
of logs. The transfer object has no file row, so the hourly sweep (minute 23) deletes it.
If the runner's download fails, run `attest-bundle` again and dispatch the new URL.
The local `--out` variant writes the exact bundle to a new private directory.
The job has empty permissions. The private repo cannot be checked out with that token,
so the single object also transports the standalone runner helper. The workflow checks
its pinned SHA-256 before loading it. Update that pin when the helper changes.
It builds the reviewed public SDK commit `b76fa19a7ae5cbca2a3ed790323e89610dd2910c`,
checks the SDK export and three bootstrap archive pins, installs locked dependencies
with scripts disabled and runs local conformance in a read-only, non-root, networkless
container. Guarded live checks run only after exit. Their health checks establish reported
revision and declaration parity, not deployment byte identity.

Ingest within seven days with `gh` authenticated for Actions and repository reads and
Python 3 available. Ingest downloads the run artifact itself, checks its archive digest,
the default-branch workflow and commit, both phases and their bindings. The authority
retains the JSON and the verified run ID and commit in the evidence row. The authenticated
actor remains the executor login. Use the returned `registry-evidence:…` reference,
`evidence_digest` and `config_digest` for the B5 plan. Use the staged registration and
declarations, `bot_api` transport and the B9 closed grants and open block. Preserve the
unsigned plan bytes throughout.

```bash
promote rehearse "$plan" --local-template-db-url "$template"
promote sign "$plan" --origin submission --submission "$id" --operator-fields "$work/operator.json" \
  --signer "$signer" --key-id "$key" --key-file "$pem" --project "$project" --environment "$environment"
promote rehearse "$plan" --approval "$approval" --trust "$trust" --local-template-db-url "$template"
promote publish-assets "$slug" --app-id "$app_id" --approval "$approval" --trust "$trust"
```

The proof token must still be served at the original well-known path. Signing reads
Storage, the authority and the proof without a database write. Review the exact canonical
record printed to stderr. The signing identity must differ from the reviewer. Type the
first 12 lowercase hex digits of the digest, or supply the independently confirmed value
with `--confirm-review-digest`. The sidecar stores the frozen text and sign check. A
separate signature binds the plan hash, sign check, look target and statement hash.
The signed rehearsal rolls back both recheck rows and the review record. Publication
requires its receipt and uses the private renditions.

Use the B5 `activate` or `promote` command with its confirmation and serving checks, then
set the webhook and run `open` for a first activation. Apply fetches a new proof just
before the transaction. The 0653 lock compares the signed review under the owner and
submission locks before the pin moves. A prior withdrawal aborts the transaction. A
later withdrawal is a request for operator action. Rollback marks the promoted submission
`rolled_back` in the same transaction when it is `live`. A submission that a later revision
already superseded stays `superseded`, and rolling its version back still succeeds, so
consecutive rollbacks (V3 to V2, then V2 to V1 or to no pin) are never blocked.
Reactivation requires `--new-operation`, the current sidecar, the same retained review
bytes and a fresh proof.

Run `bash scripts/test-app-lifecycle-starter-seam.sh` and
`bash scripts/test-app-plug-and-play-c4-e2e.sh` with `ATUM_SDK_DIR` pointing to the
built SDK checkout. The latter replays vanilla PG17 on loopback port 55648, overridable
with `ATUM_C4_TEST_PORT`. Neither command needs a Next production build.
