# atum.company-ai/2.1 — durable catch-up batches and poison disposition

Frozen focused additive minor over native /2. No native dispatch/grant/home
message changes. Adds controller POST /api/matrix/v1/cloud/controller/company-ai/intake-batch
selected by Atum-Company-Wire: 2.1; P4 proposes 0427, I0 consumes. Keep existing
opaque Matrix pagination, acknowledged checkpoints and sealed pending-page journal
from the reviewed intake fix. Do not parse/compare tokens as timestamps.

One catch-up batch per exact thread admits ONE pending native turn, retaining all
triggerEventIds and the acknowledged from/through range. A batch never combines
rooms/threads. batchId is stable host-generated identity; SQL additionally dedupes
executor/room/thread/range and the canonical verified triggers across hosts and
restarts, so another random UUID cannot admit paid duplicates. Verify every event
is real, addressed to this CoS, current, and in this thread/audience. Same batch
with changed payload/hash conflicts; duplicate returns the original task and all
triggers. A batch's sealedPageRef/hash is durable before admission, contains no
bearer credentials, and is authority-protected private intake state.

Advance the Matrix acknowledged checkpoint only after every input in the sealed
page is durably admitted, retained for continuation, ignored by a verified policy,
or terminally disposed. Admission/outbox/replay and range dedupe are atomic.
Crash before/after acknowledgement cannot lose triggers or pay twice. A 500-ID
vector bound means explicitly split/continue oversized context/pages; never drop
remaining IDs or imply the checkpoint covers them. Seed collected history in one
native session turn addressing outstanding thread state. New live inputs use
peer steering/queue semantics; never mutate an already dispatched batch/prompt.

Deterministically unprocessable inputs alone consume a durable poison budget:
5 attempts OR 15 minutes, whichever comes first. Before that threshold retain
pending/checkpoint state and existing retry behavior. On exhaustion, emit one
idempotent final notice to the addressed thread using the durable disposition
operation ID, or record a body-free authority_prevented terminal disposition if
current rights block it. Never post elsewhere. The disposition may be recorded
without the malformed/private body. Retryable 503/rate-limit/session rotation/
network faults retain checkpoint and increment poison by ZERO; they cannot be
acknowledged as poison/lost input. Ordinary valid native task failures follow
peer effects recovery, not the poison budget.

The poison terminal shape encodes the exact threshold; premature terminal and
transient-as-poison vectors reject. Equality of timestamps is irrelevant to
ordering. Acceptance requires actual Matrix multi-page downtime catch-up, one
pending task/thread, all triggers retained across restart/hosts, explicit
continuation, deterministic poison notice once, transient retries without cursor
loss, and no stale-mention paid run storm. No delta streaming in this contract.

`intake-batch.exchange` is a conformance-only request/response pair, never a
route payload. Both language validators enforce batch ID, exact thread, ALL
trigger IDs and acknowledged-through token equality; dropped-trigger and changed
range vectors reject. Deterministic pre-threshold retries explicitly retain
checkpoint state and increment poison by one.
