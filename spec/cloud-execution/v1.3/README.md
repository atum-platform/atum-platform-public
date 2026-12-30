# `atum.cloud-execution/1.3`: one-conversation readiness on the lease and the enrollment (text amendment to `/1.2`)

- **Row:** one conversation per agent (Plan 7, migration 0209, 2026-10-08); recorded after the 0.20 controller rollback of 2026-10-11. Authored on 2026-10-11.
- **Base:** `atum.cloud-execution/1.2` at `spec/cloud-execution/v1.2`, pinned `736125daf475fd63d1b7fd50257a748d89fb4082de67645ead6daa68cfa79716`, which amends `/1.1` and through it the merged, frozen `atum.cloud-execution/1`. None of them is edited; this directory records the amendment beside them, and `/1.1`'s A1 to A4 and `/1.2`'s A1 to A6 still apply.
- **Shapes: widened in text.** Every type, message, invariant, state machine and fixture is the base's. The base's `readiness` and `enrollment` types are closed objects, so a validator built from `/1` alone refuses the two keys below; a consumer that validates these bodies must accept them as written here. Migration 0209 (2026-10-08) already serves both; this pack is the contract it lacked.
- **Status:** unmerged 1.3 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A1. `POST /lease`: an acquire may say the agent runs as one conversation

An `acquire`'s `readiness` may carry one more key, `agentConversation`. Its only accepted value is the JSON boolean `true`: the controller runs this agent as one conversation (`atum.agent-conversation/1`). Absent keeps the base meaning (no claim). `false`, `null`, a string such as `"true"`, a number, or any other key in `readiness` is `400 {"error":"invalid"}`. The Shell's controller route and `atum.cloud_controller_lease` (0209) apply the same rule, so neither admits a body the other refuses.

The key is readiness, not eligibility: §5's runtime-revision match still reads only `runtimeRevision`, `capabilities` and `definitionRevision`, and `upgrade_required` is unchanged. A renewal (an `acquire` with its `leaseToken`) may carry it like a first acquire. `release` is unchanged: exactly `operation`, `executorId`, `protocol` and `leaseToken`, and no `readiness`.

## A2. The owner's enrollment says whether the agent is ready as one conversation

`enrollment.response` and every entry of `enrollment.list.response` carry `conversationReady`, a boolean. The platform derives it; an owner request never sends it. It is `true` only for an enrollment of kind `cloud` that is `active` and trusted, whose executor holds the agent's unexpired lease, and whose latest lease attempt was made in that lease term with `readiness` carrying `agentConversation: true` (A1). The platform keeps one attempt per executor, so a later renewal without the key turns it back to `false`. It is `false` for an owner reader, and whenever the lease is absent, expired, released, held by another executor, or was taken in a term without that claim. The readiness object itself stays private to the platform; owners see only this boolean. `atum.agent-conversation/1.1` A1 reads it before a cloud-capable agent's move.

## What does not change

Every other route, shape, state machine, error, bound and fixture of the base, and every conformance duty in its §13. Rolling 0209 back makes SQL refuse the key again and drops `conversationReady` (an older desktop reads its absence as `false`), so a controller must stop sending `agentConversation` before 0209 is rolled back. The amendments are also listed in `contract.json` `amendments`.
