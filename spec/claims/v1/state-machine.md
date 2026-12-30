# Claim state machine

## States and transitions

```text
new -- claim.create --> pending
                          |
                          +-- claim.redeem + auth + consent --> redeemed
                          +-- claim.revoke -------------------> revoked
                          +-- server observes TTL ------------> expired
                          +-- create replacement -------------> superseded
```

All persisted states except `pending` are terminal. `new` is conceptual and is
never returned on the wire.

| From | Trigger | To | Required effect |
|---|---|---|---|
| none | successful `claim.create` | `pending` | create one token hash and return raw token once |
| `pending` | authenticated user confirms `claim.redeem` before expiry | `redeemed` | atomically create/reactivate one installation/link, audit, and enqueue `claim.redeemed` |
| `pending` | issuer invokes `claim.revoke` | `revoked` | terminalize without changing installation/link state |
| `pending` | server observes `expires_at <= now` | `expired` | terminalize synchronously or by bounded sweeper |
| `pending` | a replacement claim becomes canonical | `superseded` | terminalize the old claim before exposing the replacement |

## Serialization and replay

- Transition selection and its identity/link/outbox effects occur in one
  serializable transaction or equivalent compare-and-set critical section.
- At most one live `pending` claim exists for an app and
  `external_account_ref_hash`. Replacement and expiry race under the same lock.
- Exact `claim.create` replay returns stable claim metadata with
  `token_returned: false`. Atum does not retain recoverable raw token material
  merely to replay it. The app must retain the original response or create a
  replacement. Reusing an idempotency key with a different canonical request
  digest returns `idempotency_conflict`.
- `claim.redeem` replay by the same authenticated Atum user returns the original
  `ClaimRedeemResponse`. Replay by another user fails closed as
  `claim_already_redeemed`; it never reveals the first user's identity.
- Before selecting a redemption transition, the server MUST resolve the
  encrypted possession-bound nonce created by `claim.inspect` and require its
  claim ID to equal the request body's `claim_id`. Missing, stale,
  account-swapped, or mismatched state fails as the same non-enumerating class
  with no side effects.
- Exact `claim.revoke` replay returns the original revocation result.
- A redeem/revoke/expire/supersede race has exactly one winner. Losers observe
  the committed terminal state and perform no side effects.
- The lifecycle `event_id` is stable across delivery retries. Consumers record
  it before or atomically with changing the local account to linked.

## Link invariants

- One app-local account cannot be linked to two active Atum users.
- One Atum user cannot silently merge two active local accounts in the same app.
- A first link mints the app-specific pairwise subject. Relink, infrastructure
  migration, and lifecycle retry preserve it.
- Claim terminalization never deletes standalone app history. App-owned data
  remains governed by the app's own retention and unlink policy.
- App unavailability cannot roll back a committed redemption; the outbox
  retries asynchronously.
