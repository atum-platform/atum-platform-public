# ToolAdapter v1 runtime byte pack

This frozen pack defines the narrow host-to-adapter runtime seam independently from the frozen
`atum.workspace/1` display contract. The host retains conversation, resource, version, filesystem,
identity, and grant authority. An adapter receives only opaque per-operation capabilities plus a
host-issued session generation and revision fence.

The pack freezes real canonical bytes for manifest/probe, open, one bounded command, two-stage save,
export, crash, recovery, close, and their defined failure results. Hostile vectors reject authority smuggling, executable/URL configuration, arbitrary
commands, stale structural states, malformed bytes, and noncanonical JSON. Runtime conformance adds
duplicate operation replay, stale revision/generation, out-of-order save phases, and duplicate-close
checks. The hostile runtime target is intentionally a single save-order sentinel, not a concurrency
or exhaustive fault suite.

Run from the repository root:

```bash
pnpm verify:tool-adapter-v1
pnpm tool-adapter:doctor
pnpm tool-adapter:hello
pnpm tool-adapter:conformance --target fake
pnpm tool-adapter:conformance --target hostile
```

The owner authorized one additive O2E-a re-freeze on 2026-08-15: the pack now includes the exact
engine-save callback shape plus malformed-field, key, generation, and `lastsave` vectors. Replay,
session/key staleness, and monotonic `lastsave` are stateful host-verifier obligations for the callback
bridge checkpoint; this byte pack does not claim to prove them. The pinned corpus contains 25 positive
and 25 negative frames. Future incompatible protocol changes require a new version; any further
compatible v1 re-freeze requires another explicit decision and a new pinned digest.
