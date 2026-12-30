// atum.cloud-execution/1.7 — H-M's exact managed-model grant and session handoff.
import { COMMON_TYPES, arr, constant, enumOf, int, obj, oneOf, ref, str } from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";
import { buildCloudExecution16 } from "./pack-cloud-execution-1-6.mjs";

const BASE_DIR = "spec/cloud-execution/v1.6";
const POLICY = "53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03";
const TOKEN = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
const CEILING = 20_000_000_000;
const MODELS = {
  default: { model: "nguyet-thuc", efforts: ["low", "medium", "high"], context: 1_000_000, output: 16_384, hold: 10_317_213_000 },
  "nguyet-thuc": { model: "nguyet-thuc", efforts: ["low", "medium", "high"], context: 1_000_000, output: 16_384, hold: 10_317_213_000 },
  gemini: { model: "gemini", efforts: ["low", "medium", "high"], context: 450_000, output: 16_384, hold: 19_388_484_000 },
  glm: { model: "glm", efforts: ["low", "high"], context: 1_000_000, output: 16_384, hold: 1_985_107_500 },
  muse: { model: "muse", efforts: ["low", "medium", "high"], context: 256_000, output: 16_384, hold: 18_936_139_500 },
  sonnet: { model: "sonnet", efforts: ["low", "medium", "high"], context: 120_000, output: 16_384, hold: 19_626_624_000 },
};

const grantVariant = (alias, row) => obj({
  token: str(undefined, undefined, "[A-Za-z0-9_-]{43}"),
  expiresAt: ref("timestamp_ms"),
  aliases: arr(constant(alias), { min: 1, max: 1, unique: true }),
  alias: constant(alias),
  model: constant(row.model),
  effort: enumOf(row.efforts),
  policyDigest: constant(POLICY),
  contextBudget: constant(row.context),
  outputBudget: constant(row.output),
  maxTurnMicroProtons: int(1, row.hold),
  ceilingMicroProtons: int(1, CEILING),
  funding: enumOf(["trial", "wallet"]),
});

