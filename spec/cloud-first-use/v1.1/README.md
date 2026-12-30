# `atum.cloud-first-use/1.1`: cloud at sign-up (text amendment to `/1`)

- **Row:** cloud at sign-up (owner, 2026-10-19), migration 0246. Authored on 2026-10-19 on the platform's `feat/cloud-at-signup` branch.
- **Base:** `atum.cloud-first-use/1` at `spec/cloud-first-use/v1`, pinned `507c5b459e622b6f9faa786912b62fb8e7aae3cd46c0fbf31eb61a73f6fb63d2`. It is not edited; this directory records the amendment beside it.
- **Shapes: as written.** Every type, message, invariant, state machine and fixture is the base's. `POST /assistant` with `{}` is exactly today's operation and `bootstrap.response` is its only response. The base's agent entry already allows additional keys, so a row with `cloud_signup` validates against `/1`.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A1. The request

`POST /assistant` takes `{}` or `{"disclosureVersion": n}`: `n` the cloud disclosure version the person was shown, a positive integer of at most 2147483647. Any other key, type or range is `400`. The response is `bootstrap.response`, never extended.

## A2. What `{disclosureVersion}` does

After provisioning and the starter grant, and only for the owner's default agent while it answers `local` and has never had an executor (a Mac that is already set up is left alone), the platform:

1. accepts the open trial when `n` equals `trial.terms.disclosureVersion` of the same `GET /cloud/status` read (A3), or does nothing when access is already trial or paid;
2. writes the agent's platform definition (the primary assistant's own persona under the name it goes by — the desktop's exact bytes — and the model policy's own alias) only when none exists;
3. creates the `cloud` enrollment and lets the controller create the agent's room;
4. when the controller has made the enrollment `active` and `trusted`, switches the agent's answering to `cloud`.

Each step is idempotent under the same request, none can fail provisioning, and a refusal leaves the agent answering on the Mac.

## A3. Consent

The disclosure the person saw must be the one on offer. A different version accepts nothing and creates nothing: the outcome is `consent_mismatch` and the account keeps working Mac-first. A read, an older request or the absence of `disclosureVersion` never implies consent.

## A4. The outcome on the agent's row

`GET /agents`: the default agent's row may carry `cloud_signup`, one of `placed`, `pending_trust`, `capacity`, `no_offer`, `consent_mismatch`.

| Value | Say | Meaning |
|---|---|---|
| `placed` | your assistant is in the cloud | the switch landed (the row then answers `cloud`) |
| `pending_trust` | getting ready | the enrollment exists; the controller has not trusted it yet |
| `capacity` | no seat right now | the controller is full; retried by a later sign-in |
| `no_offer` | none | there is no trial to start (no open offer, declined, used or not startable) |
| `consent_mismatch` | none | the disclosure shown was not the one on offer, or consent was refused |

The field appears only while the agent answers `local` and the platform has an answer; it is best effort and absent otherwise. A consumer ignores a value it does not know, and reads `answering`, not this field, to learn where the agent answers.

## A5. Retry

While the default agent answers `local` and a sign-up is waiting, every `GET /agents` read past a 20 second interval retries the answering switch (idempotent: expected mode `local`), so a phone that only waits gets the cloud assistant without relaunching.
