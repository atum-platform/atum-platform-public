# `atum.cloud-execution/1.8`: H-G protected Google grant

- **Row:** H-G / CP-P4 protected Google routing for canonical Main. Authored on 2026-10-15.
- **Base:** `atum.cloud-execution/1.7` at `spec/cloud-execution/v1.7`, pinned `103c5c99e2633cf63647dee9ba6382e19e112acf4a50ce9a5b7afdbc2faaadc8`.
- **Google dependency:** `atum.google-connection/1`, pin `b67d404ef06dc49b4920c71be82923e433b629889db5944beb082729f730136d`.
- **Boundary:** contract and synthetic fixtures only. No OAuth flow, token mint, alias activation, route, migration or provider call is included.

## Conservative Main-only rule

Until P-D12 is approved, only canonical Main may receive Google tools. When its
account connection is ready—or its one-way latch already exists—DA starts the
turn with one `google-protected` alias. It never widens the H-M singleton into
an arbitrary set and never sends a first Google read to an ordinary managed
model. The saved H-M choice remains stored for a future policy change, but it is
inactive and the owner surfaces `google_protected_only`.

Disconnect removes the connection but not the latch, so later turns remain on
the reviewed protected route. Other agents are `not_eligible`, not silently
latched or given Google credentials.

## Closed environment

The four entries in `google-sandbox-env.vectors.json` are the complete optional
Google environment. Only the short-lived access credential is memory-only; no
refresh credential enters the controller or sandbox. A latched sandbox refuses
broad egress tools. No cloud ChatGPT credential or subscription path is added.

## Consumer and rollback order

Controller, Hermes fence and desktop/mobile status consumers must accept this
contract before the provider turns on token minting. Rollback closes connect and
token routes while retaining the latch and the documented local Desktop-client
fallback; it never restores ordinary model routing to a latched agent.
