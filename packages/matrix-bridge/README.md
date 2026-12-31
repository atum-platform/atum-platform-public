# Matrix bridge

One headless, independently enrolled Matrix device for an assistant. The application
owns the lifetime of its Node child. The only application export is
`startOwnerBridge(options)`. See [the options](src/api.ts) and [the admission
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
`3a08112504e35f041bf6bff9fa65380f59cc5754` from a local repository, ignoring
working files. It typechecks the combined sources and bundles the SDK host queue,
error codec and SDK server through esbuild. The temporary source selection is
removed on exit. No network fetch or private overlay is part of assembly.

Public CI checks out only the selected SDK files at that commit. It compares both
production entry points byte for byte with the proof build, then confirms the
privileged host is absent. Run one assembly at a time per checkout. After an
interrupted build, inspect the ignored `.sdk-input` directory before removing it.

Ship only `dist/bridge.mjs` and its sibling `dist/engine-child.mjs`, with the
locked production dependency tree, WASM and notices. The optional proof build
adds a privileged engine host for isolated testing. Never distribute that entry.
The production assembly removes it. Fail the build on undeclared runtime imports.
Keep the WASM package resolved by the SDK identical to the direct dependency.

## Integration contract

* Supply a dedicated, unsynced private store, its separately held 32-byte key,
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
  Return the server's request UUID. Only `bound` exposes text. A repeated
  request returns `lookup` with available receipts. Reconcile it against the
  original run. Launch and its admission are separate application operations.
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
