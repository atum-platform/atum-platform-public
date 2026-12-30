# `atum.agent-home/2.1`

This additive minor makes the single v2 placement record portable: its one writable home is either
the cloud or one exact Mac `deviceServiceId`. The platform owns placement, policy and time. Short
executor leases sit below `homeEpoch`; checkpoint commits advance `placementRevision` and the
selected generation, while only an authority-changing move advances `homeEpoch`.

Manual, automatic, sleep and idle-return moves share one idempotent CAS state machine. Manual intent
may supersede any uncommitted move, including re-targeting another manual move. A commit clears
`activeMove`; the committed request remains immutable history for exact idempotent replay, while a
request at the later committed epoch and revision starts a fresh move. Stale epochs remain refused.
Aborted and superseded moves also permit a fresh request. Sleep hand-off is best-effort: timeout or unreachable source
aborts it before the ordinary slow rule can start. Automatic requests carry durable ledger references and
platform-timed unreachable evidence. Takeover delay begins at the later of last readiness or the epoch's
commit, so a newly moved home cannot bounce immediately. An asleep/wakeable home gets one wake attempt
bound to the current unreachable episode and a one-sweep grace period; an old episode's attempt does
not count. Automatic move admission applies the same power-state and wake rule. Local clocks and visible
replies are not authority.

Encrypted portable checkpoints contain memory, skills, non-secret config, routine definitions and portable app
data under a closed, category-specific relative path grammar. NFC Unicode names and spaces are admitted.
Regular files only are admitted; absolute or parent paths, control characters and symlink traversal are
rejected. Exact name/extension rules exclude browser stores, credential/key material, SQLite files and
sidecars; excluded trees include browser profiles, `node_modules`, package trees and `workspace/`.
Names merely containing words such as `secret` or `token`, `package.json`, lockfiles and ordinary
`config/` subdirectories remain portable. Capture skips excluded candidates and records only category,
reason code, count and a path hash; it never records the sensitive name. A manifest that lists an
excluded path is invalid, and `credentialMaterialIncluded` is always false.
Writers quiesce, SQLite is copied with its backup API, stable files are staged, upload bytes are
verified and only then may a current-epoch CAS select the monotonic generation. Failure leaves the
previous generation selected.

Every work admission, checkpoint, connector/device effect and Matrix publication carries the exact
owner, agent, home epoch, executor term, platform-trusted lease id/expiry and invocation/job identity.
The signer and pinned key must match the current placement: cloud workload only for cloud, or a Mac
executor key bound to the exact `deviceServiceId`. Mac rotation is signed by the previous pinned key,
increments its key epoch once, installs a distinct key and obeys the two-hour signed-message bound.
Every lease renewal has a new `leaseId`, so admission intentionally requires an exact match to the
platform-trusted expiry.
Matrix sends pass through the
authority-enforcing relay/outbox serialized with moves. A returning stale home is quarantined; it is
never auto-promoted or merged. Only an explicit reviewed import creates a new generation.

Erase covers every home's checkpoints, snapshots and quarantine copies. Offline Macs remain pending
deletion under a durable tombstone, and an erased home cannot be restored. Browser sessions remain
excluded from restore. A tombstone refuses every later checkpoint, import, return or restore for its
`homeId`, regardless of an epoch declared by the caller; re-creating an agent allocates a new `homeId`.
Offline erase receipts use the erase request's own fence, and both complete and pending receipts report
every requested location as erased or pending. For complete receipts the location records equal the
covered set. The v2 import-once lineage and every v2 fixture remain
byte-identical. `home.placement.update` and `home.mount.request` remain cloud-only; the widened portable
authority is `home.placement.record`.
