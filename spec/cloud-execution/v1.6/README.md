# `atum.cloud-execution/1.6`: one two-hour execution window

- **Row:** Cloud parity P2.4: two-hour invocation, occurrence and platform-route execution window. Authored on 2026-10-15.
- **Base:** `atum.cloud-execution/1.5` at `spec/cloud-execution/v1.5`, pinned `76579234ccfeb34aa313c576775ce0172257c3fb9306c566c4915b345fc1809e`. Every earlier contract rule remains.
- **Boundary:** contract and timing fixtures only. No SQL body, policy row, deployment or money switch is changed here.
- **Consumers:** DA invocation/occurrence/platform-route wrappers, cloud controller and desktop fallback timing.

## Frozen behavior

A successful dispatch may run for at most 7,200,000 ms on each of the three paths in
`execution-window.vectors.json`. Its model grant never outlives the task. The
short claim remains a pre-dispatch fence; a lost dispatch response remains uncertain
and is never replayed merely because the larger window exists.

The production dispatch policy's `computeSeconds` must be changed to 7,200 only in
the separately authorized serialized money operation, with its old value recorded.
Leaving it at 1,800 makes the two-hour source inert rather than inventing free compute.

## Rollout and rollback

Provider SQL is authored from the exact current wrapped bodies after all applied
predecessors. Controller and desktop consumers learn the two-hour bound before the
policy switch. Rollback restores the exact prior bodies and 1,800-second policy only
after live two-hour work has drained; it never shortens an already issued task in place.
