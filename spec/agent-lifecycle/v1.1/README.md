# `atum.agent-lifecycle/1.1`: agents created later (text amendment to `/1`)

- **Row:** agents created later (owner, 2026-10-19), slice C2. Authored on 2026-10-20 on the platform's `feat/agents-created-in-cloud` branch.
- **Base:** `atum.agent-lifecycle/1` at `spec/agent-lifecycle/v1`, pinned `3c736237454f993c750f4666e6f270de59121e1201d56f09ae33557cabedde96`. It is not edited; this directory records the amendment beside it.
- **Shapes: as written.** Every route, type, message, invariant and fixture is `/1`'s. `POST /agents` with its two keys is exactly today's operation. The phone is unaffected: it creates through `/agents/lifecycle`, which this does not touch.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A1. The request

`POST /agents` takes `{"requestId": uuid, "displayName": string}` or the same plus `"disclosureVersion": n`: `n` the cloud disclosure version the person was shown, a positive integer of at most 2147483647. Any other key, type or range is `400`.

## A2. What `disclosureVersion` does

When the cloud is on, the lifecycle capability of `/1` is `available` and its `disclosureVersion` equals `n`, the platform runs the composition of `/1` under the request's UUID, with owner device `atum-agent-create`, before it answers:

1. the agent's identity (the existing idempotent create);
2. its default definition when none exists (a client's own persona write, fenced by revision, still lands afterwards);
3. the `cloud` enrollment, bound to the request;
4. the controller's room bootstrap;
5. the answering switch to `cloud`, once the controller has made the enrollment `active` and `trusted` (later reads finish it, A5).

Creating an agent starts no trial: access is the account's trial or paid access from sign-up. Any other account, a missing `n`, the cloud off and the browser adapter all get today's Mac-run agent.

## A3. The answer

The agent entry, plus optionally `cloud_placement`:

| Value | Say | A client |
|---|---|---|
| `placed` | in the cloud | sets up no local executor, room or definition for it |
| `pending_trust` | getting ready | the same; the platform finishes the switch |
| `capacity` | no seat right now | the agent answers on the Mac, as today |
| `no_access` | none | the same |
| `consent_mismatch` | none | the same; the disclosure shown is not the active one |

Absent when `disclosureVersion` is absent, the cloud is off, or there is nothing honest to say. A consumer ignores a value it does not know and reads `answering` on `GET /agents`, not this field, to learn where the agent answers.

## A4. Repeat and refusal

A repeat of the same `requestId` resumes `/1`'s lifecycle for that UUID and answers the same agent with the placement it has reached, whatever capacity or access look like by then. A refusal after the agent exists (a seat taken in between) leaves an ordinary Mac-run agent with no enrollment; an error that is not a refusal fails the request and the same request resumes.

## A5. Retry on read

While an agent placed this way still answers `local`, every `GET /agents` read past a 20 second interval retries the answering switch once the controller has trusted its enrollment (idempotent: expected mode `local`).
