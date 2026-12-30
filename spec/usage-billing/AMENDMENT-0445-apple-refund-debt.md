# Usage billing runtime amendment: Apple refund debt (0445, 2026-11-11)

This note sits beside the frozen `atum.usage-billing/1` pack and is not an input to it: `author-pack.mjs` builds `v1/README.md` from `readme-1.md` only, so v1 and its `PINNED-SHA256` stay byte-identical.

The frozen v1 pack remains unchanged. Migration 0445 adds an exception to its
ordinary insufficient-funds/shortfall path: if net available is already negative
because of an Apple refund, `ledger.charge_usage` raises
`ledger_insufficient_protons` before calculating a charge or recording any usage
line (including an unfunded/shortfall line). A future storage/email metering caller
must handle this refusal explicitly; it cannot assume every invocation records a
shortfall that standing/suspension can consume. Zero or positive availability keeps
the existing partial/unfunded behavior. Existing hold settlement may still complete
while in debt because only already-reserved funds move. See
[refund operations](../../docs/operations/apple-refund-clawback.md).
