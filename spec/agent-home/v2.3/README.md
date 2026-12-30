# `atum.agent-home/2.3`

This additive minor gives the current agent home one fenced Matrix publication lane for output that is not the answer to a ledgered invocation or routine occurrence.

The closed kinds are notice, routine_result, group_notice, task_event and task_file. The enqueue carries no operation or invocation ID. It uses the same signed executor metadata, home epoch, executor term, live lease, placement revision, pinned signer, replay ledger, drain barrier and existing Matrix outbox worker as a ledgered publication.

The client key is printable ASCII from 1 through 255 bytes. A decoded JSON event payload is 2 through 131,072 bytes and is exactly one Matrix event. Idempotency is scoped by (homeId, publicationKind, clientKey): an exact immutable replay returns the stored receipt even after drain acknowledgement; a changed replay conflicts.

Only a refused/no-event row from an older home epoch is superseded for idempotency, allowing the new epoch to use the same deterministic client key with a new outbox and Matrix transaction. Published and every other state retain the key across epochs and are never re-sent. Replay-admission refusal happens before insert and leaves no row.

Every 2.2 fixture remains byte-identical.
