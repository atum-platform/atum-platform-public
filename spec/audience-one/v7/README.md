# Audience-of-1 v7 — session attach

S1d freezes the additive `atum.agent-session-attach/1` claim, heartbeat, owner-request delivery,
structured-refusal, and raised-error wire at `@atum/protocol` `0.7.7`.

- `agent-session-attach-contract.json` is the frozen UTF-8 artifact.
- `PINNED-SHA256` is the SHA-256 of those exact bytes.
- `verify-release.ts` checks the checksum-locked `@atum/protocol` 0.7.7 package artifact.
- The pack pins v6 as its predecessor and reads v4's pin separately because attach reuses v4 grant,
  state, refusal-status, and wire-error vocabulary without changing either earlier artifact.
- TypeScript, Python, and Swift validators execute every positive and negative vector.
- `seam.ts` carries canonical real bytes in both directions, including Vietnamese owner text, and
  exercises duplicate-key, BOM, fractional-integer, and wrong-profile frames.

Never edit a frozen v4, v5, v6, or v7 artifact in place. A later change advances the version and pin.
