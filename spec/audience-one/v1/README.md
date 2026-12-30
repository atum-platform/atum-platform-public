# Audience-of-1 integration contract v1

`contract.json` is the immutable F0 fixture pack for the six parallel
Audience-of-1 lanes. It freezes transport DTO names, route/auth ownership,
errors, lifecycle transitions, browser and companion view models, complete
state-matrix rows, and one Vietnamese/English cross-device copy table. It does
not implement a route, database object, hosted configuration, or provider
action.

The pack references the published `@atum/protocol` `0.7.1` action contract.
P1 alone may publish `0.7.2`, and that release is strictly additive: all `0.7.1`
provider payloads and conformance vectors must continue to pass unchanged.

The canonical fixtures exist once, inside `contract.json`. The TypeScript,
Swift, and Python validators consume those same bytes and must report the same
16 positive and 8 rejection vector names. This is deliberately stronger than
maintaining three copied fixture sets that can drift.

Run from the repository root:

```bash
pnpm verify:audience-one-pack
```

`PINNED-SHA256` is the SHA-256 of `contract.json`. Any semantic change requires
a new versioned directory or an explicitly reviewed amendment; parallel lanes
must not edit this directory in place.

The TypeScript validator uses Node's type-stripping runner and therefore needs
Node 22.6 or later even though the wider workspace retains its older minimum.
CI pins Node 22. The portable command is TypeScript + Python; the full command
adds Swift and runs in the macOS desktop workflow.

## Authority boundaries

- Browser session routes derive the owner from authenticated server context and
  validate CSRF. They accept no user identity from request JSON.
- Pairing exchange is authorized only by a one-time short-lived code and an
  installation nonce. The raw device bearer is returned once; only its digest
  is stored server-side.
- Device routes derive installation authority from the bearer. Execution
  mutations also require a fenced lease; JSON cannot select owner,
  installation, proposal, app, or receipt authority.
- The companion receives bounded turn context and server-selected,
  provenance-bearing owner memory. It never receives a platform service
  credential or another user's context.
- `uncertain` means reconciliation is required. It is neither success nor
  permission to create a duplicate side effect.

## Lane consumption

- P1 implements the server contract, emits the failure-owner Trợ lý message,
  persists completion-badge viewed state per user, and proves `0.7.1`
  conformance unchanged before releasing `0.7.2`.
- P2 owns browser adapters and any reviewed copy amendment. It renders and
  links all three parts of the failure triplet.
- P3 consumes the companion fixtures and canonical copy, produces a signed
  clean-machine-installable staging build, and makes the Hermes/Lite Vietnamese
  register comparison executable.
- I1 binds the real server, explicitly provisions Andy staging, repeats that
  voice gate, and runs real-device VoiceOver/accessibility acceptance.
