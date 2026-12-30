# Audience-of-1 v4 — agent-session wire

S1b freezes the device/server session surface as `atum.agent-session/1` against protocol `0.7.5`.
The authored JSON bytes are pinned by `PINNED-SHA256`; TypeScript, Python, and Swift validators enforce
the 16 positive, 4 signing, and 38 negative fixtures and the real-byte seams.

Grant signing uses `atum.agent-grant.v1\0 || canonical_bytes`. Canonical JSON is NFC, key-sorted,
safe-integer-only UTF-8 with no BOM, duplicate keys, insignificant whitespace, or trailing newline.
The `canonical_json` object is copied verbatim from v3, and TypeScript exports the same strict
canonical-frame parser used by both packs. Human-readable text bounds count Unicode scalar values in
all three languages; command and canonical-string bounds continue to count UTF-8 bytes.
Python proves byte and signing-input parity but intentionally performs no Ed25519 verification because
the portable validator is standard-library-only. TypeScript and Swift verify the pinned fixture.

The refusal table separates structured envelopes from raised transport errors for every P6 §7.4.1
function. An approved-but-unsigned grant is an intentional authority-worker lifecycle state, not an
executable grant: consumers require the complete signature triple and refuse unsigned consumption as
`grant_unsigned`. Signed acknowledgement payloads must structurally equal their canonical strings.

The v3 host-FS and app-iframe channels already discharge every current WebView IPC surface. This pack
does not mint the untested TCC prompt candidate. P3 §11.9's local-device attachment reference is also
excluded: P6 has not named its issuer, resolver, table, lifetime, or refusal domain. No handle,
`selection_ref`, or local path is added here.
