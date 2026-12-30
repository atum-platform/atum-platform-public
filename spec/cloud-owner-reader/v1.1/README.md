# Owner reader: open to every owner (additive note over `atum.cloud-owner-reader/1`)

- **Row:** the morning brief for everyone (owner, 2026-10-20: "hoi tham seed on by default for everyone - read emails,
  calendar, Atum chats with everyone else (including bots) etc., put into a 8am morning briefing"). Standing approval
  2026-10-19. Authored 2026-10-20 on `feat/routines-controller-commands`, before the Shell change (DR-3).
- **Status:** frozen when merged; never edited after. An amendment is a new version directory. Contract text only: no
  request or response byte of `spec/cloud-owner-reader/v1`, `spec/cloud-owner-reader-verification/v1`, `spec/cloud-execution/v1*`
  or `spec/awareness/v1` changes.

## What changes

`spec/cloud-owner-reader/v1` did not say who may hold an owner reader; the Shell answered "only owners listed in
`ATUM_MATRIX_CLOUD_OWNERS`" (the allowlist of the 2026-10-04 owner-only launch). From this version the answer is the cloud's
own switch: **an owner reader (`kind: owner_reader`) is available to every owner whenever `ATUM_MATRIX_CLOUD_ENABLED` is
`true`**, on the owner enrollment and verification routes, the controller reader route (`.../executors/{id}/reader`), the
controller executor gate and its assignment filter. `ATUM_MATRIX_CLOUD_ENABLED=false` still closes all of them for everyone.
The Shell no longer reads `ATUM_MATRIX_CLOUD_OWNERS`.

## What does not change

- Everything the v1 note requires still holds, per owner and in the current transaction: the live MAS human participant,
  the current controller credential, exact enrollment kind/owner/device, consent and disclosure, session expiry and effective
  cloud access. Opening the gate creates no enrollment and grants no credential: an owner (or a sign-up helper, which this
  note does not add) must still create the reader and have it report a first session.
- **Read-only.** A reader reads, never sends, never leases, invokes, tasks or models (v1 §authorization). A false
  `readAllowed` never admits ingestion. `validUntil` stays at most five seconds ahead.
- **Plain rooms need no key.** A reader reads unencrypted rooms as soon as it is active. Encrypted rooms stay unreadable to it
  until real cross-signing and a readable key backup are reported (`cloud-owner-reader-verification/1`). Encryption is an
  option the owner turns on per room, not the default of a person chat: an encrypted room is therefore summarized from
  sync metadata only (who and how many unread), never from content.
- The owner reader is still used for exactly one purpose by the brief: the awareness `background_private` retrieve of the
  owner's own joined rooms (`spec/awareness/v1`: audience has no path to publish). Shared rooms never receive text derived
  from it.

## Operations

Back out with `ATUM_MATRIX_CLOUD_ENABLED=false` and a prebuilt redeploy. Nothing is stored by this change: existing reader
enrollments, receipts and keys are untouched.
