# Atum cloud execution 2.3

DR-3 uses native Hermes Bot Screen. Older frozen packs remain available to their existing consumers.

Open a WebSocket on `/v1/display` without query parameters. Send a single text JSON request as the first frame.
The Matrix/MAS access token authenticates a human account and its Matrix device through the homeserver.
The controller resolves the agent, computer and runtime from the authoritative binding.
A company role grants no permission. Access tokens, tickets and RFB bytes are excluded from logs.

- `open/watch` calls `display.observe`. Pass the returned `sessionId` when reconnecting or taking control.
- `open/control` reuses the native transport and viewer ID, checks `expectedControlRevision`, calls `display.lease.acquire`
  and obtains a fresh observation ticket. The native lease epoch is `controlRevision`, including zero. Repeated
  acquire by the same holder can return the same epoch. Managed transitions serialize per agent.
- `status` reports the native lease and whether the requesting session holds it. Show owner control
  after the confirmed status and an established RFB connection. Use the native RFB filter for input.
- `redeem` uses a new authenticated socket. The controller consumes the opaque ticket once, within 30 seconds, for
  the same owner, Matrix device, agent, computer and running gateway instance. After redemption, the socket carries raw binary RFB.
  Native closes include 4000 (control-taken) and 4401 (ticket refused). Link loss preserves the lease.
- `release` and `force_release` never continue the turn. `handback` returns one retry-stable continuation for the
  named ask after a confirmed release. Send the owner's visible follow-up using the returned private room and Matrix
  transaction ID with the same device session. A clean viewer close may release natively and never authors a message.

For control requests, success is a text JSON result then a clean close. Failure uses a closed JSON error code
(`forbidden`, `stale_revision`, `invalid_request`, `unavailable`) and closes. A refused stream redemption closes with 4401.
The 30-second TTL is an upper bound on both grants. The native ticket can time out earlier than the outer ticket.
