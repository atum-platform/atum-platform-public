# `atum.cloud-answering/1.1`: text amendment to `atum.cloud-answering/1` (no wire change)

- **Row:** 0.20 shave-down §2d (owner decision D1, 2026-10-09; owner, 2026-10-10). Authored on 2026-10-10 on the platform's 0.20 branch.
- **Base:** `atum.cloud-answering/1` at `spec/cloud-answering/v1`, pinned `624a22f41ab6f9ba6650bfc78c4fce93725e40fc6e910ecd07edd9b85c1b56ed`. That pack is merged and frozen and is not edited; this directory records its amendment beside it.
- **Wire: unchanged.** The origin assertion, its signing input, `assertionHash`, request digest v2 and every fixture are the base's. Whatever conforms to `/1` conforms to `/1.1`; the vendored copy and its pin need no re-pin.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A1. §3.2 in an unencrypted agent room

From 0.20 an agent's chat is a plain Matrix room: the homeserver authenticates the sender, and there is no Megolm session, sending device or device fingerprint to compare. When the controller's own Matrix client read the owner's message as a plain `m.room.message` (never a claim inside the message), origin verification skips exactly three steps: the sender-verified check, the device match and the fingerprint match. The reader reports such a message as verified, with the stand-in sending device `unencrypted`.

Everything else in §3.2 still applies: the registry binding of the assertion's device service to the owner, the ES256 signature over `atum.origin.v1\u0000` and the canonical assertion, the request digest v2 over the whole content, the ±300 s window and the single-use nonce. The Mac also keeps its own log of the events it sent, so an assertion copied onto another event is refused `origin_not_mine` there.

No downgrade: a plaintext event inside an encrypted room is still refused, and an encrypted message is verified exactly as `/1` says.

## What does not change

Everything else in the base: §3.1 answering mode and fences, every route, shape, parameter, state machine, error and fixture, and the reserved migration numbers. The amendment is also listed in `contract.json` `amendments`.
