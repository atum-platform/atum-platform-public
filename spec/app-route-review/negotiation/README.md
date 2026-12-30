# iOS reviewed-route negotiation (2026-12-10)

A sibling of the [launch presentation negotiation](../../app-launch/negotiation/README.md),
using the same rules: one exact header value opts in, everything else receives
the legacy bytes, and the affected responses vary on the header.

`Atum-App-Route-Review: ios-non-commerce/1`

Constants: `APP_ROUTE_REVIEW_NEGOTIATION_HEADER`, `APP_ROUTE_REVIEW_NEGOTIATION_VALUE`
and `supportsAppRouteReview()` in `@atum/protocol` (`packages/protocol/src/app-manifest.ts`).

## Who receives the reviewed projection

Only a caller that is **both**

1. admitted through the iOS MAS client (the Shell's `MatrixNativeTransport` is
   `ios`; it comes from the introspected client id, never from a header), **and**
2. sends exactly `ios-non-commerce/1` (no list, no whitespace, no other version).

The header is a version switch for iOS builds that enforce reviewed routes. It is
never sufficient alone: a desktop caller sending it, an iOS caller without it, or
any other value all receive today's bytes.

## What changes for that caller

`GET /api/matrix/v1/apps/:slug/manifest`

- `manifest.routes` holds two kinds of route, with no marker and no new key:
  - **reviewed routes**: those whose id is in the app's reviewed list
    (`surface.ios_non_commerce_route_ids`), after each surface item that declares
    an `ios_route` variant is replaced by that variant's `id` and `path` (label,
    icon and placements are the item's);
  - **hold-only routes**: the app's purchase route (`descriptor.bot.purchase_route_id`)
    and every route the iOS classifier treats as commerce (`LinkPolicy.isCommerceRoute`:
    the commerce id list compared lowercased with `_` read as `-`), each exactly
    as in the legacy projection. They are present so a freshly started iOS app
    can hold their paths (`AppWorkspaceSnapshot.commerceRoutePaths`); iOS never
    draws or launches them, and the Shell refuses to launch them.

  Route objects keep exactly the legacy keys; no key is added anywhere in the
  manifest. The parent of a variant is neither reviewed nor held.
- An app with nothing reviewed and nothing held returns a valid manifest with
  `routes: []`.
- `session` is `required` exactly when the active launch declaration lists the
  projected id, as for every reader (a hold-only route can therefore be
  session-required and still not launchable).
- `starter_chips` naming an item resolve to the id this reader receives for it
  (the variant when one is declared); a chip whose route is not a reviewed route
  is omitted, and the member is omitted when no chip remains.
- With `Atum-App-Panel-Profile`, an app panel naming a page that is not a
  reviewed route (including a hold-only route) is withheld (the existing
  invalid-panel behaviour), never partially shown.
- The descriptor, including `descriptor.bot.open_route_id` and
  `purchase_route_id`, is unchanged. An unlisted bot route is not launchable by
  this reader, so the catalog must list it before such builds ship.

`POST /api/matrix/v1/apps/:slug/launch`

- Launch is an explicit allow-list: a `route_id` that is not a reviewed route
  (after substitution) is refused `403 route_unknown` before the launch budget is
  spent and before any SQL or code minting. This covers hold-only routes, the
  parent of a variant and unknown ids.
- A listed variant is issued only when the active launch endpoint lists it in its
  session route ids (`403 route_session_not_required` otherwise).

Both responses carry `Vary: Atum-App-Route-Review` (the manifest after
`Atum-App-Launch-Profile, Atum-App-Panel-Profile`).

## Path rule the registration guarantees

iOS holds in-app navigation by URL to reviewed route paths and their sub-paths,
so registration validation (when a reviewed list is declared) keeps reviewed
and unreviewed paths disjoint: no reviewed path equals or is a segment-prefix of
an unreviewed route's path, or the reverse (`/a` vs `/a/b` collide, `/a` vs `/ab`
do not; compared lowercased; a trailing slash is insignificant; the root `/`
collides with everything). Reviewed paths may nest with each other, and no
reviewed route is commerce by id or path segment. A reviewed route that is
navigation-only (no menu or composer placement) is not supported in this
version: reader flows must live under their declared reviewed paths.

## What does not change

- Every other caller, history and panel links.
- The catalog (`GET /api/matrix/v1/apps`) is not negotiated. Independently of
  this header, every catalog entry for an app with a web surface carries
  `web_origin` (the same approved origin the manifest returns), so iOS can
  recognise an app's own links at cold start, before any manifest read; it is
  absent for an app without a surface and is never launch authority.
- Chat chips: their iOS projection is selected by the trusted transport alone,
  as before; see `docs/operations/app-registration.md#ios-reviewed-surface`.
- Launch authority, the signed envelope, the version pin and SQL issuance.

## Tests

`apps/shell/src/lib/__tests__/matrix-app-workspace.test.ts`
(`iOS reviewed-route negotiation`) compares complete serialized legacy response
bytes for desktop and iOS callers with absent, exact-on-desktop and other header
values, and exercises the reviewed projection, hold-only commerce and purchase
routes (projected unchanged, refused at launch, never a panel page), classifier
normalisation, the zero-route manifest, variant substitution, launch refusal
before budget and minting, and variant session gating.
`apps/shell/src/lib/__tests__/app-registration.test.ts` carries the classifier
vectors and the disjoint-path cases. `packages/protocol/test/bot-api-chips.test.ts`
freezes the exact-value predicate.
