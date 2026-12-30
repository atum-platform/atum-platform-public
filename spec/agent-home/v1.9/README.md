# Agent home v1.9

`atum.agent-home/1.9` is an additive occurrence-commit minor over `/1.8`. Delivered and silent occurrence commits may carry the required strict `atum.occurrence-outcome/1` object; ordinary invocation commits are unchanged. Platform persistence is atomic with the existing occurrence completion, optional home advance and outbox decision.

The old delivered/silent variants remain valid for old controllers. Historical rows keep a nullable receipt and decode through the shared compatibility decoder.

Protocol release: `@atum/protocol` 0.7.59.
