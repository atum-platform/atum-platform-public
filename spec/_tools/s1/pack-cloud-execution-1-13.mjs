// atum.cloud-execution/1.13 — the subscription model grant on a cloud dispatch (R1: OpenCode Go).
//
// 1.12 is frozen. 1.13 is additive: every 1.12 type, message, invariant, state machine and fixture
// is carried unchanged. It adds one dispatch response whose grant names source opencode_go and one
// conformance vector for the closed sandbox environment. The provider key never enters either.
import { arr, bool, constant, enumOf, int, obj, ref, str } from "./lib.mjs";
import { buildCloudExecution112 } from "./pack-cloud-execution-1-12.mjs";

const BASE_DIR = "spec/cloud-execution/v1.12";
const PROVIDER_DIR = "spec/provider-connections/v1";
const CHOICE_DIR = "spec/model-choice/v1.4";
const MODEL_PATTERN = "^[A-Za-z0-9][A-Za-z0-9._/-]*$";

export function buildCloudExecution113({ base }) {
  const v112 = buildCloudExecution112({ base });
  const basePin = base(BASE_DIR);
  const provider = base(PROVIDER_DIR);
  const choice = base(CHOICE_DIR);
  const contract = structuredClone(v112.contract);
  contract.version = "1.13";
  contract.base = {
    contract: "atum.cloud-execution/1.12", path: BASE_DIR, sha256: basePin.digest,
    rule: "additive: every 1.12 type, message, invariant and fixture is carried unchanged; 1.13 adds the subscription model grant and its dispatch response",
  };
  contract.row = "Owner 2026-10-27 account-wide subscriptions, R1: the OpenCode Go subscription grant on a cloud turn";
  contract.dependencies = [
    ...(v112.contract.dependencies ?? []),
    { contract: "atum.provider-connections/1", path: PROVIDER_DIR, sha256: provider.digest },
    { contract: "atum.model-choice/1.4", path: CHOICE_DIR, sha256: choice.digest },
  ];
  contract.amendments = [...contract.amendments,
    {
      id: "A17",
      sections: ["§6.3", "§6.4"],
      change: "when the agent's live cloud destination choice is source opencode_go, the platform returns subscription.dispatch.response: one singleton grant whose token is opaque, whose alias and model are the selected subscription model, whose policyDigest is the server-owned provider catalogue digest, whose context/output budgets are that model's catalogue row, whose maxTurnMicroProtons is exactly 0, and whose connectionRevision is the live connection revision. The controller sets the existing three ATUM_MODEL_* names only: base URL = the platform subscription edge (derived from source, never on the wire), key = the opaque grant token, alias = the model. The provider key, the connection ciphertext and every Atum Proton reservation for the model stay outside the controller and the sandbox. A revoked connection makes the grant unavailable (provider_unavailable); it is never replaced by an Atum grant",
    },
  ];
  contract.types = {
    ...contract.types,
    subscription_model_grant: obj({
      token: str(43, 43, "^[A-Za-z0-9_-]{43}$"),
      expiresAt: ref("timestamp_ms"),
      source: constant("opencode_go"),
      aliases: arr(str(1, 200, MODEL_PATTERN), { min: 1, max: 1, unique: true }),
      alias: str(1, 200, MODEL_PATTERN),
      model: str(1, 200, MODEL_PATTERN),
      effort: enumOf(["low", "medium", "high"]),
      policyDigest: ref("sha256_hex"),
      contextBudget: int(1, 2_000_000),
      outputBudget: int(1, 2_000_000),
      maxTurnMicroProtons: constant(0),
      connectionRevision: int(1, 9007199254740991),
    }),
    subscription_sandbox: obj({
      envBase: constant("platform_subscription_edge"),
      envKey: constant("opaque_turn_grant"),
      envAlias: constant("selected_model"),
      atumBilling: bool,
      fallback: constant("none"),
      durableProviderKey: bool,
    }),
  };
  contract.messages = {
    ...contract.messages,
    "subscription.dispatch.response": { direction: "platform_to_controller", schema: obj({
      invocationId: ref("uuid"),
      state: constant("dispatched"),
      expiresAt: ref("timestamp_ms"),
      grants: obj({ model: ref("subscription_model_grant") }),
      budget: obj({
        reservationId: ref("uuid"),
        funding: enumOf(["trial", "wallet"]),
        ceilingMicroProtons: int(1, 20_000_000_000),
        computeSeconds: int(1, 86_400),
        firstAdmission: bool,
      }),
    }, undefined, true) },
    "subscription.sandbox.vectors": { direction: "conformance",
      schema: obj({ vectors: arr(ref("subscription_sandbox"), { min: 1, max: 4, unique: true }) }) },
  };

  const fixtures = { ...v112.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const digest = "3fd4371d5e5006735eabe91264ac4b67f55c1a9c12c0ddca37863998cba8cac0";
  const dispatch = {
    invocationId: "11111111-1111-4111-8111-111111111111",
    state: "dispatched",
    expiresAt: 1_793_148_000_000,
    grants: { model: {
      token: "A".repeat(43), expiresAt: 1_793_148_000_000, source: "opencode_go",
      aliases: ["glm-5.2"], alias: "glm-5.2", model: "glm-5.2",
      effort: "high", policyDigest: digest, contextBudget: 131072, outputBudget: 16384,
      maxTurnMicroProtons: 0, connectionRevision: 1,
    } },
    budget: { reservationId: "22222222-2222-4222-8222-222222222222", funding: "wallet",
      ceilingMicroProtons: 5_000_000, computeSeconds: 120, firstAdmission: true },
  };
  add("subscription-dispatch.response.json", "subscription.dispatch.response", dispatch);
  add("subscription-dispatch-protons.response.json", "subscription.dispatch.response",
    { ...dispatch, grants: { model: { ...dispatch.grants.model, maxTurnMicroProtons: 1 } } },
    "reject", "const");
  add("subscription-dispatch-atum-source.response.json", "subscription.dispatch.response",
    { ...dispatch, grants: { model: { ...dispatch.grants.model, source: "atum" } } },
    "reject", "const");
  add("subscription-sandbox.vectors.json", "subscription.sandbox.vectors", { vectors: [
    { envBase: "platform_subscription_edge", envKey: "opaque_turn_grant", envAlias: "selected_model",
      atumBilling: false, fallback: "none", durableProviderKey: false },
  ] });
  add("subscription-sandbox-provider-key.vectors.json", "subscription.sandbox.vectors", { vectors: [
    { envBase: "platform_subscription_edge", envKey: "provider_key", envAlias: "selected_model",
      atumBilling: false, fallback: "none", durableProviderKey: true },
  ] }, "reject", "const");

  return { dir: "spec/cloud-execution/v1.13", carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.13\`: the subscription grant on a cloud turn

- **Row:** ${c.row}. Authored 2026-10-28 on \`feat/subscriptions-r1\`.
- **Base:** \`atum.cloud-execution/1.12\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every 1.12 type, message, invariant and fixture is carried unchanged.
- **Dependencies:** \`atum.provider-connections/1\` and \`atum.model-choice/1.4\`.
- **Status:** frozen when merged; never edited after.
- **Checked by** \`pnpm verify:s1-contracts\`.

## The new dispatch

A turn whose live cloud destination choice is \`source: opencode_go\` is dispatched with
\`subscription.dispatch.response\`. Its grant is a turn-scoped opaque token, the selected model and
effort, the provider catalogue digest, the model's exact budgets and \`maxTurnMicroProtons: 0\`.
There is no managed alias, no Atum policy digest and no Proton model spend.

## What the sandbox receives

Exactly the existing three names: \`ATUM_MODEL_BASE_URL\` (the platform subscription edge, derived
from \`source\` and never carried on the wire), \`ATUM_MODEL_KEY\` (the opaque grant token, whose
digest the platform stores) and \`ATUM_MODEL_ALIAS\` (the selected model). The provider key is
never in the controller, the sandbox, a home, an archive, an export, the model context, a log or
an error. A durable provider key is a refusal, and so is any fallback to Atum billing.

## Failure

If the connection is revoked, replaced or unavailable, dispatch does not silently choose Atum. The
grant resolution is \`unavailable\` with reason \`provider_unavailable\`, and the edge answers a
revoked grant with its closed connection reason. Consumers must surface that state plainly.

## Compatibility

The managed lineup, Google-protected, daily-cap and all earlier dispatch messages are carried byte
for byte. A controller that knows only 1.12 keeps validating 1.12; a controller that validates
1.13 also accepts the subscription response. Acting on it is a controller change recorded in the
platform session log, not implied by this pack.
`;
}
