# App manage v1

- **Status:** frozen contract pack, 2026-12-13.
- **Protocol release:** `@atum/protocol` 0.11.0.
- **Platform migration:** none (operator-reviewed registration bytes only).
- **Profile:** `atum.app-manage/1`.

## Contract

`atum.app-manage/1` is an optional sibling `app_manage` in Matrix workspace
manifest responses (`GET /api/matrix/v1/apps/{slug}/manifest`). The client must
send `Atum-App-Manage-Profile: atum.app-manage/1`. Without that exact header,
no `app_manage` sibling is emitted and the manifest response stays
byte-identical to pre-change responses (including its embedded descriptor). The
manifest response varies on `Atum-App-Manage-Profile`.

### Wire shape (`AppManageSchema`)

Strict object with:

- `profile`: literal `"atum.app-manage/1"`
- `account_route_id`: optional `AppRouteIdSchema` — the app's own account page
- `settings_route_id`: optional `AppRouteIdSchema` — the app's preferences page

At least one of `account_route_id` or `settings_route_id` must be present, and
when both are present they must differ.

### Producer validation (`appManageSchemaForRoutes`)

Every declared role route id must:

- exist in the emitted manifest routes with `menu` placement;
- carry `session: "required"`;
- differ from the app bot's `open_route_id`.

### Emission rules (`resolveAppManifest`)

A role declared in `surface.manage` is emitted only when all of the following
hold for the reader making the request:

1. The `Atum-App-Manage-Profile: atum.app-manage/1` header is present and the
   registration declares the role.
2. **iOS transport:** the reviewed-route projection is active (`ios` transport
   and `Atum-App-Route-Review: ios-non-commerce/1`). An iOS caller with the
   manage header but without the review header receives no `app_manage` sibling.
3. On a reviewed projection, the declared parent id is mapped through its
   `ios_route` variant when one exists; otherwise it stays unchanged.
4. The mapped id is in the reader's projected routes with `menu` placement, and
   on a reviewed projection is in `reviewedRouteIds` (hold-only purchase and
   iOS commerce routes are never roles).
5. The projected route has `session: "required"` (an active launch declaration
   exists and lists the route). **Revision 3 R3-A1 and lock-free fail-closed
   Rule 5:** transport mode is resolved strictly through the read-only
   `atum.app_bot_catalog` lookup (independently of `ATUM_APP_BOTS_ENABLED` and
   without exposing `descriptor.bot` when the flag is off; `atum.bot_api_health`
   is never called on the manifest path because it takes `FOR UPDATE` on the app
   row, and slices 1–5 add no migration):
   - **`transport_mode = "legacy_turn"`**: allows v1 (`atum.app-launch/1`) or v2
     (`atum.app-launch/2`) launch declarations.
   - **`transport_mode = "bot_api"`**: emits only when the active launch
     declaration is `atum.app-launch/2` and both the declared parent route id
     and its launchable `ios_route` variant (when declared) are present in
     `session_route_ids` (same rule on desktop and iOS).
   - **No catalog row / unknown transport / lookup error** (genuine non-bot apps,
     unbound/hidden bots, unknown transport, or catalog error): **fails closed**
     and emits no management roles on either v1 or v2, because v2 signed-launch
     issuance (`0630`) requires a registered Bot API app (`bot_api_unknown_app`
     otherwise). Non-bot apps therefore remain closed for management rows until
     a future migration adds lock-free non-bot launch/transport authority.
6. Neither the mapped id nor the declared parent id is the bot's `open_route_id`.

Any role failing a rule is dropped with payload-free log
`app-manifest: app_manage role dropped` (`{ app, role, rule }`). If both roles
drop, `app_manage` is omitted and the manifest stays HTTP 200.

## Fixtures

- `fixtures/valid.json`, `fixtures/empty.json`, `fixtures/duplicate-role.json`,
  `fixtures/unknown-route.json`, `fixtures/composer-only-route.json`,
  `fixtures/open-route.json`, `fixtures/session-free-route.json` — unit-level
  schema fixtures (`contract_pack.py` / `contract_pack.mjs` validate the
  context-free wire rules; `packages/protocol/test/app-manage.test.ts` validates
  all seven against `appManageSchemaForRoutes`).
- **Wire captures** under `fixtures/wire/` (documented in `WIRE-FIXTURES.md`):
  all 10 DB-backed live wire files (covering desktop/iOS negotiation, Rule 2,
  Rule 4, Rule 5, DB-backed no-header equality with vs without `about`/`manage`,
  and enrolled Bot API v1 drop / v2 emit) are declared in `contract.json`
  (`pack_files` and `fixtures`) so validators and CI fail closed until captured
  on the Mac mini via `node scripts/run-app-manage-wire-seam.mjs --write`.
  The separate parent-vs-candidate serialization check (`parent 7adc66677,
  mocked service inputs`, 2,267 bytes) lives outside this DB wire inventory in
  `apps/shell/src/lib/__tests__/fixtures/desktop-manifest-no-manage-header.parent-7adc66677.mocked-service.json`.

Checked by `python3 spec/_tools/contract_pack.py spec/app-manage/v1`,
`node spec/_tools/contract_pack.mjs spec/app-manage/v1`, and
`pnpm --filter @atum/protocol exec vitest run test/app-manage.test.ts test/app-manage-pins.test.ts`.
