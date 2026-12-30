# `atum.cloud-execution/1.2`: trust for plain agent rooms, and agents edit their own instructions (text amendment to `/1.1`)

- **Row:** 0.20 shave-down §2d (owner decision D1, 2026-10-09; owner, 2026-10-10), migration 0212; A5 and A6: agents edit their own instructions (owner, 2026-10-10), migration 0213. Authored on 2026-10-10 on the platform's 0.20 branch.
- **Base:** `atum.cloud-execution/1.1` at `spec/cloud-execution/v1.1`, pinned `3a09ffd2f8b32d1bb8a5da16de8a9a1a0d65edde1ecd60b452007c9af136ab87`, which amends the merged, frozen `atum.cloud-execution/1`. Neither is edited; this directory records the amendment beside them, and `/1.1`'s A1 to A4 still apply.
- **Shapes: as written.** Every type, message, invariant, state machine and fixture is the base's. What changes is which `trust.request` bodies the platform accepts **for each enrollment kind**. The request carries no kind (the executor in the path decides it), so no schema can express the split: the base's first `trust.request` variant (`trusted` with both facts `true`) and the reject fixture `trust-trusted-without-backup.request.json` now describe the owner reader only (A3). For a cloud agent the platform accepts more than that schema allows (A1). Nothing that validates against `/1` refuses a body the owner reader may send.
- **Status:** unmerged 1.2 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A1. A cloud agent reports `trusted` without keys or a hand-off

From 0.20 an agent's chat is a plain Matrix room: the homeserver authenticates the sender, and there is no Megolm session for the agent to read. `POST /executors/{id}/trust` for an enrollment of kind `cloud` therefore accepts `{report:"trusted", crossSigned, backupReadable}` with any boolean facts, and needs no live `handoffUntil`. The controller reports the facts as they are (`false` when it holds no cross-signing or backup). The report still needs the agent's first Matrix session, the enrollment in `awaiting_trust` or `active`; otherwise `403 wrong_state`. Payload checks are unchanged: unknown keys and non-boolean facts are `400`. `recovery_needed` is unchanged.

## A2. What `trusted` means for a cloud agent

§5's "eligible" and §6.1's claim gate still read "the enrollment `active` and trusted", and a cloud agent promoted under A1 passes them. For kind `cloud`, `trust='trusted'` **no longer means** that the agent's device is cross-signed, that it can read the key backup, or that the controller holds its recovery key (§8). A consumer must not infer any of these from it. In particular a controller never withholds lease renewal or an agent tick from a trusted agent because it holds no custody record; it runs §8's restore or escrow only for an agent whose identity it already holds, and only to serve encrypted rooms.

## A3. The owner reader keeps the real rule

For kind `owner_reader` a `trusted` report still needs `crossSigned` and `backupReadable` both `true`, otherwise `400`; that is what unlocks encrypted people chats. Reading itself is not trust-gated (`cloud-owner-reader/v1` README, migration 0212): an `active` reader reads plain rooms, and `recovery_needed` still stops it.

## A4. The hand-off is unchanged

`POST /cloud/enrollments/{enrollmentId}/handoff` still opens only for an enrollment in `provisioning` or `awaiting_trust`, otherwise `403 wrong_state`. A cloud agent needs no hand-off to become `active`; an `active` owner reader gets none, so a second Mac can never rebind it and restart it. A `recovery_needed` report moves either kind back to `awaiting_trust`, where the hand-off and §8's comparison reopen.

## A5. `GET /executors/{id}/definition`: the agent's definition

An agent's instructions are its Hermes `SOUL.md`, and their one copy is the `soul` of the agent's platform definition, the record the owner's card edits (`atum.assistant-portability/1`). The controller reads it at the start of each turn and projects it into the agent's home.

- **Request:** `Authorization: Bearer <controller credential>`, `X-Atum-Controller: <controllerId>`, no query string, no body.
- **Authority:** as `GET /executors/{id}/pet`. The credential's controller holds the executor (`cloud_controller_mas_binding`, kind `cloud`), the owner is allowlisted (or the cloud is open), both MAS participants are active, the enrollment is `active` and trusted and the executor is active and unexpired (`ready` or `busy`).
- **200**, exactly `{executorId, agentPrincipal, definitionRevision, definition}`: `executorId` the path's, `agentPrincipal` the bound agent, `definitionRevision` an integer `>= 0`, and `definition` either `null` (none written yet) or exactly `{schema_version, soul, model_alias, reasoning, skills}`. Revision and definition come from one snapshot (migration 0213, `atum.cloud_controller_definition`).
- **Errors:** `400 {"error":"invalid"}` for a query string, a malformed executor or a body; `403 {"error":"matrix_403"}` for a credential that does not hold a live cloud executor (including an executor that does not exist, which it cannot tell apart); `404 {"error":"missing"}` when the bound assistant is retired or missing; `401` and `503` as every controller route (`matrix_401`, `matrix_503`). No provider or SQL text.

## A6. `PUT /executors/{id}/definition/instructions`: the agent saves its own instructions

The agent edits its instructions itself, whenever it helps or the person asks, with no confirm step, as Hermes edits `SOUL.md`. The edit lands in the same record the card shows, and applies from the next message.

- **Request:** A5's headers, no query string, `Content-Type: application/json`, exactly `{"expectedDefinitionRevision": <integer >= 0>, "soul": "<text>"}`. `soul` is non-empty after trim (JavaScript's `trim`: an empty or whitespace-only text never wipes the instructions) and at most 65,536 UTF-8 bytes, with no NUL or lone surrogate.
- **Effect:** only `definition.soul` changes; `schema_version`, `model_alias`, `reasoning`, `skills`, display name, avatar and identity revision stay byte-identical, and `definitionRevision` goes up by one. It is the owner card's own write (`atum.matrix_write_agent_definition`, 0141 as 0192 redefines it): the same validation and revision fence, and the same replay rule, so the same text at the current revision (or a retry at the revision before) is a no-op that returns the current envelope. An agent with no definition yet gets the card's defaults for a new one (`schema_version` 1, `model_alias` `nguyet-thuc`, `reasoning` `null`, no skills) with its text.
- **200:** A5's envelope after the write.
- **409** `{"error":"revision_conflict","definitionRevision":<current>}` when the definition moved since `expectedDefinitionRevision`. The card wins: the controller logs it, writes nothing, and the next turn projects the card's text.
- **Errors:** `400 {"error":"invalid"}` for any other body; otherwise A5's. A write the card's own path would also refuse for another reason (a skill bundle no longer available) is `503`; the agent keeps its home copy.

## What does not change

Every other route, shape, state machine, error, bound and fixture of the base, and every conformance duty in its §13. Rolling 0212 back sends cloud agents promoted under A1 back to `awaiting_trust`, so `/1.1`'s rule applies to them again. Rolling 0213 back removes A5 and A6; instructions an agent saved stay as ordinary card edits. The amendments are also listed in `contract.json` `amendments`.
