// atum.cloud-execution/1.6 — P2.4's two-hour execution window. The existing
// wire shapes remain; this version freezes the values and rollout dependency.
import { arr, constant, enumOf, int, obj, ref } from "./lib.mjs";

const BASE_DIR = "spec/cloud-execution/v1.5";
const TWO_HOURS_MS = 7_200_000;

export function buildCloudExecution16({ base }) {
  const b = base(BASE_DIR);
  const contract = {
    contract_id: "atum.cloud-execution",
    version: "1.6",
    status: "frozen",
    base: {
      contract: "atum.cloud-execution/1.5",
      path: BASE_DIR,
      sha256: b.digest,
      rule: "additive text-and-value amendment: every earlier shape, message, invariant, machine and fixture remains; only the successful task window widens",
    },
    row: "Cloud parity P2.4: two-hour invocation, occurrence and platform-route execution window",
    amendments: [
      { id: "A1", sections: ["§6.1", "§9"], change: "a successfully dispatched turn or scheduled occurrence may remain live for at most 7,200,000 ms; the model grant never outlives that task and all existing stop, lease, funding and expiry fences remain" },
      { id: "A2", sections: ["§6.1", "§10"], change: "platform-route dispatch and its client fallback cover the same two-hour task window; the pre-dispatch claim remains short and replay-safe, and a lost dispatch response remains uncertain rather than retried" },
      { id: "A3", sections: ["§6.2"], change: "production computeSeconds may move from 1,800 to 7,200 only in the serialized money-policy operation; this contract does not change that row or authorize the switch" },
    ],
    types: {
      execution_window_vector: obj({
        path: enumOf(["turn", "occurrence", "platform_route"]),
        taskWindowMs: constant(TWO_HOURS_MS),
        grantMaxMs: constant(TWO_HOURS_MS),
        lostDispatch: constant("uncertain_no_retry"),
        activeTermRequired: constant(true),
      }, {
        catchupWindowMs: int(120_000, TWO_HOURS_MS),
        clientFallbackMinMs: int(TWO_HOURS_MS, 86_400_000),
      }),
    },
    directions: { conformance: { description: "Synthetic timing vectors, never a wire payload.", forbidden_fields: [] } },
    messages: {
      "execution.window.vectors": {
        direction: "conformance",
        schema: obj({ vectors: arr(ref("execution_window_vector"), { min: 3, max: 3, unique: true }) }),
      },
    },
    invariants: [],
    state_machines: {},
  };
  const fixtures = {
    "fixtures/execution-window.vectors.json": { message: "execution.window.vectors", expect: "accept", value: { vectors: [
      { path: "turn", taskWindowMs: TWO_HOURS_MS, grantMaxMs: TWO_HOURS_MS,
        lostDispatch: "uncertain_no_retry", activeTermRequired: true },
      { path: "occurrence", taskWindowMs: TWO_HOURS_MS, grantMaxMs: TWO_HOURS_MS,
        lostDispatch: "uncertain_no_retry", activeTermRequired: true, catchupWindowMs: TWO_HOURS_MS },
      { path: "platform_route", taskWindowMs: TWO_HOURS_MS, grantMaxMs: TWO_HOURS_MS,
        lostDispatch: "uncertain_no_retry", activeTermRequired: true, clientFallbackMinMs: 7_230_000 },
    ] } },
    "fixtures/execution-window-30m.vectors.json": { message: "execution.window.vectors", expect: "reject", violation: "const", value: { vectors: [
      { path: "turn", taskWindowMs: 1_800_000, grantMaxMs: 1_800_000,
        lostDispatch: "uncertain_no_retry", activeTermRequired: true },
      { path: "occurrence", taskWindowMs: TWO_HOURS_MS, grantMaxMs: TWO_HOURS_MS,
        lostDispatch: "uncertain_no_retry", activeTermRequired: true, catchupWindowMs: TWO_HOURS_MS },
      { path: "platform_route", taskWindowMs: TWO_HOURS_MS, grantMaxMs: TWO_HOURS_MS,
        lostDispatch: "uncertain_no_retry", activeTermRequired: true, clientFallbackMinMs: 7_230_000 },
    ] } },
  };
  return { dir: "spec/cloud-execution/v1.6", carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.6\`: one two-hour execution window

- **Row:** ${c.row}. Authored on 2026-10-15.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every earlier contract rule remains.
- **Boundary:** contract and timing fixtures only. No SQL body, policy row, deployment or money switch is changed here.
- **Consumers:** DA invocation/occurrence/platform-route wrappers, cloud controller and desktop fallback timing.

## Frozen behavior

A successful dispatch may run for at most 7,200,000 ms on each of the three paths in
\`execution-window.vectors.json\`. Its model grant never outlives the task. The
short claim remains a pre-dispatch fence; a lost dispatch response remains uncertain
and is never replayed merely because the larger window exists.

The production dispatch policy's \`computeSeconds\` must be changed to 7,200 only in
the separately authorized serialized money operation, with its old value recorded.
Leaving it at 1,800 makes the two-hour source inert rather than inventing free compute.

## Rollout and rollback

Provider SQL is authored from the exact current wrapped bodies after all applied
predecessors. Controller and desktop consumers learn the two-hour bound before the
policy switch. Rollback restores the exact prior bodies and 1,800-second policy only
after live two-hour work has drained; it never shortens an already issued task in place.
`;
}
