// atum.model-choice/1.4 — the subscription source for a cloud agent (R1: OpenCode Go).
//
// 1.3 is frozen. 1.4 is additive: every 1.3 type, message, route and fixture is carried unchanged.
// It widens byoProvider to name opencode_go, appends one destination_choice variant (cloud +
// opencode_go) and one managed-grant variant (active subscription grant), and widens the two
// profile literals to accept both 1.3 and 1.4 so a 1.3 consumer still validates its own snapshots.
import { arr, constant, enumOf, int, obj, ref, str } from "./lib.mjs";

const BASE_DIR = "spec/model-choice/v1.3";
const SUB_HOST = "opencode_go";

export function buildModelChoice14({ base }) {
  const v13 = base(BASE_DIR);
  const contract = structuredClone(v13.contract);
  delete contract.pack_files;
  contract.version = "1.4";
  contract.base = {
    contract: "atum.model-choice/1.3", path: BASE_DIR, sha256: v13.digest,
    rule: "additive: every 1.3 type, message, route, parameter, state machine and fixture is carried unchanged; 1.4 adds the account-wide subscription source and grant, and accepts both profile literals",
  };
  contract.row = "Owner 2026-10-27 account-wide subscriptions, R1: source-aware cloud model choice (OpenCode Go)";
  contract.amendments = [...(contract.amendments ?? []),
    { id: "SUBSCRIPTION-SOURCE", change: "a cloud destination may name source opencode_go with a model from the server-owned subscription catalogue; the choice is stored per agent and revokes with the owner's connection. ChatGPT-plan and own-key sources stay Mac-local. No credential crosses this contract" },
    { id: "SUBSCRIPTION-GRANT", change: "an active subscription grant names source opencode_go, the exact model and effort, the provider catalogue digest, its context/output budgets and maxTurnMicroProtons 0. The managed Proton gateway refuses it; a revoked connection makes it unavailable with reason provider_unavailable, never an Atum fallback" },
  ];
  contract.types = structuredClone(contract.types);
  contract.types.byoProvider = enumOf(["openai", "google", "anthropic", "openrouter", "opencode_go"]);
  contract.types.subscription_source = constant(SUB_HOST);
  contract.types.destination_choice = { anyOf: [
    ...contract.types.destination_choice.anyOf,
    { type: "object", required: {
      destination: { const: "cloud" },
      source: ref("subscription_source"),
      model: ref("modelRef"),
      effort: ref("managed_effort"),
    } },
  ] };
  contract.types.managedGrant = { anyOf: [
    ...contract.types.managedGrant.anyOf,
    { type: "object", required: {
      profile: { const: "atum.model-grant/1" },
      state: { const: "active" },
      source: ref("subscription_source"),
      alias: ref("modelRef"),
      model: ref("modelRef"),
      effort: ref("managed_effort"),
      policyDigest: ref("sha256"),
      contextBudget: ref("positiveTokens"),
      outputBudget: ref("positiveTokens"),
      maxTurnMicroProtons: { type: "integer", min: 0, max: 0 },
      connectionRevision: { type: "integer", min: 1, max: 9007199254740991 },
    } },
  ] };
  const profiles = enumOf(["atum.model-choice/1.3", "atum.model-choice/1.4"]);
  contract.messages = structuredClone(contract.messages);
  contract.messages["destination.choice.write"].schema.required.profile = profiles;
  contract.messages["destination.snapshot"].schema.required.profile = profiles;

  const fixtures = {};
  for (const entry of v13.contract.fixtures) {
    fixtures[entry.file] = {
      raw: Buffer.from(v13.files.get(entry.file)),
      ...(entry.message ? { message: entry.message } : { machine: entry.machine }),
      expect: entry.expect,
      ...(entry.violation ? { violation: entry.violation } : {}),
    };
  }
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const digest = JSON.parse(v13.files.get("fixtures/provider-saved.response.json").toString("utf8")).policyDigest;
  const subscriptionDigest = "3fd4371d5e5006735eabe91264ac4b67f55c1a9c12c0ddca37863998cba8cac0";
  const requestId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const snapshot = JSON.parse(v13.files.get("fixtures/destination.snapshot.json").toString("utf8"));
  add("destination-cloud-opencode-go.request.json", "destination.choice.write", {
    profile: "atum.model-choice/1.4", requestId, expectedRevision: 3,
    policyDigest: digest,
    choice: { destination: "cloud", source: "opencode_go", model: "glm-5.2", effort: "high" },
  });
  add("destination-cloud-opencode-go-13.request.json", "destination.choice.write", {
    profile: "atum.model-choice/1.3", requestId, expectedRevision: 3,
    policyDigest: digest,
    choice: { destination: "cloud", source: "opencode_go", model: "glm-5.2", effort: "high" },
  });
  add("destination-mac-opencode-go.request.json", "destination.choice.write", {
    profile: "atum.model-choice/1.4", requestId, expectedRevision: 3,
    policyDigest: digest,
    choice: { destination: "mac:mini-a", source: "opencode_go", model: "glm-5.2", effort: "high" },
  }, "reject", "variant");
  add("destination-cloud-opencode-go-max.request.json", "destination.choice.write", {
    profile: "atum.model-choice/1.4", requestId, expectedRevision: 3,
    policyDigest: digest,
    choice: { destination: "cloud", source: "opencode_go", model: "glm-5.2", effort: "max" },
  }, "reject", "variant");
  add("destination-cloud-opencode-go-secret.request.json", "destination.choice.write", {
    profile: "atum.model-choice/1.4", requestId, expectedRevision: 3,
    policyDigest: digest,
    choice: { destination: "cloud", source: "opencode_go", model: "glm-5.2", effort: "high" },
    accessToken: "synthetic-only",
  }, "reject", "forbidden_field");
  add("destination-subscription.snapshot.json", "destination.snapshot", {
    ...snapshot, profile: "atum.model-choice/1.4",
    choices: [{ destination: "cloud", source: "opencode_go", model: "glm-5.2", effort: "high" },
      ...snapshot.choices.filter((choice) => choice.destination !== "cloud")],
  });
  add("destination-subscription-bad-model.snapshot.json", "destination.snapshot", {
    ...snapshot, profile: "atum.model-choice/1.4",
    choices: [{ destination: "cloud", source: "opencode_go", model: "glm 5.2", effort: "high" }],
  }, "reject", "variant");
  add("grant-subscription.response.json", "managed.grant", {
    profile: "atum.model-grant/1", state: "active", source: "opencode_go",
    alias: "glm-5.2", model: "glm-5.2", effort: "high",
    policyDigest: subscriptionDigest, contextBudget: 131072, outputBudget: 16384,
    maxTurnMicroProtons: 0, connectionRevision: 1,
  });
  add("grant-subscription-protons.response.json", "managed.grant", {
    profile: "atum.model-grant/1", state: "active", source: "opencode_go",
    alias: "glm-5.2", model: "glm-5.2", effort: "high",
    policyDigest: subscriptionDigest, contextBudget: 131072, outputBudget: 16384,
    maxTurnMicroProtons: 1, connectionRevision: 1,
  }, "reject", "variant");
  add("grant-subscription-atum-source.response.json", "managed.grant", {
    profile: "atum.model-grant/1", state: "active", source: "atum",
    connectionId: "opencode-go", alias: "glm-5.2", model: "glm-5.2", effort: "high",
    policyDigest: subscriptionDigest, contextBudget: 131072, outputBudget: 16384,
    maxTurnMicroProtons: 0, connectionRevision: 1,
  }, "reject", "variant");

  return { dir: "spec/model-choice/v1.4", carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract, subscriptionDigest) };
}

