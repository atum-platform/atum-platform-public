// atum.model-choice/1.5 — R2 adds a cloud ChatGPT-plan source bound to one relay Mac. This is a
// deliberate semantic supersession of 1.4's cloud-ChatGPT reject fixture, not an additive pack.
import { constant, enumOf, int, obj, ref } from "./lib.mjs";
import { buildModelChoice14 } from "./pack-model-choice-1-4.mjs";

const BASE_DIR = "spec/model-choice/v1.4";

export function buildModelChoice15({ base }) {
  const v14 = buildModelChoice14({ base });
  const basePin = base(BASE_DIR);
  const relay = base("spec/chatgpt-relay/v1");
  const contract = structuredClone(v14.contract);
  contract.version = "1.5";
  contract.base = { contract: "atum.model-choice/1.4", path: BASE_DIR, sha256: basePin.digest,
    rule: "superseding: 1.4 is unchanged; 1.5 preserves its accepted shapes but deliberately replaces the cloud-ChatGPT rejection with the relay-bound source" };
  contract.row = "Owner 2026-10-27/28 R2: source-aware ChatGPT-plan choice for cloud agents through one owner Mac";
  contract.dependencies = [...(contract.dependencies ?? []),
    { contract: "atum.chatgpt-relay/1", path: "spec/chatgpt-relay/v1", sha256: relay.digest }];
  contract.amendments = [...(contract.amendments ?? []), {
    id: "CHATGPT-RELAY-SOURCE",
    change: "a cloud destination may name source chatgpt_plan only while the owner has one active relay Mac and that Mac advertises the selected model. The grant binds the relay device and relay revision, spends zero Atum Protons, and never falls back to source atum when the Mac is offline or the relay is disabled",
  }];
  contract.types.chatgpt_relay_source = constant("chatgpt_plan");
  contract.types.destination_choice.anyOf.push({ type: "object", required: {
    destination: { const: "cloud" }, source: ref("chatgpt_relay_source"), model: ref("modelRef"), effort: ref("managed_effort"),
  } });
  contract.types.managedGrant.anyOf.push({ type: "object", required: {
    profile: { const: "atum.model-grant/1" }, state: { const: "active" }, source: ref("chatgpt_relay_source"),
    alias: ref("modelRef"), model: ref("modelRef"), effort: ref("managed_effort"), policyDigest: ref("sha256"),
    contextBudget: ref("positiveTokens"), outputBudget: ref("positiveTokens"), maxTurnMicroProtons: int(0, 0),
    relayRevision: int(1, 9007199254740991), relayDeviceServiceId: ref("agentPrincipal"),
  } });
  const profiles = enumOf(["atum.model-choice/1.3", "atum.model-choice/1.4", "atum.model-choice/1.5"]);
  contract.messages["destination.choice.write"].schema.required.profile = profiles;
  contract.messages["destination.snapshot"].schema.required.profile = profiles;

  const fixtures = Object.fromEntries(Object.entries(v14.fixtures)
    .filter(([file]) => file !== "fixtures/destination-cloud-chatgpt.request.json"));
  const add = (file, message, value, expect = "accept", violation) => {
    fixtures[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const requestId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const policyDigest = "3fd4371d5e5006735eabe91264ac4b67f55c1a9c12c0ddca37863998cba8cac0";
  const relayDigest = relay.digest;
  const device = "22222222-2222-4222-8222-222222222222";
  const snapshot = JSON.parse(basePin.files.get("fixtures/destination-subscription.snapshot.json").toString("utf8"));
  add("destination-cloud-chatgpt-relay.request.json", "destination.choice.write", {
    profile: "atum.model-choice/1.5", requestId, expectedRevision: 4, policyDigest,
    choice: { destination: "cloud", source: "chatgpt_plan", model: "gpt-5.6-luna", effort: "medium" },
  });
  add("destination-cloud-chatgpt.request.json", "destination.choice.write", {
    profile: "atum.model-choice/1.3", requestId, expectedRevision: 3, policyDigest,
    choice: { destination: "cloud", source: "chatgpt_plan", model: "gpt-5.6-luna", effort: "medium" },
  });
  add("destination-chatgpt-relay.snapshot.json", "destination.snapshot", {
    ...snapshot, profile: "atum.model-choice/1.5",
    choices: [{ destination: "cloud", source: "chatgpt_plan", model: "gpt-5.6-luna", effort: "medium" },
      ...snapshot.choices.filter(choice => choice.destination !== "cloud")],
  });
  add("grant-chatgpt-relay.response.json", "managed.grant", {
    profile: "atum.model-grant/1", state: "active", source: "chatgpt_plan", alias: "gpt-5.6-luna",
    model: "gpt-5.6-luna", effort: "medium", policyDigest: relayDigest, contextBudget: 196608,
    outputBudget: 16384, maxTurnMicroProtons: 0, relayRevision: 1, relayDeviceServiceId: device,
  });
  add("grant-chatgpt-relay-protons.response.json", "managed.grant", {
    profile: "atum.model-grant/1", state: "active", source: "chatgpt_plan", alias: "gpt-5.6-luna",
    model: "gpt-5.6-luna", effort: "medium", policyDigest: relayDigest, contextBudget: 196608,
    outputBudget: 16384, maxTurnMicroProtons: 1, relayRevision: 1, relayDeviceServiceId: device,
  }, "reject", "variant");
  return { dir: "spec/model-choice/v1.5", contract, fixtures,
    readme: `# \`atum.model-choice/1.5\`: ChatGPT plan through one relay Mac\n\nThis R2 version preserves 1.4's accepted shapes and deliberately supersedes its cloud-ChatGPT rejection: \`source: chatgpt_plan\` is now valid for a cloud destination only through the relay contract. A live grant names the selected owner device service and relay revision, costs zero Atum Protons, and becomes unavailable when the relay is disabled, transferred, revoked, disconnected, or offline. No credential crosses the contract and no failure changes the source to Atum.\n` };
}
