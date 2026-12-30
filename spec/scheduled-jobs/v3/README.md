# Native sweep projection (protocol 0.7.69)

Additive strict extension `atum.managed-sweep-extension/1` within existing
`atum.controller-jobs/2` and `atum.controller-job-fire/1`. Routine extension
and APIs are unchanged. See `fixtures/sweep.snapshot.json` for exact JSON.

Activation is an explicit POST to `/api/matrix/v1/cloud/controller/executors/{executorId}/jobs/reconcile`:

```json
{"profile":"atum.controller-job-reconcile/2","operation":"reconcile","leaseToken":"<current executor lease UUID>"}
```

The `/1` reconcile does not activate sweeps. `/2` first validates N5's lease,
controller authority and clear legacy routine inventory, then atomically activates
that agent and projects its existing sweep state. There is no global activation.

The job ID is `as_<agent UUID without hyphens>`. It is NOT an occurrence schedule
ID. Definitions retain immutable revision/digest identity; due/warm-up changes
produce new definitions. Historical definitions remain resolvable through the
existing `jobs/resolve` route. Runtime `scheduledNextRunAt` is the earliest of
normal and warm-up due; `manualRunAt` is null; `nextTrigger` is `scheduled`.
All timestamps are integer epoch milliseconds. The full policy projection lives
in `atumExtension.sweep`; the native interval schedule is descriptive and must
not start a second ticker. Existing sweep policy owns warm-up taper, quiet-hour
admission and all next-due advancement.

N6b claims the existing durable arm with `jobs/fire`:

```json
{"profile":"atum.controller-job-fire/1","operation":"claim","leaseToken":"<lease UUID>"}
```

Branch on `fire.atumExtension.source.kind`. For `sweep`, call the EXISTING
`/api/matrix/v1/cloud/controller/executors/{executorId}/sweeps` route:

```json
{
  "profile":"atum.agent-sweep/2.1",
  "operation":"claim",
  "requestId":"<fire.arm.armId>",
  "leaseToken":"<same executor lease UUID>",
  "activity":{
    "lastOwnerEvent":null,"lastDialogueAt":null,
    "busy":false,"pendingWork":false,"pendingApproval":false,"typing":false
  }
}
```

Use actual activity, preserving the exact request for ambiguous-response retries.
Existing sweep fingerprints reject same-ID/different-body retries. Source
admission remains Shell-owned. Existing `/1.1` and `/2` claim profiles also work.
Non-activated agents continue their existing producer. Activated agents reject
new claims without a current claimed sweep arm; old occurrence request retries,
dispatch, release and settlement remain recoverable. Superseded arms are rejected.
A defer leaves the arm reclaimable; honor `notBefore` and refresh jobs when due
normalization changes the current pointer. Successful admission atomically marks
the arm fired and links its original occurrence. **Do not send `jobs/fire complete`
for sweeps, and do not send them to generic `/occurrences`.**

N6d consumes the unchanged sweep claim response: `occurrenceId`,
`occurrenceAt`, `effectiveDueAt`, `occurrenceKind`, optional `warmupNudgeIndex`,
policy and source admission/cursor fields for the selected sweep profile.
Consume the admitted occurrence through the existing cloud queue `take` operation
before dispatch. Use existing sweep dispatch/settle/release operations and authorization/budget
objects. Actual occurrence identity stays `sys_followup_sweep_v1`, its policy
`definition_digest`, existing kinds and source/budget state. The native job digest
is only a definition/arm resolver identity; never substitute it into a sweep receipt.
The extension requests host-owned `atum.native-sweep/1` execution (N6c/N6d),
not generic prompt execution. N6a does not implement that execution profile.

Migration rollback refuses to delete linked native sweep occurrence evidence.
Before activation, rollback removes the projection and restores N5 and legacy
admission functions; the harness proves rollback and reapply.
