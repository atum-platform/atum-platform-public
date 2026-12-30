# Occurrence outcome v1

`atum.occurrence-outcome/1` is the one bounded operational receipt shared by scheduled and follow-up sweep occurrences. It records stage, closed code, retryability, terminal disposition and an optional paired native job/execution identity. It never contains prompt, evidence, answer, tool argument or exception text.

The object is required only by negotiated `atum.agent-home/1.9` occurrence commits and `atum.agent-sweep/2.1` settlements. Frozen predecessor messages and historical database rows remain valid. A compatibility decoder projects old terminal fields conservatively and returns null for live rows.

Protocol release: `@atum/protocol` 0.7.59.
