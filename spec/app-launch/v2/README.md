# atum.app-launch/2 — Bot API panel subject

Immutable version; v1 remains unchanged. Signing domain: `atum.app-launch.v2\0`, Ed25519 over exact payload bytes using the existing launch key ring. Signature verification precedes JSON parsing. The only launch URL parameter remains `code`. TTL <=60 seconds, 256-bit random code, hash-at-rest, atomic use. An identical idempotency-key/request retry is bounded by expiry and current binding authority.

The subject is `{kind:"bot_api",bot_id,user_id,binding_revision}`. `user_id` is the existing numeric webhook person ID, allocated from the authenticated principal UUID by the webhook allocator. Revision 0 means no platform receipt yet, allowing existing Moon bindings to resolve. It does not mean linked: Moon must look up its existing channel identity, return typed `not_linked` when absent, and never create a shadow account.

Registration: service-only `register_bot_panel_launch(app,version,path,routes,audience,embed)` then existing eligibility, policy and endpoint-enable commands. No app is enabled by this migration. Manifest declares launch profile 2, session-required route IDs and optional embed `{profile:"atum.panel/1",chrome:"host"}`. Old v1 manifests omit embed and retain profile 1. Old strict clients reject v2 declarations rather than bypass authentication.

Bot API POST methods use the existing credential and token rate budget:
- `redeemLaunch`: `{profile:"atum.app-launch-redeem/2",code,idempotency_key,app_version_id,audience,route_id?}` returns `{outcome:"redeemed",replay,wire}` or `{outcome:"invalid"}`. Signature pending is 503 with retry-after. Omit `route_id` when only the launch code is known; if supplied, it must equal the signed route. Omission skips only that request-to-route equality check. Version, audience, expiry, single-use and current-authorization checks remain required. The app verifies the signed payload and uses its `launch.route_id`, checking it against its declared route allowlist, before session mint. Identical bounded server retries retain the same idempotency key and request body; a second browser redemption remains invalid.
- `getLinkAttempt`: `{user_id}` returns owner-issued pending `{attempt_id,app_version_id,user_id,expected_revision}` or null. Fetch after the app binding commits.
- `completeLink`: fixture completion request; returns fixture receipt. One use, app/user/version/revision/expiry bound. Call only after committing app binding. Reuse is rejected. Receipt is a retry signal, not proof of authentication.
- `authorizeLaunch`: `{launch_id}` returns boolean; call again after reserving/minting and before activating the response cookie. False requires revoking the provisional session and discarding cookies. App must bind its own local binding revision to reserve/activate/revoke as well: platform cannot observe a Moon transaction that has not been reported.

Desktop POST `/api/matrix/v1/apps/:slug/panel-link` creates or reuses a pending authenticated owner-bound attempt. GET reads its status without rotating it; POST after completion creates the next attempt for a later binding change. Observe completion, then issue a fresh launch through the existing version-pinned launch endpoint. Never relay codes, tokens or receipt claims through guest messages. Moon returns no-store, no-referrer responses and clean-URL 303 redirects.

Embed messaging is cosmetic: ready/host-context/ack must use exact origin/source and a per-guest nonce. It cannot authenticate. The desktop isolated preload owns the relay; no general IPC.

Fixtures are pinned by SHA-256. Rollout and production acceptance belong to the coordinator; this source slice is built-not-live.
