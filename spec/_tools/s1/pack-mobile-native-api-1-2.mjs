// atum.mobile-native-api/1.2 — a text amendment to atum.mobile-native-api/1.1 for cloud at sign-up (owner decision
// 2026-10-19). The route table's POST /assistant request `{}` becomes `{}` or `{disclosureVersion}` and the
// default agent's row may carry `cloud_signup`; the wire is specified by atum.cloud-first-use/1.1. Nothing else
// in /1 or /1.1 changes.

const BASE_DIR = "spec/mobile-native-api/v1.1";
const FIRST_USE_DIR = "spec/cloud-first-use/v1.1";

const AMENDMENTS = [
  { id: "cloud-signup-request", sections: ["§2", "routes"], change: "POST /assistant request: {} or {disclosureVersion} (atum.cloud-first-use/1.1 A1); the response is still atum.cloud-first-use/1 bootstrap.response. A phone that sends {} gets today's behaviour" },
  { id: "cloud-signup-outcome", sections: ["§2", "routes"], change: "GET /agents: the default agent's row may carry the optional string cloud_signup (atum.cloud-first-use/1.1 A4); agent_entry already allows additional keys, and a phone ignores a value it does not know" },
];

export function buildMobileNativeApi12({ base }) {
  const b = base(BASE_DIR);
  const baseContract = b.contract ?? JSON.parse(b.files.get("contract.json").toString("utf8"));
  if (baseContract.contract_id !== "atum.mobile-native-api" || baseContract.version !== "1.1") throw new Error(`${BASE_DIR} is not atum.mobile-native-api/1.1`);
  const contract = {
    contract_id: "atum.mobile-native-api", version: "1.2", status: "frozen",
    base: { contract: "atum.mobile-native-api/1.1", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: the wire, shapes and fixtures of /1 and /1.1 stay as written; the two rows above are specified by atum.cloud-first-use/1.1" },
    dependencies: [{ contract: "atum.cloud-first-use/1.1", path: FIRST_USE_DIR, sha256: base(FIRST_USE_DIR).digest }],
    row: "cloud at sign-up (owner, 2026-10-19)",
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/mobile-native-api/v1.2", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.mobile-native-api/1.2\`: cloud at sign-up (text amendment to \`/1.1\`)

- **Row:** ${c.row}. Authored on 2026-10-19 on the platform's \`feat/cloud-at-signup\` branch.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Neither it nor \`/1\` is edited.
- **Specified by:** \`${c.dependencies[0].contract}\` at \`${c.dependencies[0].path}\`, pinned \`${c.dependencies[0].sha256}\`.
- **Status:** unmerged 1.2 candidate; frozen when merged, and never edited after.

## Changes to the route table

| Operation | Was | Now |
|---|---|---|
| \`POST /assistant\` | request \`{}\` | request \`{}\` or \`{disclosureVersion}\` (cloud-first-use/1.1 A1); response unchanged |
| \`GET /agents\` | rows as \`agent_entry\` | the default agent's row may add \`cloud_signup\` (cloud-first-use/1.1 A4); \`agent_entry\` already allows additional keys |

A phone that sends \`{}\` and ignores \`cloud_signup\` is unchanged. A phone that shows the cloud consent line sends \`{disclosureVersion}\` with the version it showed and may say "getting ready" for \`pending_trust\` and "no seat right now" for \`capacity\`.
`;
}
