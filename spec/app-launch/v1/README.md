# `atum.app-launch/1`

Desktop-mediated app session bootstrap. The Atum desktop asks the platform to
open an app route as the current member; the platform mints an opaque
single-use launch code; the desktop loads
`<approved origin><launch.path>?code=<opaque>` into the app's partition; the
app server redeems the code server-to-server and receives this signed
envelope, verifies it, and mints its own session for the pairwise subject.
The envelope never enters a browser and the payload carries no global Atum
identity, contact data, or display name.

The signing input is the ASCII domain `atum.app-launch.v1\0` followed by the
exact platform-authored UTF-8 payload bytes. Consumers verify Ed25519 before
scanning or parsing those bytes. Keys come from the launch ring, which is
separate from the lifecycle ring: a lifecycle key never verifies a launch and
a launch key never verifies a lifecycle event. The outer five-key JSON object
contains routing echoes only.

One operation is permitted, `session.create`, targeting a manifest `route_id`.
A path or URL is never signed. The subject is `linked` (carrying the current
`link_epoch` from `atum.app-lifecycle/2`) or `shadow` (a just-in-time
installation with no account link, which never implies one).

Companion desktop-facing shape: `atum.remote-app-manifest/1` in
`@atum/protocol` (`RemoteAppManifestSchema`) declares `launch.path` and per-route
`session: required | none`. The manifest carries no origin; Electron main binds
the approved origin from its own registry.

This directory becomes immutable when merged. Amend by adding a new version.
`PINNED-SHA256` pins `app-launch-contract.json`. The contract cross-pins the
immutable `spec/lifecycle/v2` pack.

Run both independent validators and the TypeScript reference tests with:

```bash
pnpm test:app-launch
```
