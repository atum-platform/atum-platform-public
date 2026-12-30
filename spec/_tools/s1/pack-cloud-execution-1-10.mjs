// atum.cloud-execution/1.10 — the two-model line-up's managed dispatch grant (plan R3, S2b/S3).
// 1.7's managed grant pins policy 2026-10-13.1 (digest 53c77b31) and six alias rows, so it cannot
// describe a dispatch under policy 2026-10-17.1. 1.10 therefore ADDS a line-up grant and message
// beside it (additive over 1.8: nothing is edited or removed) and states the controller rules that
// make the line-up deployable: per-alias window caps, and conversation identity that does not
// follow the catalogue digest.
import { arr, constant, enumOf, int, obj, oneOf, ref, str } from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";
import { buildCloudExecution18 } from "./pack-cloud-execution-1-8.mjs";

const BASE_DIR = "spec/cloud-execution/v1.9";
const CARRIED_DIR = "spec/cloud-execution/v1.8";
const POLICY_DIR = "spec/model-choice/v1.2";
const ZONE_DIR = "spec/owner-time-zone/v1";
// atum.managed-model-policy/1, version 2026-10-17.1 (spec/model-choice/v1.2 policy-map.json).
const POLICY = "489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0";
const OLD_POLICY = "53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03";
const TOKEN = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
const CEILING = 20_000_000_000;
const EFFORTS = ["low", "medium", "high"];
// `hold` is the policy row's maxTurnMicroProtons: the worst single call at full context.
const ROWS = {
  default: { model: "nguyet-thuc", context: 1_000_000, output: 16_384, hold: 10_317_213_000 },
  "nguyet-thuc": { model: "nguyet-thuc", context: 1_000_000, output: 16_384, hold: 10_317_213_000 },
  "nhat-thuc": { model: "nhat-thuc", context: 120_000, output: 16_384, hold: 19_626_624_000 },
};

const grantVariant = (alias, row) => obj({
  token: str(undefined, undefined, "[A-Za-z0-9_-]{43}"),
  expiresAt: ref("timestamp_ms"),
  aliases: arr(constant(alias), { min: 1, max: 1, unique: true }),
  alias: constant(alias),
  model: constant(row.model),
  effort: enumOf(EFFORTS),
  policyDigest: constant(POLICY),
  contextBudget: constant(row.context),
  outputBudget: constant(row.output),
  maxTurnMicroProtons: int(1, row.hold),
  ceilingMicroProtons: int(1, CEILING),
  funding: enumOf(["trial", "wallet"]),
});

