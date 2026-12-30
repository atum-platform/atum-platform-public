# `atum.app-lifecycle/1`

Frozen signed-envelope contract for Atum-to-app lifecycle delivery. This pack
defines transport authentication only; the first permitted operation is the
`atum.claims/1` `claim.redeemed` event.

The signing input is the ASCII domain `atum.app-lifecycle.v1\0` followed by the
exact PostgreSQL-authored UTF-8 payload bytes. Consumers must verify Ed25519
before scanning or parsing those bytes. The outer JSON carries routing echoes,
never authority.

Verification order and security invariants are normative in
`lifecycle-contract.json`. In particular, a valid bearer never permits an
unsigned fallback, `event_id` replay is recorded atomically with the authorized
effect, and the audience/app/version bindings are inside the signature.

This v1 directory is immutable once merged. Amend by adding a new version.
`PINNED-SHA256` pins `lifecycle-contract.json` at
`f2829a22606f3ee5f2f77c5cd19f553360265bf0eb4ca5b974695def55a078d6`.

The exact `@atum/protocol` 0.7.11 package is pinned by
`releases/atum-protocol-0.7.11.lock.json`; `pnpm verify:lifecycle-release`
checks the source commit, artifact membership and bytes, package identity,
contract pin, and predecessor release lock.

Run both independent validators with:

```bash
pnpm test:lifecycle
```
