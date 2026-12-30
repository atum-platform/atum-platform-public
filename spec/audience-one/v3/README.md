# Audience-of-1 S1a host/local-FS contract v3

`host-fs-contract.json` is the immutable S1a contract for the native↔web local
filesystem seam. It is an additive artifact: v1 and v2 remain byte-for-byte
unchanged and continue to govern their existing scopes.

The wire never carries a local path. Native code issues opaque handles; web code
may only return those handles through the strict `host.fs.*` messages. The app
iframe bridge is a separate channel and rejects local paths, host handles,
`host.fs.*` types, and drag-transfer messages in either direction. Its message
union is closed: `app.ready` and `host.appearance` have exact payloads and no
free-text or filesystem-derived field. This exact closed union—not heuristic
path detection—is the enforcement boundary that makes local authority
unrepresentable on the app channel.

Every frame has one canonical byte representation: UTF-8 without a BOM, NFC
Unicode scalar strings, ASCII schema keys in sorted order, no insignificant
whitespace, and safe integers in fixed decimal form. Duplicate keys and
noncanonical frames are rejected before semantic validation. Only these
canonical bytes may be hashed, signed, or byte-compared.

The workspace tool categories are also separate. `viewer` and `files` are app
artifact tools. `local_files` is a host tool whose presence is derived only from
device pairing. A paired-but-offline device keeps the tab present so the UI can
render the honest offline state.

Run from the repository root:

```bash
pnpm verify:audience-one-pack
```

That command validates the pinned artifact in TypeScript, Python, and Swift,
including four executable HT-1 derivation fixtures, and runs all 12 positive
fixtures across the byte seam in both directions. Each
far-side digest must equal the TypeScript digest, and Python/Swift must emit the
exact canonical bytes TypeScript emits—not merely an equivalent JSON object.

`PINNED-SHA256` is the SHA-256 of `host-fs-contract.json`. Any semantic change
requires a new versioned artifact; never edit this directory after merge.
