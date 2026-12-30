// atum.cloud-execution/1.8 — H-G's protected Google grant and closed sandbox
// environment. This is a strict special case beside H-M's singleton grant.
import { arr, constant, enumOf, int, obj, ref, str } from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";
import { buildCloudExecution17 } from "./pack-cloud-execution-1-7.mjs";

const BASE_DIR = "spec/cloud-execution/v1.7";
const GOOGLE_DIR = "spec/google-connection/v1";
const TOKEN = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
const CONTEXT = 1_032_192;
const OUTPUT = 16_384;
const MAX_HOLD = 17_040_015_360;
const CEILING = 20_000_000_000;

export function buildCloudExecution18({ base }) {
  const v17 = buildCloudExecution17({ base });
  const contract = structuredClone(v17.contract);
  contract.version = "1.8";
  contract.base = { contract: "atum.cloud-execution/1.7", path: BASE_DIR, sha256: base(BASE_DIR).digest,
    rule: "additive: every 1.7 amendment, type, message, invariant and fixture is carried unchanged; H-G adds one strict google-protected grant and closed env vector" };
  contract.dependencies = [{ contract: "atum.google-connection/1", path: GOOGLE_DIR, sha256: base(GOOGLE_DIR).digest }];
  contract.row = "H-G / CP-P4 protected Google routing for canonical Main";
  contract.amendments = [...contract.amendments,
    { id: "A7", sections: ["§6.3", "§6.4"], change: "for canonical Main with a ready account Google grant or durable latch, DA issues only the strict google-protected grant from turn start; saved H-M choice remains stored but inactive and clients surface google_protected_only; every other agent remains not_eligible until P-D12" },
    { id: "A8", sections: ["§6.4"], change: "the cloud sandbox accepts exactly ATUM_GOOGLE_FENCE_ROUTE, ATUM_GOOGLE_LATCHED, ATUM_GOOGLE_TOOLS_URL and ATUM_GOOGLE_TOOLS_TOKEN as optional Google entries; the access token is memory-only, refresh credentials never enter controller or sandbox, and a latched turn refuses broad egress tools" },
  ];
  contract.types = { ...contract.types,
    google_protected_grant: obj({ token: str(undefined, undefined, "[A-Za-z0-9_-]{43}"), expiresAt: ref("timestamp_ms"),
      aliases: arr(constant("google-protected"), { min: 1, max: 1, unique: true }), alias: constant("google-protected"),
      model: constant("google-protected"), googlePolicy: constant("limited_use_v1"), latchState: enumOf(["eligible", "latched"]),
      contextBudget: constant(CONTEXT), outputBudget: constant(OUTPUT), maxTurnMicroProtons: int(1, MAX_HOLD),
      ceilingMicroProtons: int(1, CEILING), funding: enumOf(["trial", "wallet"]) }),
    google_env_vector: obj({ name: enumOf(["ATUM_GOOGLE_FENCE_ROUTE", "ATUM_GOOGLE_LATCHED", "ATUM_GOOGLE_TOOLS_URL", "ATUM_GOOGLE_TOOLS_TOKEN"]),
      custody: enumOf(["configuration", "derived_boolean", "memory_only"]), sandboxPersistence: constant("none") }),
  };
  contract.messages = { ...contract.messages,
    "google.dispatch.response": { direction: "platform_to_controller", schema: obj({ invocationId: ref("uuid"),
      state: constant("dispatched"), expiresAt: ref("timestamp_ms"), grants: obj({ model: ref("google_protected_grant") }),
      budget: obj({ reservationId: ref("uuid"), funding: enumOf(["trial", "wallet"]), ceilingMicroProtons: int(1, CEILING),
        computeSeconds: int(1, 86_400), firstAdmission: { type: "boolean" } }) }, undefined, true) },
    "google.sandbox-env.vectors": { direction: "conformance", schema: obj({ vectors: arr(ref("google_env_vector"), { min: 4, max: 4, unique: true }) }) },
    "google.routing.vector": { direction: "conformance", schema: obj({ approvedAgentRole: constant("main"),
      beforeFirstReadAlias: constant("google-protected"), afterFirstReadAlias: constant("google-protected"),
      afterDisconnectAlias: constant("google-protected"), savedManagedChoiceRetained: constant(true),
      otherAgents: constant("not_eligible") }) },
  };
  contract.invariants = [...contract.invariants,
    { id: "google_grant.expires_with_task", message: "google.dispatch.response", op: "same", left: "grants.model.expiresAt", right: "expiresAt", required: true },
    { id: "google_grant.funding_matches_budget", message: "google.dispatch.response", op: "same", left: "grants.model.funding", right: "budget.funding", required: true },
    { id: "google_grant.ceiling_within_budget", message: "google.dispatch.response", op: "le", left: "grants.model.ceilingMicroProtons", right: ["budget.ceilingMicroProtons"], required: true },
    { id: "google_grant.max_turn_within_budget", message: "google.dispatch.response", op: "le", left: "grants.model.maxTurnMicroProtons", right: ["budget.ceilingMicroProtons"], required: true },
  ];

  const fixtures = { ...v17.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const expiresAt = T0 + 7_200_000;
  const response = latchState => ({ invocationId: ID.invocation, state: "dispatched", expiresAt,
    grants: { model: { token: TOKEN, expiresAt, aliases: ["google-protected"], alias: "google-protected",
      model: "google-protected", googlePolicy: "limited_use_v1", latchState, contextBudget: CONTEXT,
      outputBudget: OUTPUT, maxTurnMicroProtons: MAX_HOLD, ceilingMicroProtons: CEILING, funding: "trial" } },
    budget: { reservationId: "b1d3f5a7-c9e1-4b3d-8f5a-7c9e1b3d5fbd", funding: "trial",
      ceilingMicroProtons: CEILING, computeSeconds: 7_200, firstAdmission: false } });
  add("google-dispatch-eligible.response.json", "google.dispatch.response", response("eligible"));
  add("google-dispatch-latched.response.json", "google.dispatch.response", response("latched"));
  add("google-dispatch-managed-alias.response.json", "google.dispatch.response",
    { ...response("latched"), grants: { model: { ...response("latched").grants.model, alias: "nguyet-thuc",
      aliases: ["nguyet-thuc"], model: "nguyet-thuc" } } }, "reject", "const");
  add("google-dispatch-over-budget.response.json", "google.dispatch.response",
    { ...response("latched"), budget: { ...response("latched").budget, ceilingMicroProtons: 10_000_000_000 } },
    "reject", "invariant");
  add("google-sandbox-env.vectors.json", "google.sandbox-env.vectors", { vectors: [
    { name: "ATUM_GOOGLE_FENCE_ROUTE", custody: "configuration", sandboxPersistence: "none" },
    { name: "ATUM_GOOGLE_LATCHED", custody: "derived_boolean", sandboxPersistence: "none" },
    { name: "ATUM_GOOGLE_TOOLS_URL", custody: "configuration", sandboxPersistence: "none" },
    { name: "ATUM_GOOGLE_TOOLS_TOKEN", custody: "memory_only", sandboxPersistence: "none" },
  ] });
  add("google-routing.vector.json", "google.routing.vector", { approvedAgentRole: "main",
    beforeFirstReadAlias: "google-protected", afterFirstReadAlias: "google-protected",
    afterDisconnectAlias: "google-protected", savedManagedChoiceRetained: true, otherAgents: "not_eligible" });
  return { dir: "spec/cloud-execution/v1.8", carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.8\`: H-G protected Google grant

- **Row:** ${c.row}. Authored on 2026-10-15.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`.
- **Google dependency:** \`${c.dependencies[0].contract}\`, pin \`${c.dependencies[0].sha256}\`.
- **Boundary:** contract and synthetic fixtures only. No OAuth flow, token mint, alias activation, route, migration or provider call is included.

## Conservative Main-only rule

Until P-D12 is approved, only canonical Main may receive Google tools. When its
account connection is ready—or its one-way latch already exists—DA starts the
turn with one \`google-protected\` alias. It never widens the H-M singleton into
an arbitrary set and never sends a first Google read to an ordinary managed
model. The saved H-M choice remains stored for a future policy change, but it is
inactive and the owner surfaces \`google_protected_only\`.

Disconnect removes the connection but not the latch, so later turns remain on
the reviewed protected route. Other agents are \`not_eligible\`, not silently
latched or given Google credentials.

## Closed environment

The four entries in \`google-sandbox-env.vectors.json\` are the complete optional
Google environment. Only the short-lived access credential is memory-only; no
refresh credential enters the controller or sandbox. A latched sandbox refuses
broad egress tools. No cloud ChatGPT credential or subscription path is added.

## Consumer and rollback order

Controller, Hermes fence and desktop/mobile status consumers must accept this
contract before the provider turns on token minting. Rollback closes connect and
token routes while retaining the latch and the documented local Desktop-client
fallback; it never restores ordinary model routing to a latched agent.
`;
}
