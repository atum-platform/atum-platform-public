# `atum.mobile-native-api/1.4`: app pages on iOS, commerce held (text amendment to `/1.3`)

- **Row:** owner decision of 2026-11-11: the phone opens any page an app declares, as the desktop does, except
  pages that sell or price digital goods (App Store Review Guideline 3.1.1).
- **Base:** `atum.mobile-native-api/1.3` at `spec/mobile-native-api/v1.3`, pinned
  `172b5643573b7e3d14c226427a9b95611c2f1b8750814d503e4114846fe1b067`. `/1` through `/1.3` remain unchanged.
- **Related contracts:** `atum.app-launch/1` and `atum.app-launch/2`, both byte-unchanged.
- **Status:** frozen when merged. A text amendment. It adds no route, field, migration, server behaviour,
  admission, AASA entry, deployment or production state.

## What changes

`/1.3`'s amendment `routes-unchanged` said Moon remains `readings` and `chat` and Andy remains `chat`. On iOS that
scope is **superseded**. The phone may launch any route the app's active version declares, the same set the
desktop may launch, except the commerce pages below.

## Commerce pages are held on iOS

The phone never launches, links to or offers:

1. the app's catalog `purchase_route_id`; and
2. any route whose whole route ID, compared case-insensitively, is one of:
   `top-up`, `topup`, `purchase`, `purchases`, `buy`, `pricing`, `plans`, `upgrade`, `checkout`, `billing`,
   `payment`, `payments`, `subscribe`, `subscription`, `wallet`.

Digital goods on iOS are bought only through In-App Purchase (`atum.mobile-purchases`). A client may hold more
routes than this, never fewer. A held route is simply not offered: there is no disabled row and no external link,
and the phone does not send a launch request for it.

## Server authority is unchanged

The platform remains the authority and its behaviour does not change. `POST /api/matrix/v1/apps/{slug}/launch`
issues a code only for a route in the approved version endpoint's `session_route_ids`. Any other route is refused
`app_launch_route_unknown` (migrations `0079`–`0081`, `0135`, `0266`, `0400`, `0403`, `0411`; Shell maps it to
`route_unknown`). There is no iOS-specific server route limit, and the commerce hold is client policy: the server
does not inspect the admitted client to refuse a commerce route. The iOS admission, owner binding and per-principal
budget from `/1` and `/1.3` are unchanged.

## Unchanged

- `atum.app-launch/1` and `/2` request and response, byte for byte.
- Composer placements: the phone exposes only catalog composer placements (Moon's `readings` action, no extra Andy
  action). Launching a page from the app's side panel is separate from composer placements.
- Older phone builds that launch only `readings`/`chat` remain conformant: launching fewer pages is always allowed.
