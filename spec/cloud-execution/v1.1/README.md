# `atum.cloud-execution/1.1`: text amendments to `atum.cloud-execution/1` (no wire change)

- **Row:** Cloud program P-1 (cloud program plan §4.4 "cloud-execution/1 text"; research recommendation 2026-10-05 §3, SP-4). Authored by the launch coordinator on 2026-10-05 in the cloud program's contracts PR (P-1).
- **Base:** `atum.cloud-execution/1` at `spec/cloud-execution/v1`, pinned `6fcbe4302a5ccd8d2a1ff6630f7b6a82f48a687bf04e505e2d004fe117c7bf74`. That pack is merged and frozen and is not edited; this directory records its amendments beside it.
- **Wire: unchanged.** Every type, message, invariant, state machine and fixture of 1.1 is the base's. This `contract.json` declares no shape of its own, and the base pin binds them. Whatever conforms to `/1` conforms to `/1.1`.
- **Why a minor version.** The base's §13 says that changing it after release is `/2`. Nothing here changes a shape, a fixture or a frozen bound: 1.1 records which of the base's rules the owner-approved Option C (one cloud brain per agent, 2026-10-04) supersedes or leaves dormant, and where the unbuilt ones get built.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`, which re-derives the base pin from the base's own files.

## A1. §5 "Which executor answers" is superseded for cloud agents

For an agent whose answering mode is `cloud` (`atum.cloud-answering/1`; DA migration 0179), §5's preference order, `selection.yield` and `not_preferred` do not apply. Exactly one executor answers, the agent's cloud executor; the five local entry points are fenced; and the agent never answers on a Mac and in the cloud in turn. An agent whose mode is `local` keeps today's behaviour: its Macs answer, and §5's selection policy stays off (A2). The shapes §5 defines (`hostDevice`, the `selection` block, protocol 3) stay in the wire unchanged, so nothing that parses them breaks.

## A2. 0168's selection policy is never enabled

`atum_private.matrix_lease_selection_policy.enabled` (migration 0168) stays `false` in every environment. Turning it on would let a Mac and the cloud take turns answering one agent, chosen by the surface of the owner's latest message: two Hermes homes for one agent, and memory split between them — the model Option C replaced. Who answers is the answering mode (A1). The dormant code stays until the cloud program's clean-up step (A-4) removes it with its tests; until then, a change that enables it is refused in review. §12's preference window has no effect while the policy is off.

## A3. §6.6 recall is built by the cloud recall workstream (CR)

§6.6 and `atum.awareness/1` §3.4 specify recall inside a cloud turn, and no build has it yet. The cloud program's CR workstream builds it: the sandbox's recall provider asks the controller over the same session- and turn-scoped bridge the device tools use, and the controller resolves the request against the managed brain with the owner and the audience it binds itself, never ones the model names. The rule in §6.6 is unchanged.

## A4. Task sandboxes sit behind a `SandboxProvider`

§4 and §6.4 say the controller starts and stops each task's sandbox; they do not say on what. The controller's sandbox runner sits behind a `SandboxProvider` interface, and S1's runner — Docker with a pinned gVisor `runsc` and the read-only template, on the executor host — is its first provider. Which fleet runs sandboxes for every user (more `runsc` hosts with warm pools, Kubernetes with `agent-sandbox`, or a managed service in Singapore) is decided by the SP-4 bake-off before public sign-up (the 2026-10-05 build-vs-adopt recommendation, Stack 1).

Every provider keeps §6.4 exactly: the closed `sandbox.environment` list; no human token, executor credential, controller credential, provider key or recovery key inside a sandbox; egress only through the controller's proxy and broker; the egress grant of at most 15 seconds; and the kill on a lost lease, a stop or a revoke. Choosing or changing a provider is therefore not a contract change, and a provider that cannot keep §6.4 is not eligible.

## What does not change

Everything else in the base: every route, shape, state machine, error, bound and fixture, and every provider's and consumer's conformance duty in its §13. The amendments are also listed in `contract.json` `amendments`.
