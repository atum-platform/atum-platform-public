# Matrix bridge

One headless, independently enrolled Matrix device for an assistant. The application
owns the lifetime of its Node child. Use `initializeOwnerBridge(options)` for
first boot and `startOwnerBridge(options)` to reopen a verified device. See [the options](src/api.ts) and [the admission
port](src/turn.ts). There is no listener, provider, operator login or ambient credential
source. Keep the module and its store inside the trusted service.

## Build and verify

Run under Node 24 in the Platform workspace. Use the application's Node 22 runtime
for the installed child. Install with the workspace's frozen pnpm lock. From here run

```sh
pnpm typecheck
pnpm test
node assemble.mjs "$DESKTOP_REPO" --proof
node --test test/assembly.test.mjs
node assemble.mjs "$DESKTOP_REPO"
```

The first two checks are independent of Desktop. Assembly reads the public
`atum-platform/atum-desktop` Git object at
`9214d3dbaf500fc5cf0a7f1fd8ade55a76fafae7` from a local repository, ignoring
working files. It typechecks the combined sources and bundles the SDK host queue,
error codec and SDK server through esbuild. The temporary source selection is
removed on exit. No network fetch or private overlay is part of assembly.

Public CI checks out only the selected SDK files at that commit. It compares both
production entry points byte for byte with the proof build, then confirms the
two privileged entries are absent. Run one assembly at a time per checkout. After an
interrupted build, inspect the ignored `.sdk-input` directory before removing it.

Ship only `dist/bridge.mjs` and its sibling `dist/engine-child.mjs`, with the
locked production dependency tree, WASM and notices. The optional proof build
adds an engine host and a recovery check for isolated testing. Never distribute
either entry. Production assembly removes both. Reject undeclared runtime imports.
Keep the WASM package resolved by the SDK identical to the direct dependency.

## Recovery test

Only the proof build has `owner-proof.mjs`. On an isolated server, call
`runOwnerRecoveryProof(options, owner, exercise)` after first boot. Supply
the usual attach inputs without turn admission, a required abort signal
and a current, independently observed owner user ID, device ID and fingerprint.
The sealed pin must already be complete. A mismatch stops before session
issuance. The child checks the two device keys again before the exercise.

Use the existing Desktop trust helper in the trusted test host. It owns
the signed-in owner, the encrypted recovery slot and the initializer check.
The callback gets only the assigned agent identity and scoped commands.
Verification responses require the last observed incoming request from
that exact owner device. The host must hold the same online lease and
withdraw its signal on loss of authority. The port closes with the callback
and the host waits for child exit. After any failed stop, confirm that
the process exited before reopening the store. This test cannot admit a turn.

## Integration contract

* For first boot, use a fresh, empty private directory, a new 32-byte key stored
  separately, the verified owner device and fingerprint, and a cancellation
  signal tied to the live assignment. Consume the one-time initializer from
  operator enrollment in `claimInitializer`. Keep it single-use and bound to the
  same online executor. Never reissue it on a retry. The owner must independently
  read the agent device fingerprint in `readAgentFingerprint`. Success requires
  a clean child exit and a durable completion record. An interrupted, missing
  or unverified store on an enrolled device requires recovery. This step does
  not join a room, escrow keys or enroll a second Mac.
* To reopen, supply the dedicated unsynced store, its separately held 32-byte key,
  the canonical HTTPS origin and the enrolled agent fingerprint. The store must
  already contain both Rust databases. Keep one assignment per store and one
  writer. Device enrollment, key verification, recovery, revocation and erasure
  belong to the trusted application. A missing or invalid store requires recovery.
* Supply `session` through the authenticated agent MAS flow. Bind initial issuance
  and renewal to the same executor, user, device and opaque session reference.
  Supply the unpadded base64url SHA-256 of the session ID, never the ID or a
  token, as `matrixSession`. Keep `isBound` current and call `stop()` immediately
  on loss of authority. A successful sync cannot establish authorization.
* Use `scan(since)` for bounded catch-up. Keep the application's durable cursor
  behind unresolved events, overlap scans, and never advance on a partial scan
  or error. SDK sync state alone is insufficient. Pass each candidate ID to
  `receive`. It re-reads full assistant-room state and the encrypted event,
  requires a verified owner device and accepts only ordinary unrelated text.
  There is no access to history, quoted context, groups, callbacks or attachments.
* The input is sealed before `bind`. Check the exact source, origin evidence,
  device, active placement, audience revision, readers, allowed history and
  current lease online. The origin is untrusted. Bind once across hosts using
  the authoritative event and the SHA-256 of the immutable sealed input.
  Return the server's request UUID. A fresh `bound` result contains the frozen
  binding and one in-process `unseal(requestId: string)` function. Neither
  outcome contains plaintext. A `lookup` has no function, even after a restart.
  Reconcile it against the original run and any available receipts.
* Keep the function private to the trusted launch handler. Invoke it only after
  the online launch claim commits for this request and input digest. Binding
  alone does not authorize launch. The first call consumes the function before
  any wait, including on a wrong ID or refusal. It checks the active session
  and `current(binding)`, re-reads the room, verified event and origin evidence,
  and refuses a changed binding or committed reply. Keep `current` synchronized
  with expiry, signed scope, audience, Stop and revocation throughout.
