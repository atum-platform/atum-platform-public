# `atum.agent-routines/1`: owner-managed assistant routines

This frozen contract lets an owner create and manage an assistant's scheduled
work from a phone without exposing or accepting a cron string. The platform
owns the definition, timezone, compare-and-set revision and idempotent request
receipt. The existing cloud controller remains the sole scheduler and Hermes
remains the turn executor.

Supported schedules are one-time instants, daily local time, selected ISO
weekdays, and monthly day 1–28. Every recurring routine stores an IANA timezone;
the platform computes its next UTC instant with PostgreSQL timezone rules. A
routine has a title, private instruction, enabled state and notification choice.

## Owner routes

```
GET  /api/matrix/v1/agents/{assistantId}/routines
POST /api/matrix/v1/agents/{assistantId}/routines
GET  /api/matrix/v1/agents/{assistantId}/routines/{routineId}/runs
```

Create, full-replacement update, Run now and delete all carry a stable request
UUID. Updates/actions also carry the current revision. Pause and resume are
ordinary full-replacement updates with `enabled: false` or `true`; resuming must
produce a future occurrence. An exact accepted request replays its result. The
same request UUID with different bytes conflicts.

## Controller route

```
GET /api/matrix/v1/cloud/controller/executors/{executorId}/routines
```

The controller receives only due scheduling material for its authenticated
agent. A claim advances the platform routine atomically. A definition edit or
pause after claim revokes the old occurrence before dispatch and before funds
are reserved. The claimed prompt is sealed in controller-local agent state so a
restart cannot substitute new instructions under the old definition digest.

Before platform routines are writable or executable, the authenticated
controller reports the current home generation's legacy schedule inventory.
`unknown` or a nonempty inventory keeps Hermes home schedules authoritative;
only an observed empty inventory (`clear`) admits platform routines. A later
home generation containing a legacy job immediately suppresses the external
feed. This is the safety gate for coexistence; importing nonempty legacy jobs is
a separate receipt-bearing migration.

`notifications: false` still posts the authenticated result to the assistant
chat, but as a non-notifying Matrix notice. iOS notification permission remains
separate and can only further restrict delivery.

Limits: 64 routines per assistant, 120 Unicode scalars for title, 20,000
Unicode scalars and 65,536 UTF-8 bytes for instruction, 20 recent runs, and no
client-supplied owner, principal,
credential, provider, raw cron or occurrence state.

The pack describes source behavior. It does not claim migration apply,
deployment, a live scheduled turn or APNs delivery.
