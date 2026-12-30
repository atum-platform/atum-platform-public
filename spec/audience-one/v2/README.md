# Audience-of-1 integration contract v2

`contract-amendment.json` is the immutable F1 amendment to the v1 F0 fixture
pack. It closes only the cross-lane gaps found during the preassembly review:
approved execution authority, server-derived provider/device routing, live
browser projection, identical companion bounds, replay identity, version-change
terminalization, and the personal-Mac milestone boundary.

The v1 artifact remains unchanged and authoritative except where v2 explicitly
amends it. Consumers validate both pins. A semantic change to either artifact
requires another versioned directory; implementation lanes must not edit v1 or
v2 in place.

Run from the repository root:

```bash
pnpm verify:audience-one-pack
```

The TypeScript, Python, and Swift validators consume the same amendment bytes
and must report five positive and seven rejection vector names. The portable CI
command runs TypeScript and Python; the macOS command adds Swift.

## Current milestone boundary

The near-term bar is a functional native app on Minh's MacBook. A documented
developer build/copy/trust step and development or ad-hoc signing are allowed
before the demo. The actual approved action must run through Atum and the native
app, not through a terminal workaround. Developer ID signing, notarization,
stapling, and clean-user/no-terminal installation are a later general-
distribution gate.

## Lane consumption

- R1 owns all server authority, provider dispatch/reconciliation, and live
  proposal/device projection.
- R2 owns browser binding to that projection and cannot retain the mock client
  on the product path.
- R3 owns real companion HTTP transport, exact bound parity, scope-aware Hermes
  execution, journal replay identity, and the functional personal-Mac artifact.
- P5R owns Andy's live durable provider seam entirely in the Andy repository.
- O1 owns the protected nonproduction Auth change only after explicit action-
  time authorization.
- I1 is assembly and acceptance only; contract redesign returns to the owning
  lane.
