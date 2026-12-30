# Daily model spending policy

From platform migration 0564, a missing or unset personal daily model cap is unlimited. The
model-choice wire still uses `dailyCap.dailyProtons: 0` for unlimited, with spend state
`normal` and notice `none`. Spend continues to accumulate in the snapshot. A positive value,
including 200,000, is a configured cap. The owner can write zero to clear it. Existing write
revisions and immutable responses to previously recorded request IDs keep their original meaning.

Company funding uses nullable company and requester daily limits. NULL means unlimited for that
dimension. Configured company, requester and private CoS member limits continue to govern the
applicable shared daily budget. The native company route reserves the per-turn budget against
configured daily caps because its gateway usage counter is cumulative per key. The reservation
counts through the end of the funding day. Billing still settles actual usage.

Read these semantics with the frozen [model-choice packs](v1.8/) and
[company funding contract](../company-funding/v2/). The wire profiles and older fixture bytes keep
their published versions. Per-task and wallet constraints still apply.
