// atum.cloud-execution/1.9 — A38: one optional assignment field, the owner's reported time zone.
// This is a text amendment beside the frozen 1.8 pack: no type, message, invariant, state machine
// or fixture of 1.8 changes. jsonb_strip_nulls omits the field for an owner who never reported, so
// that assignment stays byte-identical to 1.8's output; a consumer ignores an invalid value.
const BASE_DIR = "spec/cloud-execution/v1.8";
const ZONE_DIR = "spec/owner-time-zone/v1";

const AMENDMENTS = [
  { id: "A9", sections: ["§6.1", "§6.2"], change: "an assignment may carry one additional optional string key ownerTimeZone: the owner's most recent reported IANA time zone, at most 64 characters (atum.owner-time-zone/1). It is absent when the owner has never reported; a consumer treats an invalid, non-string or longer value as absent and never rejects the assignment for it. No other assignment field, ordering rule or poll cadence changes" },
];

export function buildCloudExecution19({ base }) {
  const b = base(BASE_DIR);
  const baseContract = b.contract ?? JSON.parse(b.files.get("contract.json").toString("utf8"));
  if (baseContract.contract_id !== "atum.cloud-execution" || String(baseContract.version) !== "1.8") {
    throw new Error(`${BASE_DIR} is not atum.cloud-execution/1.8`);
  }
  const contract = {
    contract_id: "atum.cloud-execution", version: "1.9", status: "frozen",
    base: { contract: "atum.cloud-execution/1.8", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: every 1.8 type, message, invariant, state machine and fixture stays as written; A9 adds one optional key to the controller assignment, which the pack's assignment shape already admits (an unknown key is ignored, never a refusal)" },
    dependencies: [{ contract: "atum.owner-time-zone/1", path: ZONE_DIR, sha256: base(ZONE_DIR).digest }],
    row: "A38 per-owner time zone for cloud routines (owner, 2026-10-19)",
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/cloud-execution/v1.9", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.9\`: the owner's reported time zone on an assignment

- **Row:** ${c.row}. Authored on 2026-10-20 on the platform's \`feat/owner-time-zone\` branch.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. It is not edited; this directory records the amendment beside it.
- **Zone dependency:** \`${c.dependencies[0].contract}\`, pin \`${c.dependencies[0].sha256}\`.
- **Shapes: as written.** Every type, message, invariant, state machine and fixture is 1.8's. This pack adds no shape of its own; it only records one optional key the controller already tolerates.
- **Status:** unmerged 1.9 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## A9. The optional assignment field

An assignment in the controller's assignments feed may carry:

\`\`\`
ownerTimeZone?: string   // IANA name, at most 64 characters; atum.owner-time-zone/1
\`\`\`

It is the owner's most recent **accepted** report, one value per owner, ordered by commit. It is
absent in the projection when the owner has never reported, because \`jsonb_strip_nulls\` removes
the null: that assignment is byte-identical to 1.8's output.

A consumer:

- ignores an invalid, non-string, empty or longer value and keeps the assignment;
- never answers \`response_invalid\` because of this field;
- falls back to its configured static zone, then to the image's UTC, when the field is absent.

The field is coarse location. It is never returned by a client-facing route, never logged with its
value, and is deleted when the account is erased.
`;
}