export function buildCloudExecution17({ base }) {
  const v16 = buildCloudExecution16({ base });
  const contract = structuredClone(v16.contract);
  contract.version = "1.7";
  contract.base = {
    contract: "atum.cloud-execution/1.6", path: BASE_DIR, sha256: base(BASE_DIR).digest,
    rule: "additive: every 1.6 amendment, type, message and fixture is carried unchanged; H-M adds one strict managed dispatch projection and one session vector",
  };
  contract.row = "H-M / CP-P3a managed-model grant and consumer handoff";
  contract.amendments = [...contract.amendments,
    { id: "A4", sections: ["§6.3"], change: "a managed dispatch carries one singleton alias, its logical model and effort, the immutable managed policy-map digest, exact context/output budgets and a max-turn hold no larger than the task ceiling; default source is alias default with logical model nguyet-thuc, while an explicit saved choice uses its named alias" },
    { id: "A5", sections: ["§6.4"], change: "the controller accepts every frozen managed alias instead of hard-coding default, admits exactly that singleton grant to the broker, applies the effort and per-alias budgets before the call, and never accepts provider endpoints, credentials, arbitrary reasoning objects or a cloud ChatGPT subscription" },
    { id: "A6", sections: ["§6.4"], change: "conversation compatibility includes the immutable policy-map digest, not selected alias or numeric budget; switching large to small compresses before the next call, switching back does not reseed or expand beyond the selected row" },
  ];
  contract.types = {
    ...contract.types,
    ...COMMON_TYPES,
    managed_model_grant: oneOf(...Object.entries(MODELS).map(([alias, row]) => grantVariant(alias, row))),
    managed_session_step: obj({ alias: enumOf(Object.keys(MODELS).filter(alias => alias !== "default")),
      contextBudget: int(1, 2_000_000), compressBeforeCall: { type: "boolean" }, sameSession: constant(true) }),
  };
  contract.directions = {
    ...contract.directions,
    platform_to_controller: { description: "DA's successful managed dispatch projection.",
      forbidden_fields: ["refreshToken", "accessToken", "providerKey", "connectionId", "endpoint", "baseUrl", "authorization"] },
  };
  contract.messages = {
    ...contract.messages,
    "managed.dispatch.response": { direction: "platform_to_controller", schema: obj({
      invocationId: ref("uuid"), state: constant("dispatched"), expiresAt: ref("timestamp_ms"),
      grants: obj({ model: ref("managed_model_grant") }),
      budget: obj({ reservationId: ref("uuid"), funding: enumOf(["trial", "wallet"]),
        ceilingMicroProtons: int(1, CEILING), computeSeconds: int(1, 86_400), firstAdmission: { type: "boolean" } }),
    }, undefined, true) },
    "managed.session.vectors": { direction: "conformance", schema: obj({
      policyDigest: constant(POLICY), conversationIdentity: str(1, 128), reseeds: constant(0),
      steps: arr(ref("managed_session_step"), { min: 3, max: 3 }),
    }) },
  };
  contract.invariants = [...contract.invariants,
    { id: "managed_grant.expires_with_task", message: "managed.dispatch.response", op: "same", left: "grants.model.expiresAt", right: "expiresAt", required: true },
    { id: "managed_grant.funding_matches_budget", message: "managed.dispatch.response", op: "same", left: "grants.model.funding", right: "budget.funding", required: true },
    { id: "managed_grant.ceiling_within_budget", message: "managed.dispatch.response", op: "le", left: "grants.model.ceilingMicroProtons", right: ["budget.ceilingMicroProtons"], required: true },
    { id: "managed_grant.max_turn_within_budget", message: "managed.dispatch.response", op: "le", left: "grants.model.maxTurnMicroProtons", right: ["budget.ceilingMicroProtons"], required: true },
  ];

  const fixtures = { ...v16.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const response = (alias, effort, firstAdmission = false) => {
    const row = MODELS[alias];
    const expiresAt = T0 + 7_200_000;
    return { invocationId: ID.invocation, state: "dispatched", expiresAt,
      grants: { model: { token: TOKEN, expiresAt, aliases: [alias], alias, model: row.model, effort,
        policyDigest: POLICY, contextBudget: row.context, outputBudget: row.output,
        maxTurnMicroProtons: row.hold, ceilingMicroProtons: CEILING, funding: "trial" } },
      budget: { reservationId: "b1d3f5a7-c9e1-4b3d-8f5a-7c9e1b3d5fbd", funding: "trial",
        ceilingMicroProtons: CEILING, computeSeconds: 7_200, firstAdmission } };
  };
  add("managed-dispatch-default.response.json", "managed.dispatch.response", response("default", "medium", true));
  add("managed-dispatch-gemini.response.json", "managed.dispatch.response", response("gemini", "medium"));
  add("managed-dispatch-alias-mismatch.response.json", "managed.dispatch.response",
    { ...response("gemini", "medium"), grants: { model: { ...response("gemini", "medium").grants.model, aliases: ["default"] } } },
    "reject", "variant");
  add("managed-dispatch-max-effort.response.json", "managed.dispatch.response",
    { ...response("sonnet", "high"), grants: { model: { ...response("sonnet", "high").grants.model, effort: "max" } } },
    "reject", "variant");
  add("managed-dispatch-context-drift.response.json", "managed.dispatch.response",
    { ...response("gemini", "medium"), grants: { model: { ...response("gemini", "medium").grants.model,
      contextBudget: 1_000_000 } } }, "reject", "variant");
  add("managed-dispatch-over-budget.response.json", "managed.dispatch.response",
    { ...response("glm", "high"), budget: { ...response("glm", "high").budget, ceilingMicroProtons: 1_000_000_000 } },
    "reject", "invariant");
  add("managed-dispatch-endpoint.response.json", "managed.dispatch.response",
    { ...response("glm", "high"), grants: { model: { ...response("glm", "high").grants.model,
      endpoint: "https://provider.invalid" } } }, "reject", "forbidden_field");
  add("managed-session-large-small-large.vectors.json", "managed.session.vectors", {
    policyDigest: POLICY, conversationIdentity: "room-session-unchanged", reseeds: 0, steps: [
      { alias: "nguyet-thuc", contextBudget: 1_000_000, compressBeforeCall: false, sameSession: true },
      { alias: "sonnet", contextBudget: 120_000, compressBeforeCall: true, sameSession: true },
      { alias: "nguyet-thuc", contextBudget: 1_000_000, compressBeforeCall: false, sameSession: true },
    ],
  });
  return { dir: "spec/cloud-execution/v1.7", carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.7\`: H-M managed-model grant handoff

- **Row:** ${c.row}. Authored on 2026-10-15.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`.
- **Sibling provider contract:** \`atum.model-choice/1.1\`, pin \`e43a2ff807eba0b5d60fe2a5718b94f5234189c211915275126b01f37569036e\`.
- **Boundary:** provider/consumer contract and fixtures only. It activates no alias, route, model call, migration or deployment.

## Controller receipt

The controller consumes \`managed.dispatch.response\`; it must stop requiring
\`aliases[0] === "default"\` on chat, task and occurrence paths. It verifies the
singleton alias/model pair, effort, policy digest, input/output budgets, max-turn
hold, funding, expiry and reservation ceiling before admitting the opaque token.
The executor and broker receive that exact alias and effort. No endpoint,
credential, connection or arbitrary reasoning object crosses this wire.

An absent saved choice is internal alias \`default\`, logical model
\`nguyet-thuc\`, medium effort. Explicit Luna is alias/model \`nguyet-thuc\`.
The desktop/mobile owner client consumes \`atum.model-choice/1.1\`: resolve its
owner-private account data, PUT once at startup and after every change, and use
GET/revision/policy fencing on conflict. Production currently has no saved rows;
that is a default state, not evidence that synchronization is implemented.

## Conversation identity

The map digest \`53c77b31…6d4e03\`, not selected alias or numeric budget, is the
compatibility input. Apply each selected context/output limit before its call.
The large→small→large vector compresses at the small boundary, preserves one
session identity and records zero reseeds.

## Activation and rollback

Activation order is consumer-compatible controller → compatible gateway → DA
alias policy → Shell owner routes → desktop/mobile startup PUT. Turning the Shell
flag off does not roll back DA. Rollback first returns DA aliases to
\`["default"]\`, drains non-default grants and keeps saved preferences; the 0226
down migration still refuses to discard accepted preference/replay state.

Cloud ChatGPT subscriptions remain local-only and are absent from every grant.
`;
}