* On success the promise returns `{ sealed: Uint8Array, body: Uint8Array }`.
  Check that SHA-256 of the original input ciphertext (`sealed`) equals
  `binding.inputDigest`. The body is the exact UTF-8 text, including whitespace.
  Recheck launch authority before use. Never serialize the function, log these
  bytes or retry disclosure. A lost response or failed check requires reconciliation.
* Call `commitReply(eventId, requestId, text)` with one final text up to 40,000
  JSON-encoded bytes. The result and delivery intent share one atomic sealed
  write. Record the returned outbox and transaction UUIDs and SHA-256 of the
  exact UTF-8 text with the independent result receipt. Changed input or output
  conflicts. `pending()` lists unresolved IDs for recovery.
* Call `deliver(eventId)` independently. The trusted `publish` receiver must
  check the original committed receipt and claim this exact publication online.
  `current` must synchronously veto a stale operation, including after renewal.
  Enforce Stop, revocation and exclusivity at the receiving send boundary for
  the full operation. **Keep delivery disabled if this fence is unavailable.**
  The local check cannot cancel a request already handed to the SDK. A lost
  acknowledgement permits only verified `readResult` with matching reply bytes.
  An unknown result, session change or interrupted attempt stays unresolved.
  Record the confirmed event with the original transaction ID. Never infer
  non-delivery from an empty search or retry through a replacement session.
* Startup rejects with `bridge_start_failed`. Operation failures reject with
  `bridge_unavailable`. Withhold content and preserve progress for reconciliation.
  Log only closed fault codes. Keep returned identifiers and content private.

## Optional personal document

Omit `admission.document` by default. Install it only for a scoped, explicitly
shareable personal document with a live receiving fence covering both the media
upload and the Matrix send. The bridge has no filesystem selector or upload API.
Each request has one result slot. A document and a text reply cannot both commit.

1. Call `commitDocument(eventId, requestId)`. The trusted
   `document.resolve(binding)` reads the exact, already approved result for the
   original run. Return `{ documentId, documentSha256, recipient, text }` or
   `null`. Supply the server-issued UUID, approved lowercase SHA-256, owner
   Matrix user ID and exact UTF-8 text, under the same size limit as a reply.
   Verify the opened file's scope and revision in the host. Never recreate the
   document on a read. The sealed outbox returns only `outboxId`,
   `transactionId` and `payloadSha256`. Persist these with the document ID,
   identical document digest and original Matrix session.
2. Use the reserved executor device `ATUM_MAC_<executorId>`. The homeserver
   must deny direct sends by this device. Call `deliverDocument(eventId)`.
   The online `document.prepare(intent)` verifies the complete binding, receipt,
   document ID, digest, recipient, agent fingerprint and fixed `<documentId>.txt`
   filename. Keep `current(intent)` exact through every wait. Return `'refused'`
   to deny, or `'admit'` for the sole new upload. After checking the original
   owner event, membership and peer trust, the bridge records the attempt.
   The SDK uploads the encrypted media and prepares a Megolm event. The bridge
   seals that ciphertext in the same journal before handing it to the receiver.
3. The trusted receiver owns `document.publish(intent, payloadBase64)`. Bind
   the digest of these exact decoded bytes and the original transaction to an
   online claim. Only a separate authorized publisher may send the encrypted
   content. Return `{ outcome: 'published', publishedEvent }` after confirmation,
   otherwise `{ outcome: 'pending' }` or `{ outcome: 'refused' }`. The bridge
   verifies the event, encrypting device, filename and decrypted bytes before
   marking delivery complete and removing the sealed wire payload.
4. On reconnect, return `{ outcome: 'lookup', publishedEvent }` from prepare
   only for a confirmed event bound to the same session and transaction.
   A fresh `'resume'` decision permits only the previously sealed ciphertext
   to reach the same fenced receiver for reconciliation. It never repeats the
   media upload or authorizes a second send. Missing evidence stays pending.
   Never infer delivery from a file listing or substitute a text reply.

Run the separate [receiver exercise](../../README.md#personal-mac-admission)
to check signed Work identity, Stop, and outbox lease changes against a
disposable database. Neither an Atum ID login nor a running bridge authorizes
delivery. Provision and verify a distinct publisher device before enrollment.
A lost upload response or expired lookup can require reconciliation. An
unconfirmed result must stay pending.

New bindings preserve an origin digest or explicit absence inside the sealed
record. Older bound rows lack this evidence and remain ineligible for document
delivery. Keep this journal with a compatible reader during rollback.

## Provenance and notices

| Material | Origin and terms |
| --- | --- |
| Engine IPC, Web storage, session renewal | Extracted from Atum's headless Matrix host. Original Atum contributions follow Platform's root LICENSE and NOTICE. The original sealed-store domain separator is retained for compatibility. |
| Turn and attach adapters | Narrowed from Atum's verified owner intake, sealed turn journal and answer outbox. The turn record schema is specific to this package. No legacy journal migration is implied. |
| SDK build input | Public Desktop revision above, including shared Matrix definitions, device protocol, audience and path helpers and type-only pet definitions. Preserve Desktop LICENSE, NOTICE and applicable third-party notices. |
| Matrix JS SDK, Matrix Rust crypto WASM, fake-indexeddb | Apache-2.0. The exact IndexedDB version matters because the sealed snapshot uses transaction internals. |
| Nanostores, Zod | MIT |
| Build tools | TypeScript under Apache-2.0, esbuild and Node types under MIT |

Existing grants remain in effect. Retain the root notices, including the Nous
Research MIT notice where applicable, and all applicable direct and transitive
dependency notices with distributed artifacts.
