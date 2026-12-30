# Native sweep recovery v1 — protocol 0.7.70

POST the strict recovery request to the existing authenticated executor `/sweeps` route.
`armId` is the admission request ID; null discovers the agent's active admitted arm
when local journals are absent. Caller-supplied agent, owner, home or epoch fields
are rejected. Current controller credentials, executor and lease determine identity.
The arm's recorded home ID and epoch must equal the active cloud placement.

`recovery: null` means no recorded admission (including an owned arm not admitted).
A foreign/unknown explicit arm is not readable. Recovery returns the exact original
admission, immutable job/arm binding, current occurrence dispatch state, and effective
`expiresAt`. Only `claimed` occurrences adopt the current lease/executor and can proceed
to the existing queue/dispatch path. `dispatched`, `completed`, and `skipped` never
readmit or requeue. Repeated recovery does not reserve or charge budget. Existing
source, settings, activity and budget gates remain authoritative at dispatch.

The recovery record is captured atomically with admission. It does not reconstruct
admissions predating migration 0382; migration refuses an older active native admission
until it has been drained. N6 activation must remain off until this migration
and the controller are assembled. Rollback refuses retained admission evidence.
