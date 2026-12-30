# Workspace v1 — host-owned consumer workspace wire

This pack freezes the first Atum conversation-workspace vocabulary. It is a Wave-0 contract artifact,
not an implementation of the Electron store, tab shell, browser broker, app socket, or ToolAdapter
runtime.

The profile has five explicitly different directions:

- `renderer_to_main` carries narrow commands. Electron main binds the preload method to the selected
  conversation and re-resolves every tab/resource ID there.
- `main_to_renderer` carries display projections only. Tabs and resource references intentionally omit
  conversation, ownership, local path, browser-target, credential, and provenance fields.
- `app_to_host` carries `WorkspaceIntent` only inside the existing authenticated Turn/artifact
  envelope. App, turn, conversation, membership, actor, capability snapshot, and grant are derived or
  verified outside the workspace frame.
- `host_to_app` returns an idempotent result or typed denial.
- `adapter_to_host` carries a declarative, URL-free adapter manifest after the host has selected the
  installed adapter. It is not executable configuration and grants no authority.

The app-facing v1 capabilities are deliberately small: present an already-issued opaque resource,
request an HTTPS browser page, or open an issued resource with an installed tool. Apps never receive
Electron IPC, local paths, cookies, CDP endpoints, browser targets, session IDs, or Hermes credentials.
The host performs URL/network policy again at execution time; the wire-level URL checks are only the
first fail-closed boundary.

`workspace-contract.json` includes 14 canonical positive frames and 67 adversarial vectors. The
negative set includes every forbidden authority key, nested smuggling, unsafe browser URLs, invalid
state combinations, adapter executable/URL fields, duplicate keys, BOM, fractional JSON numbers,
escaped surrogate code points, oversized frames, and invalid UTF-8.

Run from the repository root:

```bash
pnpm verify:workspace-v1
```

The command validates the pinned SHA-256 and every vector independently in TypeScript and Python,
then carries every positive frame byte-for-byte in both directions across the language seam. Once
merged, do not edit v1 bytes; mint v2 for additive or breaking changes. All v1 object keys are ASCII,
so the validators' native key ordering is byte-identical; a future version must define Unicode key
collation before permitting open-map or non-ASCII keys.
