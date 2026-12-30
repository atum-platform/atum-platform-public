# Native owner controls for `atum.awareness/1`

Additive `atum.awareness-controls/1`; the frozen awareness and cloud-execution
packs remain unchanged. A single mutable account-data inclusion snapshot is not
safe: concurrent devices can overwrite an unseen exclusion. Owner intent instead
lives in an append-only encrypted Matrix room, one owner user and no other members,
with immutable `m.room.create.type = io.atum.awareness.controls.v1`, owner creator,
Megolm encryption, and joined history visibility. The owner's account data
`io.atum.awareness.controls` contains exactly `{v:1,roomId}`. Only the native human
SDK prepares this room and writes commands. A reader never sends or joins.

Encrypted `io.atum.awareness.control.v1` messages are exact typed commands:
`{v:1,id:<uuid>,action:"include",source:<awareness source>,included:<boolean>}`
or `{v:1,id:<uuid>,action:"withdraw",scope:<awareness withdrawal scope>,
reason:"forget"|"delete"|"account_deleted"}`. The event sender must be the
authenticated owner, never a model-supplied author. Account deletion requires
account scope. The UUID is an idempotency key, not authority. Commands are applied
in the room's server pagination order, not by timestamp; same-ID different-body
replays are refused. Native send uses a stable transaction ID derived from it.

Before any new source ingestion, the reader reads and validates the current room
reference, full immutable room state and the complete control history back to its
creation. Missing keys, malformed owner commands, pagination gaps, foreign members
or reference replacement keep ingestion paused. The first observed reference is
durable and cannot be replaced by an empty room to erase control history. Applied
control IDs and permanent suppression/epochs survive restart and restore. An
unknown control receipt is replayed before newer content; replay never clears a
withdrawal. A native owner control acknowledgement means Matrix accepted the
encrypted command; managed suppression remains pending until its durable receipt.

The standard account-wide Google fence and each revision's provenance remain
independent mandatory checks. Tokens, keys and plaintext never cross the reader's
health port. This extension supplies intent transport, not source visibility,
audience authority, retrieval, model execution or publication powers.
