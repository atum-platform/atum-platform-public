# Agent sweep v2.1

`atum.agent-sweep/2.1` is an additive negotiated minor over the byte-frozen `/2` pack. Claim, dispatch, release, source snapshots, cursor authority, billing and publication are unchanged. Every settle request and settlement response additionally carries the same strict `atum.occurrence-outcome/1` receipt.

Older controllers and desktops continue to use `/2`; the platform retains that exact path. An occurrence never changes profile in flight. The outcome receipt is operational metadata only: it is excluded from result fingerprints, source snapshots, funding and publication bodies.

Protocol release: `@atum/protocol` 0.7.59.
