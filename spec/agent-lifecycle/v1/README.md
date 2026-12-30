# `atum.agent-lifecycle/1`: phone-created cloud assistants

This frozen contract composes the existing platform agent identity, portable
definition and cloud enrollment with the existing headless Matrix controller.
It does not add a second identity system, Matrix client or execution runtime.

The phone first reads capability, then submits one stable request UUID. The
platform stores the normalized name, owner Matrix device and accepted active
cloud-disclosure version before any external user creation. A retry or app
relaunch sends only `resume` plus that UUID; it can never select a new identity,
enrollment or room.

```
GET  /api/matrix/v1/agents/lifecycle
POST /api/matrix/v1/agents/lifecycle
POST /api/matrix/v1/cloud/controller/executors/{executorId}/conversation
```

The owner POST creates or resumes, in order:

1. the existing idempotent platform/MAS agent identity;
2. a default portable definition when no definition exists;
3. the existing owner-bound cloud enrollment;
4. cloud answering placement once the enrollment is active and trusted;
5. a controller bootstrap assignment.

The authenticated controller uses the agent's existing Matrix engine to
server-read and reuse a typed private assistant room or create one. A new room
is plain, direct, invites the owner and grants both the agent and owner room
administration. The controller binds the exact room through the controller
route. The phone paints no local assistant: it waits for the platform snapshot,
the Matrix invitation and authoritative joined-room publication.

An exact accepted request replays. Reusing the UUID with different begin bytes,
binding another identity/enrollment, or reporting another room conflicts.
Controller revocation, capacity, entitlement and cloud kill switches keep their
existing authority. The response never exposes MAS subjects, sessions, tokens,
credentials, instructions or owner identifiers.

This pack describes source behavior. It does not claim migration apply,
controller deployment, a live assistant, group participation, APNs or
TestFlight acceptance.
