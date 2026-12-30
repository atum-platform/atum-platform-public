// atum.cloud-execution/2.2 — the owner's coarse location on an assignment (0333, 2026-10-27).
// This is a text amendment beside the frozen 2.1 pack: no type, message, invariant, state machine
// or fixture of 2.1 changes. jsonb_strip_nulls omits the field for an owner who never reported,
// disabled it or has no coarse value, so that assignment stays byte-identical to 2.1's output; a
// consumer ignores an invalid value and never rejects the assignment for it.
const BASE_DIR = "spec/cloud-execution/v2.1";
const LOCATION_DIR = "spec/owner-location/v1";

const AMENDMENTS = [
  { id: "A1", sections: ["§6.1", "§6.2"], change: "an assignment may carry one additional optional object key ownerLocation: the owner's current coarse city, region and country, each optional, bounded at 96/96/2 characters (atum.owner-location/1). It is absent when the owner never reported, disabled the feature or has no coarse value. A consumer treats an invalid, non-object, unknown-key or over-bound value as absent and never rejects the assignment for it. The value is delivered in the per-turn context and first-learning context, never the system prompt. No other assignment field, ordering rule, poll cadence, storage step or erase step changes" },
];

export function buildCloudExecution22({ base }) {
  const b = base(BASE_DIR);
  const baseContract = b.contract ?? JSON.parse(b.files.get("contract.json").toString("utf8"));
  if (baseContract.contract_id !== "atum.cloud-execution" || String(baseContract.version) !== "2.1") {
    throw new Error(`${BASE_DIR} is not atum.cloud-execution/2.1`);
  }
  const contract = {
    contract_id: "atum.cloud-execution", version: "2.2", status: "frozen",
    base: { contract: "atum.cloud-execution/2.1", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: every 2.1 type, message, invariant, state machine and fixture stays as written; A1 adds one optional key to the controller assignment, which the pack's assignment shape already admits (an unknown key is ignored, never a refusal)" },
    dependencies: [{ contract: "atum.owner-location/1", path: LOCATION_DIR, sha256: base(LOCATION_DIR).digest }],
    row: "Owner 2026-10-27 all-knowing warm-up L3: coarse owner location",
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/cloud-execution/v2.2", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/2.2\`: the owner's coarse location on an assignment

- **Row:** ${c.row}. Authored 2026-10-27 on the platform's \`feat/owner-location\` branch.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. It is not edited; this directory records the amendment beside it.
- **Location dependency:** \`${c.dependencies[0].contract}\`, pin \`${c.dependencies[0].sha256}\`.
- **Shapes: as written.** Every type, message, invariant, state machine and fixture is 2.1's. This pack adds no shape of its own; it only records one optional key the controller already tolerates.
- **Status:** unmerged 2.2 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## A1. The optional assignment field

An assignment in the controller's assignments feed may carry:

\`\`\`
ownerLocation?: { city?: string, region?: string, country?: string }
\`\`\`

It is the owner's current coarse location, one value per owner, reported from the platform edge on
the owner's authenticated native requests (\`atum.owner-location/1\`). It is absent when the owner
never reported, turned the one switch off, or has no coarse value, because \`jsonb_strip_nulls\`
removes the null: that assignment is byte-identical to 2.1's output.

A consumer:

- ignores an invalid, non-object, unknown-key or over-bound value and keeps the assignment;
- never answers \`response_invalid\` because of this field;
- delivers the value in the per-turn context (and the first-learning context), never the stable
  system prompt, so a location change between turns does not invalidate the cached prefix;
- falls back to the owner's reported time zone (\`ownerTimeZone\`) or, on a Mac, its own system zone
  when the field is absent.

The field is coarse location. It is never returned by a client-facing route except the owner's own
Settings view, never logged with its value, and deleted when the account is erased.
`;
}