function readme(c, subscriptionDigest) {
  return `# \`atum.model-choice/1.4\`: the account-wide subscription source

- **Row:** ${c.row}. Authored 2026-10-28 on \`feat/subscriptions-r1\`.
- **Base:** \`atum.model-choice/1.3\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every 1.3 type, message, route, parameter, state machine and fixture is carried unchanged.
- **Scope:** contract-first records only. Shell storage, the subscription edge and consumer changes land separately.
- **Status:** frozen when merged; never edited after.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers).

## The one new choice

A **cloud** destination may name \`source: opencode_go\` with a model from the server-owned
\`atum.provider-connections/1\` catalogue and one managed effort. That is the owner's own OpenCode
Go subscription: it is account-wide, it charges zero Atum Protons, and the provider key never
crosses this contract. A Mac destination may not name it in R1; ChatGPT-plan and own-key choices
stay exactly as 1.3 wrote them. The one-choice-per-destination rule is unchanged.

## The subscription grant

A live subscription choice resolves to \`atum.model-grant/1\` with \`source: opencode_go\`, the exact
model and effort, the catalogue digest \`${subscriptionDigest}\`, the model's context/output budgets
and \`maxTurnMicroProtons: 0\`. The dispatch carries that shape in \`atum.cloud-execution/1.13\`.
The managed Proton gateway refuses it, so there is no path from this grant to Atum billing.

If the connection is revoked, replaced or unavailable, the grant is \`unavailable\` with reason
\`provider_unavailable\`. It never silently becomes an Atum grant. Switching back to Atum is an
explicit owner write that clears the subscription choice.

## Compatibility

The two profile literals widen to accept \`atum.model-choice/1.3\` and \`/1.4\`. A 1.3 consumer
keeps validating 1.3 snapshots; a consumer that validates 1.4 also accepts the 1.3 shape and the
new subscription variant. \`byoProvider\` gains \`opencode_go\` in the same additive way.
`;
}
