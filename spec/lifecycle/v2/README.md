# `atum.app-lifecycle/2`

Signed Atum-to-app lifecycle delivery for link creation and unlinking. This is
a new major profile because v1 closes the signed `operation` field to
`claim.redeemed`; v1 remains immutable and valid during the dual-support
window.

The signing input is the ASCII domain `atum.app-lifecycle.v2\0` followed by
the exact PostgreSQL-authored UTF-8 payload bytes. Consumers verify Ed25519
before scanning or parsing those bytes. The outer five-key JSON object contains
routing echoes only.

Two operations are permitted:

- `claim.redeemed` carries the `atum.claims/1` event plus a required monotonic
  `link_epoch`.
- `link.unlinked` carries an `atum.link/1` event with a freshly minted successor
  epoch strictly greater than the epoch it revokes. It preserves the pairwise
  subject, installation, and all app-owned data. Its `data_disposition` is
  fixed to `app_retains`.

`claim.revoke` is not unlink: it terminalizes only a pending invitation and
does not change any established link. App-to-platform unlink authority belongs
to the separate, subsequent `spec/link/v1` contract. That pack will own the
`atum.link/1` profile family, including the request and the event shape already
referenced here; it may not reinterpret this frozen event literal.

Receivers compare `link_epoch` per pairwise subject. A higher epoch is applied;
an equal event replay is acknowledged idempotently; a lower epoch is
acknowledged and discarded. Delivery order is not causal order, so timestamps
must not replace this comparison. `link_id` is intentionally absent because it
changes on relink, while `pairwise_subject` and `installation_id` stay stable.

This directory becomes immutable when merged. Amend by adding a new version.
`PINNED-SHA256` pins `lifecycle-contract.json`.

The exact `@atum/protocol` 0.7.12 package built from source commit
`8106d8bab269815c4a503e2d07f77613d7deb529` is pinned by
`releases/atum-protocol-0.7.12.lock.json`. The lock cross-pins the immutable
0.7.11 release lock and verifies every packed source member.

Run both independent validators and the TypeScript reference tests with:

```bash
pnpm test:lifecycle
pnpm verify:lifecycle-v2-release
```
