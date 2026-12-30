// atum.cloud-execution/1.1 — a text amendment to the merged, frozen atum.cloud-execution/1 (cloud
// program plan §4.4 "cloud-execution/1 text", plus the 2026-10-05 build-vs-adopt research's
// SandboxProvider note). The base pack is never edited: this version pins it and records which of
// its rules S1 supersedes, which stay dormant and where an unbuilt rule gets built. The wire is
// the base's, unchanged, so the pack declares no shape of its own.

const BASE_DIR = "spec/cloud-execution/v1";

const AMENDMENTS = [
  { id: "A1", sections: ["§5"], change: "superseded for an agent whose answering mode is cloud by atum.cloud-answering/1: one cloud executor answers, never a Mac and the cloud in turn" },
  { id: "A2", sections: ["§5", "§12"], change: "0168's lease selection policy (preference, yield, not_preferred) is never enabled" },
  { id: "A3", sections: ["§6.6"], change: "recall inside a cloud turn is built by the cloud program's CR workstream; the rule is unchanged" },
  { id: "A4", sections: ["§4", "§6.4"], change: "task sandboxes run behind a SandboxProvider; the SP-4 bake-off picks the fleet; §6.4 binds every provider" },
];

export function buildCloudExecution11({ base }) {
  const b = base(BASE_DIR);
  if (b.contract.contract_id !== "atum.cloud-execution" || b.contract.version !== 1) throw new Error(`${BASE_DIR} is not atum.cloud-execution/1`);
  const contract = {
    contract_id: "atum.cloud-execution", version: "1.1", status: "frozen",
    base: { contract: "atum.cloud-execution/1", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: the base's types, messages, invariants, state machines and fixtures are this version's wire, unchanged" },
    row: "Cloud program P-1 (cloud program plan §4.4 \"cloud-execution/1 text\"; research recommendation 2026-10-05 §3, SP-4)",
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/cloud-execution/v1.1", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.1\`: text amendments to \`atum.cloud-execution/1\` (no wire change)

- **Row:** ${c.row}. Authored by the launch coordinator on 2026-10-05 in the cloud program's contracts PR (P-1).
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. That pack is merged and frozen and is not edited; this directory records its amendments beside it.
- **Wire: unchanged.** Every type, message, invariant, state machine and fixture of 1.1 is the base's. This \`contract.json\` declares no shape of its own, and the base pin binds them. Whatever conforms to \`/1\` conforms to \`/1.1\`.
- **Why a minor version.** The base's §13 says that changing it after release is \`/2\`. Nothing here changes a shape, a fixture or a frozen bound: 1.1 records which of the base's rules the owner-approved Option C (one cloud brain per agent, 2026-10-04) supersedes or leaves dormant, and where the unbuilt ones get built.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`, which re-derives the base pin from the base's own files.

## A1. §5 "Which executor answers" is superseded for cloud agents

For an agent whose answering mode is \`cloud\` (\`atum.cloud-answering/1\`; DA migration 0179), §5's preference order, \`selection.yield\` and \`not_preferred\` do not apply. Exactly one executor answers, the agent's cloud executor; the five local entry points are fenced; and the agent never answers on a Mac and in the cloud in turn. An agent whose mode is \`local\` keeps today's behaviour: its Macs answer, and §5's selection policy stays off (A2). The shapes §5 defines (\`hostDevice\`, the \`selection\` block, protocol 3) stay in the wire unchanged, so nothing that parses them breaks.

## A2. 0168's selection policy is never enabled

\`atum_private.matrix_lease_selection_policy.enabled\` (migration 0168) stays \`false\` in every environment. Turning it on would let a Mac and the cloud take turns answering one agent, chosen by the surface of the owner's latest message: two Hermes homes for one agent, and memory split between them — the model Option C replaced. Who answers is the answering mode (A1). The dormant code stays until the cloud program's clean-up step (A-4) removes it with its tests; until then, a change that enables it is refused in review. §12's preference window has no effect while the policy is off.

## A3. §6.6 recall is built by the cloud recall workstream (CR)

§6.6 and \`atum.awareness/1\` §3.4 specify recall inside a cloud turn, and no build has it yet. The cloud program's CR workstream builds it: the sandbox's recall provider asks the controller over the same session- and turn-scoped bridge the device tools use, and the controller resolves the request against the managed brain with the owner and the audience it binds itself, never ones the model names. The rule in §6.6 is unchanged.

## A4. Task sandboxes sit behind a \`SandboxProvider\`

§4 and §6.4 say the controller starts and stops each task's sandbox; they do not say on what. The controller's sandbox runner sits behind a \`SandboxProvider\` interface, and S1's runner — Docker with a pinned gVisor \`runsc\` and the read-only template, on the executor host — is its first provider. Which fleet runs sandboxes for every user (more \`runsc\` hosts with warm pools, Kubernetes with \`agent-sandbox\`, or a managed service in Singapore) is decided by the SP-4 bake-off before public sign-up (the 2026-10-05 build-vs-adopt recommendation, Stack 1).

Every provider keeps §6.4 exactly: the closed \`sandbox.environment\` list; no human token, executor credential, controller credential, provider key or recovery key inside a sandbox; egress only through the controller's proxy and broker; the egress grant of at most 15 seconds; and the kill on a lost lease, a stop or a revoke. Choosing or changing a provider is therefore not a contract change, and a provider that cannot keep §6.4 is not eligible.

## What does not change

Everything else in the base: every route, shape, state machine, error, bound and fixture, and every provider's and consumer's conformance duty in its §13. The amendments are also listed in \`contract.json\` \`amendments\`.
`;
}
