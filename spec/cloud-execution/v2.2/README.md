# `atum.cloud-execution/2.2`: the owner's coarse location on an assignment

- **Row:** Owner 2026-10-27 all-knowing warm-up L3: coarse owner location. Authored 2026-10-27 on the platform's `feat/owner-location` branch.
- **Base:** `atum.cloud-execution/2.1` at `spec/cloud-execution/v2.1`, pinned `ece15ff7a401021390346f614a39a0d7854a5e3a8ff66d1f3d8ee952e732211c`. It is not edited; this directory records the amendment beside it.
- **Location dependency:** `atum.owner-location/1`, pin `64c0d27dc0b202da64b8eb5ab390d50953c6f614796c8c5a36cd719b1739d70b`.
- **Shapes: as written.** Every type, message, invariant, state machine and fixture is 2.1's. This pack adds no shape of its own; it only records one optional key the controller already tolerates.
- **Status:** unmerged 2.2 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A1. The optional assignment field

An assignment in the controller's assignments feed may carry:

```
ownerLocation?: { city?: string, region?: string, country?: string }
```

It is the owner's current coarse location, one value per owner, reported from the platform edge on
the owner's authenticated native requests (`atum.owner-location/1`). It is absent when the owner
never reported, turned the one switch off, or has no coarse value, because `jsonb_strip_nulls`
removes the null: that assignment is byte-identical to 2.1's output.

A consumer:

- ignores an invalid, non-object, unknown-key or over-bound value and keeps the assignment;
- never answers `response_invalid` because of this field;
- delivers the value in the per-turn context (and the first-learning context), never the stable
  system prompt, so a location change between turns does not invalidate the cached prefix;
- falls back to the owner's reported time zone (`ownerTimeZone`) or, on a Mac, its own system zone
  when the field is absent.

The field is coarse location. It is never returned by a client-facing route except the owner's own
Settings view, never logged with its value, and deleted when the account is erased.
