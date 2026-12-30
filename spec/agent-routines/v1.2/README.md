# `atum.agent-routines/1.2`: unsupported schedule refusal

This frozen additive pack carries every `atum.agent-routines/1.1` fixture byte-for-byte. It adds one closed refusal reason to the controller executor command result; it does not allocate a migration, alter a runtime, or create a scheduler.

## Base and verification

The exact `/1.1` digest is pinned in `contract.json.base.sha256`. Rebuild or compare this pack with `node spec/agent-routines/author-pack-1-2.mjs --check`; the contract verifier runs both independent standard-library validators.

## `unsupported_schedule`

The `/1.1` schedule type admits `interval`, but the authority activates schedule kinds on the command route one at a time (`semantics.interval_schedule.owner_route_activation`: interval waits for LA9 plus LB8 and LC7 consumer compatibility). A create or update whose schedule is structurally valid but whose kind the authority has not activated is refused as `{outcome: "refused", reason: "unsupported_schedule"}` for operation `create` or `update` only. It is not `invalid` (the request matches the contract), it is never silently dropped or rewritten into another kind, and the stored routines are untouched. The consumer reports the reason to the owner and picks a supported kind. A schedule that does not match the schedule type at all remains `error`/`invalid`.

Every other command and result form, the identity-free request rules, replay, revision fencing and the legacy gate are exactly `/1.1`. Added fixtures also give the supported-kind (`daily`) create and pause examples that the authority implements today.
