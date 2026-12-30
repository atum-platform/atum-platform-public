# Audience-of-1 v10 — exact current-host status

S1g freezes the additive `atum.host-status/1` page-world seam at
`@atum/protocol` `0.7.10`. It leaves v1–v9 byte-for-byte unchanged, pins v9 as
its predecessor, and separately pins the v3 host-FS pack whose canonical JSON,
UUID, opaque-token, and closed app-iframe rules it reuses.

The three strict frames are `host.status.query`, its correlated `host.status`
response, and pushed `host.status.changed`. The payload represents only the
exact native host serving the current main-frame bridge. It contains pairing,
availability, and an opaque unordered revision. It never contains a local path,
handle, display name, installation UUID, timestamp, free text, or extra key.
An unpaired or revoked host must be offline.

The maximum canonical frame is 1,024 bytes. This is intentionally much tighter
than the content-bearing host-FS channel: the largest valid status frame carries
only two UUIDs, fixed literals, and one 256-character ASCII token. The strict
bound is enforced before canonical parsing.

`atum.app-iframe/1` remains a separate closed channel. All three host-status
types are rejected there. Transport absence is not a wire message; shell code
must fail closed without the native bridge and must never substitute the
account-scoped `/api/devices` roster.

The transport freezes `atum.host-status.request:` and
`atum.host-status.response:` and retains the trusted-main-frame, same-origin,
dedicated-content-world, and per-launch-nonce fences. Native status reads only
companion-owned pairing state: it performs no user-data filesystem enumeration
and touches no TCC-gated location.

Run from the repository root:

```bash
pnpm verify:audience-one-pack
pnpm --filter @atum/protocol test -- host-status
```

The validators execute 4 positive and 32 adversarial vectors in TypeScript,
Python, and Swift. The seam carries every positive canonical frame in both
directions and proves agreement on duplicate-key, BOM, invalid pairing state,
and app-iframe rejection boundaries.

`PINNED-SHA256` is the SHA-256 of `host-status-contract.json`. Never edit a
frozen v1–v10 artifact after merge; amend with a later version.