export function buildCloudExecution110({ base }) {
  const v18 = buildCloudExecution18({ base });
  const v19 = base(BASE_DIR);
  const contract = structuredClone(v18.contract);
  contract.version = "1.10";
  contract.base = {
    contract: "atum.cloud-execution/1.9", path: BASE_DIR, sha256: v19.digest,
    rule: "additive: 1.9 is a text amendment over 1.8, so this pack carries every 1.8 type, message, invariant, state machine and fixture unchanged (checked against spec/cloud-execution/v1.8) and 1.9's A9 by reference; R3 adds one line-up grant and message beside 1.7's",
  };
  contract.dependencies = [
    ...(v18.contract.dependencies ?? []),
    { contract: "atum.owner-time-zone/1", path: ZONE_DIR, sha256: base(ZONE_DIR).digest },
    { contract: "atum.model-choice/1.2", path: POLICY_DIR, sha256: base(POLICY_DIR).digest },
  ];
  contract.row = "R3 / S2b+S3 two-model line-up managed dispatch (model line-up plan 2026-10-17)";
  contract.amendments = [...contract.amendments,
    { id: "A10", sections: ["§6.3"], change: "once policy 2026-10-17.1 is active the platform's managed dispatch carries managed_lineup_grant: one singleton alias from default, nguyet-thuc or nhat-thuc, its logical model, a low/medium/high effort, the policy-map digest 489e82bc…, the policy row's exact context and output budgets, and a max-turn hold no larger than the task ceiling. default is the unsaved-agent alias and carries nguyet-thuc's numbers. The 1.7 managed_model_grant (digest 53c77b31…, six rows) is not emitted for new dispatches" },
    { id: "A11", sections: ["§6.4"], change: "which of the three aliases dispatch can reach is the platform's cloud_dispatch_policy row, a data setting. The controller accepts exactly the alias the grant names, admits the singleton grant to the broker, and applies per-alias window and effort limits itself; a controller window cap is at most the grant's contextBudget and never changes the grant, the catalogue or the digest" },
    { id: "A12", sections: ["§6.4"], change: "supersedes 1.7 A6 for line-up grants: conversation compatibility is a fixed controller compatibility value that changes only when tools or the system prompt change, not the policy-map digest, so a catalogue revision never reseeds a conversation. Switching alias keeps one session identity; a switch to a smaller contextBudget compresses before the next call, and a switch back does not expand beyond the selected row" },
  ];
  contract.types = {
    ...contract.types,
    managed_lineup_grant: oneOf(...Object.entries(ROWS).map(([alias, row]) => grantVariant(alias, row))),
    managed_lineup_session_step: obj({ alias: enumOf(["nguyet-thuc", "nhat-thuc"]),
      contextBudget: int(1, 2_000_000), compressBeforeCall: { type: "boolean" }, sameSession: constant(true) }),
  };
  contract.messages = {
    ...contract.messages,
    "managed.lineup.dispatch.response": { direction: "platform_to_controller", schema: obj({
      invocationId: ref("uuid"), state: constant("dispatched"), expiresAt: ref("timestamp_ms"),
      grants: obj({ model: ref("managed_lineup_grant") }),
      budget: obj({ reservationId: ref("uuid"), funding: enumOf(["trial", "wallet"]),
        ceilingMicroProtons: int(1, CEILING), computeSeconds: int(1, 86_400), firstAdmission: { type: "boolean" } }),
    }, undefined, true) },
    "managed.lineup.session.vectors": { direction: "conformance", schema: obj({
      policyDigest: constant(POLICY), conversationIdentity: str(1, 128), reseeds: constant(0),
      steps: arr(ref("managed_lineup_session_step"), { min: 3, max: 3 }),
    }) },
  };
  contract.invariants = [...contract.invariants,
    { id: "lineup_grant.expires_with_task", message: "managed.lineup.dispatch.response", op: "same", left: "grants.model.expiresAt", right: "expiresAt", required: true },
    { id: "lineup_grant.funding_matches_budget", message: "managed.lineup.dispatch.response", op: "same", left: "grants.model.funding", right: "budget.funding", required: true },
    { id: "lineup_grant.ceiling_within_budget", message: "managed.lineup.dispatch.response", op: "le", left: "grants.model.ceilingMicroProtons", right: ["budget.ceilingMicroProtons"], required: true },
    { id: "lineup_grant.max_turn_within_budget", message: "managed.lineup.dispatch.response", op: "le", left: "grants.model.maxTurnMicroProtons", right: ["budget.ceilingMicroProtons"], required: true },
  ];

  const fixtures = { ...v18.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${CARRIED_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const response = (alias, effort, firstAdmission = false) => {
    const row = ROWS[alias];
    const expiresAt = T0 + 7_200_000;
    return { invocationId: ID.invocation, state: "dispatched", expiresAt,
      grants: { model: { token: TOKEN, expiresAt, aliases: [alias], alias, model: row.model, effort,
        policyDigest: POLICY, contextBudget: row.context, outputBudget: row.output,
        maxTurnMicroProtons: row.hold, ceilingMicroProtons: CEILING, funding: "trial" } },
      budget: { reservationId: "b1d3f5a7-c9e1-4b3d-8f5a-7c9e1b3d5fbd", funding: "trial",
        ceilingMicroProtons: CEILING, computeSeconds: 7_200, firstAdmission } };
  };
  const withGrant = (alias, effort, patch) => {
    const r = response(alias, effort);
    return { ...r, grants: { model: { ...r.grants.model, ...patch } } };
  };
  const M = "managed.lineup.dispatch.response";
  add("managed-lineup-default.response.json", M, response("default", "medium", true));
  add("managed-lineup-nguyet-thuc.response.json", M, response("nguyet-thuc", "medium"));
  add("managed-lineup-nhat-thuc.response.json", M, response("nhat-thuc", "medium"));
  add("managed-lineup-previous-digest.response.json", M, withGrant("nguyet-thuc", "medium", { policyDigest: OLD_POLICY }), "reject", "variant");
  add("managed-lineup-retired-alias.response.json", M, withGrant("nguyet-thuc", "medium",
    { alias: "gemini", aliases: ["gemini"], model: "gemini" }), "reject", "variant");
  add("managed-lineup-alias-mismatch.response.json", M, withGrant("nhat-thuc", "medium", { aliases: ["default"] }), "reject", "variant");
  add("managed-lineup-max-effort.response.json", M, withGrant("nhat-thuc", "high", { effort: "max" }), "reject", "variant");
  add("managed-lineup-context-drift.response.json", M, withGrant("nhat-thuc", "medium", { contextBudget: 1_000_000 }), "reject", "variant");
  add("managed-lineup-over-budget.response.json", M,
    { ...response("nhat-thuc", "medium"), budget: { ...response("nhat-thuc", "medium").budget, ceilingMicroProtons: 1_000_000_000 } },
    "reject", "invariant");
  add("managed-lineup-endpoint.response.json", M, withGrant("nguyet-thuc", "medium", { endpoint: "https://provider.invalid" }),
    "reject", "forbidden_field");
  add("managed-lineup-session-large-small-large.vectors.json", "managed.lineup.session.vectors", {
    policyDigest: POLICY, conversationIdentity: "room-session-unchanged", reseeds: 0, steps: [
      { alias: "nguyet-thuc", contextBudget: 1_000_000, compressBeforeCall: false, sameSession: true },
      { alias: "nhat-thuc", contextBudget: 120_000, compressBeforeCall: true, sameSession: true },
      { alias: "nguyet-thuc", contextBudget: 1_000_000, compressBeforeCall: false, sameSession: true },
    ],
  });
  return { dir: "spec/cloud-execution/v1.10", carriesBase: CARRIED_DIR, contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.10\`: line-up managed dispatch grant

- **Row:** ${c.row}. Authored on 2026-10-20 on \`feat/model-lineup-r1-finish\`.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. 1.9 is a text amendment over 1.8, so this pack carries 1.8's shapes and fixtures byte for byte and 1.9's A9 by reference.
- **Policy dependency:** \`${c.dependencies[2].contract}\`, pin \`${c.dependencies[2].sha256}\`; policy \`2026-10-17.1\`, digest \`489e82bc…d7a0\`.
- **Boundary:** contract and synthetic fixtures only. It changes no alias, dispatch row, route, migration, controller or flag.
- **Status:** unmerged 1.10 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\`. Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## Why a new grant beside 1.7's

1.7's \`managed_model_grant\` pins policy \`2026-10-13.1\` (\`53c77b31…\`) and six rows. Migration 0242 moves the
policy to \`2026-10-17.1\` with two catalogue rows, so a dispatch under it cannot validate against 1.7. Editing
1.7 is not allowed, and a narrowing is not additive, so 1.10 adds \`managed_lineup_grant\` and the
\`managed.lineup.dispatch.response\` message. Both are strict: one singleton alias, its logical model, exact
budgets from the policy row, and the new digest. A grant under the previous digest is a fixture that must be
rejected.

| Alias | Logical model | Context / output | Worst single-call hold |
| --- | --- | ---: | ---: |
| \`default\` | \`nguyet-thuc\` | 1,000,000 / 16,384 | 10,317,213,000 |
| \`nguyet-thuc\` | \`nguyet-thuc\` | 1,000,000 / 16,384 | 10,317,213,000 |
| \`nhat-thuc\` | \`nhat-thuc\` | 120,000 / 16,384 | 19,626,624,000 |

\`default\` is the unsaved-agent alias; it carries Nguyệt Thực's numbers and must equal the policy default's row.

## Which aliases can dispatch is data, not contract

\`cloud_dispatch_policy.aliases\` decides which of the three a dispatch may return. This pack does not change it.
\`nhat-thuc\` is described here so the controller can be built and tested against it; whether production ever
admits it on cloud is the owner's money decision (plan Q2: the #28 daily cap or a written waiver, and a hold rule
for Sol-priced calls). The controller must reject any alias the grant does not name.

## Controller rules (A11, A12)

- The controller may cap its own window per alias, never above the grant's \`contextBudget\`. Doing so does not
  touch the grant, the catalogue or the digest, so it is a controller deploy and not a policy revision.
- Conversation identity is a fixed compatibility value that moves only when the tool set or system prompt
  changes. The policy digest is not part of it, so a catalogue revision, including 0242, reseeds no room.
  This supersedes 1.7 A6 for line-up grants. The large→small→large vector records one session and zero reseeds.

## Activation and rollback

Order: migration 0242 applied → controller consuming this pack deployed → dispatch row widened to
\`["default","nguyet-thuc"]\` → Shell flag. Rollback first returns the dispatch row to \`["default"]\`, then drains
non-default grants. Saved choices are kept. Every production write waits for the owner's explicit go.
`;
}
