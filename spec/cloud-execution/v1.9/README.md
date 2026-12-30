# `atum.cloud-execution/1.9`: the owner's reported time zone on an assignment

- **Row:** A38 per-owner time zone for cloud routines (owner, 2026-10-19). Authored on 2026-10-20 on the platform's `feat/owner-time-zone` branch.
- **Base:** `atum.cloud-execution/1.8` at `spec/cloud-execution/v1.8`, pinned `af64c78f5de16e1ce0897046538dba4a4cf367fb10f382ae3ac2f55bd3f9f128`. It is not edited; this directory records the amendment beside it.
- **Zone dependency:** `atum.owner-time-zone/1`, pin `bd2bd490f471cfba7f94ac689b94ff23bb87bdb979971cef877083083e8170e3`.
- **Shapes: as written.** Every type, message, invariant, state machine and fixture is 1.8's. This pack adds no shape of its own; it only records one optional key the controller already tolerates.
- **Status:** unmerged 1.9 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A9. The optional assignment field

An assignment in the controller's assignments feed may carry:

```
ownerTimeZone?: string   // IANA name, at most 64 characters; atum.owner-time-zone/1
```

It is the owner's most recent **accepted** report, one value per owner, ordered by commit. It is
absent in the projection when the owner has never reported, because `jsonb_strip_nulls` removes
the null: that assignment is byte-identical to 1.8's output.

A consumer:

- ignores an invalid, non-string, empty or longer value and keeps the assignment;
- never answers `response_invalid` because of this field;
- falls back to its configured static zone, then to the image's UTC, when the field is absent.

The field is coarse location. It is never returned by a client-facing route, never logged with its
value, and is deleted when the account is erased.
