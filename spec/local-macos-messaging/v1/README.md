# Local macOS hosted messaging contract v1

This frozen pack is the executable source contract between the Atum Electron desktop messaging
engine and the existing hosted Atum platform. It defines bearer authentication, desktop routes,
message mutation idempotency, cursor/backfill, realtime hints, drafts/cache ownership, media, search,
read state, failure recovery, and the additive database/storage work required after migration `0045`.

It deliberately allocates no migration number and performs no hosted mutation. WS0/F0 must allocate
an exact number above `0045`; WS9 then implements the change. The contract does not authorize a
client to write identity, authorship, provenance, status, timestamps, verification, ownership, or
storage paths.

Run:

```bash
node scripts/verify-local-macos-messaging-contract.mjs
node --test scripts/verify-local-macos-messaging-contract.test.mjs
```

`PINNED-SHA256` covers every regular file in this directory except itself. Paths and bytes are hashed
in lexical order, so an undocumented fixture or contract edit fails validation.
