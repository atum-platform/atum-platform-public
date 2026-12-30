# End own Matrix device session v1 (frozen)

Contract `atum.matrix-device-session/1`. Additive protocol exports are
`EndOwnDeviceSessionRequestSchema` and `EndOwnDeviceSessionResponseSchema`.
No package version is allocated in this slice. Publication/version allocation
belongs to coordinator integration.

## Native client request

`POST /api/matrix/v1/device-sessions/end`

Required headers are `Authorization: Bearer <domain-access-token>`,
`X-Atum-Matrix-Authorization: Bearer <current-matrix-access-token>` and
`Content-Type: application/json`. The domain token uses the existing exact
`openid` scope and configured desktop/iOS client admission. Both tokens are
freshly introspected against the configured MAS issuer and must have the same
subject. The second token must be an active Matrix API access token with exactly
one device identity (stable or MSC2967 scope). Its device is the protected calling
device. The client sends its currently used token, never a typed device ID or
another device's credential. Tokens must never be logged.

```json
{"deviceId":"OTHER_DEVICE"}
```

The sole input is one opaque, case-sensitive Matrix device ID, 1–255 UTF-8 bytes
with no control characters. No user, principal, session ID or current-device ID
is accepted in the body. Query parameters, browser origins, cookies and asserted
principal headers are refused. Existing Matrix domain error envelopes apply.

## Response and states

HTTP 200, `Cache-Control: no-store`

```json
{"schemaVersion":1,"deviceId":"OTHER_DEVICE","status":"ended"}
```

An absent or already-ended target gets the same response, including a device
which exists only under another account. No other user's sessions are enumerated.
HTTP 409 refuses the protected current device. HTTP 400 refuses invalid input,
401 refuses missing/invalid/mismatched token proof, 403 refuses browser/cookie/
asserted-principal authority, and 503 reports unavailable MAS, malformed or
incomplete enumeration, or uncertain/partial completion. Refresh the token on
401. Retry the same device on 503. There is no idempotency key because ending a
session is terminal. The response confirms MAS invalidation, while homeserver
removal follows MAS's asynchronous device-sync job.

State matrix before writes is denied (invalid authority/current device), error
(incomplete/malformed MAS read), empty (200 ended), active (finish all exact
matches), and partial (503, retry). The client can show an in-flight state while
awaiting the request. A failure must remain visible and must never open an auth
or account-management page.

## MAS native mapping

The existing server operator obtains `urn:mas:admin` through its maintained
OIDC client credentials transport. It sends GET `/api/admin/v1/oauth2-sessions`
and `/api/admin/v1/compat-sessions`, each with `filter[user]=<introspected MAS
subject>`, `filter[status]=active`, `page[first]=100` and subsequent `page[after]`
cursors. This follows the platform's existing MAS subject/user-ID binding.

MAS 1.24 has `filter[scope]` for OAuth sessions, but no device filter for compat
sessions. Enumerating both user-scoped lists and matching locally covers stable
`urn:matrix:client:device:<id>` and legacy
`urn:matrix:org.matrix.msc2967.client:device:<id>` OAuth scopes without assuming
which spelling was stored. Compat matches `attributes.device_id`. Every row's
`attributes.user_id`, resource type, ID and terminal-state field is checked.
Only exact-device matches are finished. All pages of both collections are
validated before any write. Enumeration is bounded to 32 pages per collection
and fails closed on truncation, malformed pages or repeated IDs. Next URLs are
never followed with the operator credential.

POST `/api/admin/v1/{oauth2-sessions|compat-sessions}/{id}/finish` terminates each
matching active resource. MAS owns token invalidation and queues homeserver
device synchronization. Success must carry the matching finished resource. MAS
400 AlreadyFinished is confirmed with GET of the exact resource, including owner,
device and finished state. Other failed/uncertain writes remain 503, with no
transport write replay. A subsequent client retry re-enumerates remaining active
sessions. The platform does not finish browser sessions or personal executor
sessions and does not expose operator credentials to clients.

Upstream v1.24 API sources were inspected for the wire shape and behavior only.

- [OAuth list and filters](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/admin/v1/oauth2_sessions/list.rs)
- [Compat list and filters](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/admin/v1/compat_sessions/list.rs)
- [OAuth finish](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/admin/v1/oauth2_sessions/finish.rs)
- [Compat finish](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/admin/v1/compat_sessions/finish.rs)
- [Resource fields](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/admin/model.rs)
- [Token introspection](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/oauth2/introspection.rs)

## Verification and rollout

Protocol tests consume this pack's positive and negative fixtures. Shell tests
exercise the real domain handler and admin adapter through stubbed MAS fetch,
and the route dispatch through a mocked composition root. The repository's
existing disposable signup harness was attempted, but its first Docker invocation
failed with the daemon unavailable. Colima was stopped, and its startup remained
at VM-image download until interrupted. This slice therefore has mocked MAS and
database authority evidence only.
No real MAS, Synapse or Supabase calls were made.

Built locally, not live. Coordinator review, protocol publication, deployment and
a two-device live acceptance run remain. Desktop then calls this endpoint from
its new-sign-in notice and approval sheet with its domain bearer, current Matrix
bearer and target device ID. Keep completion/error feedback in the app. Rollback
removes use of the endpoint before reverting Shell. No migration is required.
