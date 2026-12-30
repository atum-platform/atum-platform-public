# `atum.mobile-native-api/1.3`: Moon/Andy onboarding inside Atum (text amendment to `/1.2`)

- **Row:** D13/M06b, owner asks of 2026-10-10 and 2026-10-20; coordinator UX decisions of 2026-10-20.
- **Base:** `atum.mobile-native-api/1.2` at `spec/mobile-native-api/v1.2`, pinned
  `a8035cee23595a16390244e4cbce555edb18987a6f0c311f1a411f9d8341585c`. `/1`, `/1.1`, and `/1.2`
  remain unchanged.
- **Related contracts:** `atum.app-bots/1.1`, `atum.claims/2.1`, and
  `atum.canonical-room/1` (pin `664b6d4df6fbe9834e8a6b58d043806ffad8881aec0612b8c2112cfe234d751f`).
- **Status:** frozen when merged. This pack adds no route, migration, admission, AASA document, deployment,
  app registration, or production state.

## iOS admission

The existing iOS native domain grant from `/1` §6 is admitted to these already-defined operations under
`/api/matrix/v1`:

| Operation | Contract |
|---|---|
| `GET /apps/{slug}/bot` | `atum.app-bots/1.1` status plus `atum.canonical-room/1` `room_id` |
| `POST|DELETE /apps/{slug}/bot/consent` | `atum.app-bots/1.1` consent |
| `GET|POST /apps/{slug}/bot/intake` | the existing bounded intake adapter; Moon only has native fields |
| `GET /apps/{slug}/connection` | existing native connection projection |
| `POST /apps/{slug}/connect` | `atum.claims/2.1` connect request and response |
| `POST /apps/{slug}/connect/confirm` | legacy or guarded-auto `atum.claims/2.1` confirm |
| `POST /apps/{slug}/launch` | unchanged `atum.app-launch/1` issue request/response |

Admission uses the same exact MAS introspection, issuer/subject binding, configured-client separation,
no-cookie/no-`Origin`, no-store, server-derived principal, middleware allow-list, and per-principal surface budget
as `/1`. The client never sends a principal, pairwise subject, installation, link epoch, app origin, route path,
credential, or consent provenance source. The platform derives `accepted_via: "ios"` from the admitted iOS client;
it never accepts `accepted_via` in the consent body. Desktop consent remains `accepted_via: "desktop"`.

The consent locale is one of `vi`, `en`, `ja`, `zh`, or `zh-hant`. The body still contains only
`{disclosure_version, locale}` and must name the exact version displayed. Intake reauthorizes the current consent,
settled link, pairwise subject, installation, and epoch on every call. Andy declares no native intake fields. Moon's
birth time remains required; known values are prefilled by the provider response.

## Associated-domain app-link return

The iOS `ASWebAuthenticationSession` connect request sends exactly:

```text
https://api.atumplatform.com/atum/app-link/<nonce>
```

`<nonce>` is exactly 32 random bytes encoded as 43 unpadded base64url characters. The URI has lowercase scheme and
host, no port, credentials, query, fragment, percent encoding, trailing slash, alternate host, or alternate path.
The platform returns only:

```text
https://api.atumplatform.com/atum/app-link/<nonce>?code=<return-code>&initiation_id=<uuid>
```

The return code is 43 unpadded base64url characters. The UUID is lowercase and the two query keys occur exactly
once in the written order. No callback value selects a destination: the platform uses the redirect URI stored on
the principal/app initiation. The AASA document at the existing `api.atumplatform.com` association endpoint adds
only `/atum/app-link/*` for `7D5FC62RXD.com.atum.mobile`; the existing exact `/oauth/ios/callback` component and
`webcredentials` entry remain. This is the same associated-domain trust root as native sign-in, not another OAuth
server.

The desktop loopback redirect and return grammar from `atum.claims/2` remain valid byte for byte. iOS never opens a
loopback listener. Desktop never treats the HTTPS grammar as a renderer-selected arbitrary redirect.

## Phone behavior and compatibility

- The phone records the current short chat disclosure before Connect, then closes the authentication session on a
  validated return and sends the guarded-auto confirm. There is no "Hoàn tất kết nối" tap.
- Closing or cancelling the session discards all client-held proof and returns to the inline `Bắt đầu` row. It sends
  no bot or person message and makes no link. A new Start creates a fresh initiation.
- A switch of the Atum account, Matrix session, or profile cancels the local attempt. The old principal-bound
  initiation cannot confirm under the new principal.
- A callback or status poll alone never confirms. Confirm replay may return the existing receipt, but the phone
  re-reads connection readiness and the canonical room before presenting the app as ready.
- `room_id` from `atum.canonical-room/1` is the only room target. `null` means wait/retry honestly; it never means
  create, discover, or choose a room locally.
- Older phone builds keep the existing P0 continue-on-computer fallback. Readers for the new disclosure versions,
  `room_id`, HTTPS grammar, and guarded confirm must ship before the platform advertises/activates them. An older
  client that sees an unsupported disclosure leaves consent required, does not POST consent or start Connect, and
  shows its update/P0 fallback instead of accepting older text.

## Scope boundary

Moon remains `readings` and `chat`; Andy remains `chat`. The phone exposes only catalog composer placements: Moon's
`readings` action and no extra Andy action. This amendment does not add a route, route path, menu entry, top-up,
purchase, app version, launch profile, launch request field, or launch response field.
