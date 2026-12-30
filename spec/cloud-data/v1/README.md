# `atum.cloud-data/1`

Wave 0 additive fixture contract for Atum v2 cloud history, artifact lifecycle,
source lineage, synchronization and bounded retrieval bundles.

This pack is a **frozen Wave 0 consumer contract**. Amend it by adding a new
version; never edit v1 in place after merge. It defines no live endpoint and
authorizes no production mutation. The normative product authority is
`anka-ventures-labs/atum-app@217fe0aece:docs/V2-PLAN.md`; the platform mapping is
`docs/V2-S7-CLOUD-DATA-AUDIT.md`.

Run:

```bash
pnpm verify:cloud-data-v1
```

The Python and Node standard-library validators independently check the same
declared-file checksum, required fixtures, bounded bundle limits, monotonic
integer change semantics, explicit invalidation/reset envelopes, server-owned
fields, and positive/adversarial expectations. Ambient files such as
`__pycache__` and editor metadata are outside the declared manifest and cannot
change the pin.

## Consumer compatibility matrix

| Consumer | v1 bytes it may consume | Authority it must not create | Conformance gate |
| --- | --- | --- | --- |
| S3 personal agent | bounded retrieval request/response | subject, grant, scope, provenance, lifecycle | Parse the positive request/bundle and reject forged authority and invalidated sources before implementation. |
| S5 desktop | P2P/app sync changes, tombstones, invalidations and reset error | account, owner, actor, change order, revision/generation | Retain local-messaging v1/v2 behavior; pass this pack in its owned Swift/TypeScript seam before cloud sync ships. |
| S6 partner apps | app-history ingest request plus app sync/artifact response | account, app identity, scope, storage path, provenance, lifecycle | Parse the ingest fixture and reject the forged write before durable history ships. |

The pack is frozen independently because it defines server authority and wire
bytes owned by S7. Consumer-owned parsers are downstream acceptance gates: a
consumer incompatibility requires a new additive contract version, not an
in-place edit to v1. No endpoint or production behavior is created here.
