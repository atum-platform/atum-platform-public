# Stable error contract

Every error uses `ErrorResponse`. Messages are safe for display but are not
stable machine identifiers; clients branch only on `error`. Responses use
`Cache-Control: private, no-store` and must not disclose whether another Atum
user, another app, or a raw local identifier exists.

| Error | HTTP | Retryable | Meaning |
|---|---:|---:|---|
| `invalid_request` | 400 | no | JSON, field, size, format, or confirmation invalid |
| `unauthorized` | 401 | no | required app credential or Atum session absent/invalid |
| `insufficient_scope` | 403 | no | valid app credential lacks the operation scope |
| `unsupported_claim_profile` | 426 | no | exact profile is not supported |
| `app_claims_disabled` | 403 | no | app/version capability or platform kill switch is off |
| `return_uri_not_allowed` | 400 | no | URI is not an exact registered allowlist match |
| `claim_not_found` | 404 | no | token/claim absent or intentionally indistinguishable |
| `claim_not_pending` | 409 | no | operation requires `pending` but claim is terminal |
| `claim_expired` | 410 | no | pending claim crossed its server-authoritative TTL |
| `claim_revoked` | 410 | no | claim was revoked |
| `claim_superseded` | 410 | no | a replacement claim invalidated this claim |
| `claim_already_redeemed` | 409 | no | claim belongs to an already completed redemption |
| `link_conflict` | 409 | no | local account or Atum user has a conflicting active link |
| `membership_inactive` | 403 | no | authenticated identity cannot use claims until activation |
| `rate_limited` | 429 | yes | bounded quota exceeded; honor `Retry-After` |
| `idempotency_conflict` | 409 | no | key replayed with a different canonical request digest |
| `temporarily_unavailable` | 503 | yes | transient platform dependency or transaction failure |

For unauthenticated inspection, malformed, unknown, expired, revoked,
superseded, and already-redeemed tokens MUST collapse to the same
status/body/timing class. Only a live `pending` claim returns inspection
metadata. A post-authentication confirmation page may show a more specific
terminal reason only after possession-bound state has been established.
