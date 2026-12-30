# `atum.cloud-execution/1.7`: H-M managed-model grant handoff

- **Row:** H-M / CP-P3a managed-model grant and consumer handoff. Authored on 2026-10-15.
- **Base:** `atum.cloud-execution/1.6` at `spec/cloud-execution/v1.6`, pinned `de93308de74d7e8c7a7415242fa8a6a3203bef509f313775372a72fba4694329`.
- **Sibling provider contract:** `atum.model-choice/1.1`, pin `e43a2ff807eba0b5d60fe2a5718b94f5234189c211915275126b01f37569036e`.
- **Boundary:** provider/consumer contract and fixtures only. It activates no alias, route, model call, migration or deployment.

## Controller receipt

The controller consumes `managed.dispatch.response`; it must stop requiring
`aliases[0] === "default"` on chat, task and occurrence paths. It verifies the
singleton alias/model pair, effort, policy digest, input/output budgets, max-turn
hold, funding, expiry and reservation ceiling before admitting the opaque token.
The executor and broker receive that exact alias and effort. No endpoint,
credential, connection or arbitrary reasoning object crosses this wire.

An absent saved choice is internal alias `default`, logical model
`nguyet-thuc`, medium effort. Explicit Luna is alias/model `nguyet-thuc`.
The desktop/mobile owner client consumes `atum.model-choice/1.1`: resolve its
owner-private account data, PUT once at startup and after every change, and use
GET/revision/policy fencing on conflict. Production currently has no saved rows;
that is a default state, not evidence that synchronization is implemented.

## Conversation identity

The map digest `53c77b31…6d4e03`, not selected alias or numeric budget, is the
compatibility input. Apply each selected context/output limit before its call.
The large→small→large vector compresses at the small boundary, preserves one
session identity and records zero reseeds.

## Activation and rollback

Activation order is consumer-compatible controller → compatible gateway → DA
alias policy → Shell owner routes → desktop/mobile startup PUT. Turning the Shell
flag off does not roll back DA. Rollback first returns DA aliases to
`["default"]`, drains non-default grants and keeps saved preferences; the 0226
down migration still refuses to discard accepted preference/replay state.

Cloud ChatGPT subscriptions remain local-only and are absent from every grant.
