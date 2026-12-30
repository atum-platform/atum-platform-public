// atum.cloud-execution/1.14 — R2 dispatches a ChatGPT-plan grant to the device relay.
import { arr, bool, constant, enumOf, int, obj, ref, str } from "./lib.mjs";
import { buildCloudExecution113 } from "./pack-cloud-execution-1-13.mjs";

const BASE_DIR = "spec/cloud-execution/v1.13";
const MODEL = "^[A-Za-z0-9][A-Za-z0-9._/-]*$";

export function buildCloudExecution114({ base }) {
  const v113 = buildCloudExecution113({ base });
  const basePin = base(BASE_DIR);
  const choice = base("spec/model-choice/v1.5");
  const relay = base("spec/chatgpt-relay/v1");
  const contract = structuredClone(v113.contract);
  contract.version = "1.14";
  contract.base = { contract: "atum.cloud-execution/1.13", path: BASE_DIR, sha256: basePin.digest,
    rule: "additive: every 1.13 type, message and fixture is carried unchanged; 1.14 adds the ChatGPT relay dispatch" };
  contract.row = "Owner 2026-10-27/28 R2: a zero-Proton ChatGPT-plan dispatch bound to one relay Mac";
  contract.dependencies = [...(contract.dependencies ?? []),
    { contract: "atum.model-choice/1.5", path: "spec/model-choice/v1.5", sha256: choice.digest },
    { contract: "atum.chatgpt-relay/1", path: "spec/chatgpt-relay/v1", sha256: relay.digest }];
  contract.amendments = [...(contract.amendments ?? []), { id: "A18", sections: ["§6.3", "§6.4"],
    change: "source chatgpt_plan dispatches one singleton, zero-Proton grant bound to relayDeviceServiceId and relayRevision. The controller routes it only to the device relay; an offline Mac is a terminal wait state and never a managed-gateway retry or Atum-billed fallback" }];
  contract.types.chatgpt_relay_model_grant = obj({
    token: str(43, 43, "^[A-Za-z0-9_-]{43}$"), expiresAt: ref("timestamp_ms"), source: constant("chatgpt_plan"),
    aliases: arr(str(1, 200, MODEL), { min: 1, max: 1, unique: true }), alias: str(1, 200, MODEL),
    model: str(1, 200, MODEL), effort: enumOf(["low", "medium", "high"]), policyDigest: ref("sha256_hex"),
    contextBudget: int(1, 2_000_000), outputBudget: int(1, 200_000), maxTurnMicroProtons: constant(0),
    relayRevision: int(1, 9007199254740991), relayDeviceServiceId: ref("uuid"),
  });
  contract.types.chatgpt_relay_sandbox = obj({
    envBase: constant("controller_broker"), envKey: constant("opaque_turn_grant"), envAlias: constant("selected_model"),
    oauthOnMacOnly: bool, atumBilling: bool, fallback: constant("none"),
  });
  contract.messages["chatgpt-relay.dispatch.response"] = { direction: "platform_to_controller", schema: obj({
    invocationId: ref("uuid"), state: constant("dispatched"), expiresAt: ref("timestamp_ms"),
    grants: obj({ model: ref("chatgpt_relay_model_grant") }), budget: obj({
      reservationId: ref("uuid"), funding: enumOf(["trial", "wallet"]), ceilingMicroProtons: int(1, 20_000_000_000),
      computeSeconds: int(1, 86_400), firstAdmission: bool,
    }),
  }, undefined, true) };
  contract.messages["chatgpt-relay.sandbox.vectors"] = { direction: "conformance",
    schema: obj({ vectors: arr(ref("chatgpt_relay_sandbox"), { min: 1, max: 4, unique: true }) }) };

  const fixtures = { ...v113.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    fixtures[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const dispatch = { invocationId: "11111111-1111-4111-8111-111111111111", state: "dispatched",
    expiresAt: 1_793_148_000_000, grants: { model: { token: "R".repeat(43), expiresAt: 1_793_148_000_000,
      source: "chatgpt_plan", aliases: ["gpt-5.6-luna"], alias: "gpt-5.6-luna", model: "gpt-5.6-luna",
      effort: "medium", policyDigest: relay.digest, contextBudget: 196608, outputBudget: 16384,
      maxTurnMicroProtons: 0, relayRevision: 1,
      relayDeviceServiceId: "22222222-2222-4222-8222-222222222222" } },
    budget: { reservationId: "33333333-3333-4333-8333-333333333333", funding: "wallet",
      ceilingMicroProtons: 5_000_000, computeSeconds: 120, firstAdmission: true } };
  add("chatgpt-relay-dispatch.response.json", "chatgpt-relay.dispatch.response", dispatch);
  add("chatgpt-relay-dispatch-protons.response.json", "chatgpt-relay.dispatch.response",
    { ...dispatch, grants: { model: { ...dispatch.grants.model, maxTurnMicroProtons: 1 } } }, "reject", "const");
  add("chatgpt-relay-sandbox.vectors.json", "chatgpt-relay.sandbox.vectors", { vectors: [{
    envBase: "controller_broker", envKey: "opaque_turn_grant", envAlias: "selected_model",
    oauthOnMacOnly: true, atumBilling: false, fallback: "none",
  }] });
  return { dir: "spec/cloud-execution/v1.14", carriesBase: BASE_DIR, contract, fixtures,
    readme: `# \`atum.cloud-execution/1.14\`: ChatGPT plan relay dispatch\n\nThis additive R2 version carries 1.13 byte for byte. A \`chatgpt-relay.dispatch.response\` binds the zero-Proton model grant to one selected owner Mac. The sandbox still receives only the controller broker URL, the opaque turn token and the selected alias. The controller forwards the bounded call over the authenticated device transport; OAuth stays on the Mac. Offline, revoked or disabled relays are terminal and never fall back to Atum billing.\n` };
}
