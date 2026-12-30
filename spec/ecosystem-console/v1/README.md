# Ecosystem console observability contract v1

This frozen WS8a pack defines the only structured event envelope authorized by the first execution
phase of `docs/ATUM-ECOSYSTEM-CONSOLE-PLAN.md`.

The envelope contains stable operational facts, a canonical correlation key, bounded authority
labels, and a normalized top frame. It contains no message, prompt, memory, provider output,
command, file content, arbitrary URL, user identity, credential, raw stack, exception text, or
arbitrary context. Stable codes, services, route templates, operations, authority labels, and top
frames must also be registered in the frozen pack; accepting a regex-shaped caller string does not
register it. Trusted app, environment, release, receipt time, fingerprint, and time bucket remain
server-derived and are deliberately absent from caller-controlled bytes.

The 8 KiB limit is a pre-parse transport bound. The validator proves it with an otherwise-valid
event padded beyond the limit, independently of the tighter per-field bounds.

Correlation has exactly two sources:

- `turn`: copy the canonical `turn_id` exactly when a Turn exists;
- `request`: the receiving authority mints a new `request_id` when no Turn exists.

The strict object validator applies to the post-authority sink envelope. A transport-time caller may
propagate a canonical Turn correlation but must omit `source: "request"`; shape validation cannot
prove who minted a UUID, so the receiving boundary owns that check and minting step.

This pack does not create a reporter endpoint, credential scope, database record, migration,
console route, deployment, or message-read authority. Those remain behind the hosted Wave-1 gate.

Verify from the repository root:

```bash
pnpm verify:ecosystem-console-contract
```

`PINNED-SHA256` is the SHA-256 of `observability-contract.json`. Never edit this frozen v1 artifact
after merge; amend it with a later version.
