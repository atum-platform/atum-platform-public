// atum.agent-home/1.6 — widen R3's cloud requeue response/resume attempt for runs that
// provably had no effect, and replace the two-requeue policy for those runs with the
// controller's age windows. The effectful two-requeue fence remains unchanged.
import { buildAgentHome13 } from "./pack-agent-home-1-3.mjs";
import { registerIntro } from "./readme.mjs";

const BASE_DIR = "spec/agent-home/v1.3";
export const NONE_REQUEUE_ATTEMPT_MAX = 100;
export const CHAT_NONE_RETRY_WINDOW_MS = 30 * 60 * 1_000;
export const OCCURRENCE_NONE_RETRY_WINDOW_MS = 5 * 60 * 1_000;

export function buildAgentHome16({ base }) {
  const v13 = buildAgentHome13({ base });
  const contract = structuredClone(v13.contract);

  if (contract.contract_id !== "atum.agent-home" || contract.version !== "1.3")
    throw new Error(`${BASE_DIR} is not atum.agent-home/1.3`);

  contract.version = "1.6";
  contract.base = {
    contract: "atum.agent-home/1.3",
    path: BASE_DIR,
    sha256: base(BASE_DIR).digest,
    rule: "additive: every 1.3 type, message, route, machine and fixture is carried byte-for-byte; response and resume attempt maxima widen, while A11-A12 replace only the requeue eligibility rule",
  };
  contract.row = "Turns-never-lost platform backstop: effect-none cloud requeues by age, migration 0257";
  contract.parameters = {
    ...contract.parameters,
    none_requeue_attempt_max: NONE_REQUEUE_ATTEMPT_MAX,
    chat_none_retry_window_ms: CHAT_NONE_RETRY_WINDOW_MS,
    occurrence_none_retry_window_ms: OCCURRENCE_NONE_RETRY_WINDOW_MS,
  };
  contract.types.resume_facts.required.attempt.max = NONE_REQUEUE_ATTEMPT_MAX;
  contract.messages["agent.requeue.response"].schema.required.attempt.max = NONE_REQUEUE_ATTEMPT_MAX;
  contract.amendments = [
    ...contract.amendments,
    {
      id: "A11",
      sections: ["routes", "agent.requeue.response", "resume.facts"],
      change: "when effect is none, requeue eligibility is bounded by elapsed age rather than the 1.3 count of two: 30 minutes from the item's first enqueued_at for matrix and followup items, and 5 minutes for occurrence items; later requeues keep that original age anchor even though each queue wait restarts enqueued_at; attempts 3 through 100 are valid response and resume facts while the corresponding age window is still open, and a request after it is refused 409 wrong_state",
    },
    {
      id: "A12",
      sections: ["routes", "client"],
      change: "read_only and side_effect_possible retain 1.3's total-attempt fence: once the item has already been requeued twice, another effectful requeue is refused 409 wrong_state, including when earlier attempts were effect none; 100 is the widened wire envelope, not the retry policy, and the supported controller's increasing delays keep age-bounded effect-none attempts below it",
    },
  ];

  const fixtures = structuredClone(v13.fixtures);
  for (const path of ["fixtures/requeue-third.response.json", "fixtures/resume-attempt.facts.json"])
    fixtures[path] = { ...fixtures[path], expect: "accept", violation: undefined };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  add("requeue-attempt-100.response.json", "agent.requeue.response", { seq: 15, state: "queued", attempt: 100 });
  add("requeue-attempt-101.response.json", "agent.requeue.response", { seq: 15, state: "queued", attempt: 101 }, "reject", "bound");
  add("resume-attempt-100.facts.json", "resume.facts", { attempt: 100, effect: "none", tools: [] });
  add("resume-attempt-101.facts.json", "resume.facts", { attempt: 101, effect: "none", tools: [] }, "reject", "bound");

  return { dir: "spec/agent-home/v1.6", carriesBase: BASE_DIR, contract, fixtures };
}

registerIntro("atum.agent-home/1.6", {
  title: "`atum.agent-home/1.6`: effect-none cloud requeues are bounded by age",
  meta: c => [
    `- **Row:** ${c.row}. Authored on 2026-10-20.`,
    `- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every 1.3 fixture is carried byte-for-byte; only the response/resume attempt bound widens.`,
    "- **Provider:** DA controller-agent authority (migration 0257). **Consumer:** the cloud controller release carrying atum-app `d686151018`.",
    "- **Overlay:** 1.6 follows R3's requeue 1.3 line. The independently allocated 1.5 home/liveness overlay follows 1.4; consumers needing both vendor both pins.",
    "- **Checked by:** the S1 author drift check, both independent contract-pack checkers, and `packages/protocol/test/agent-home-1.6.test.ts`.",
  ],
  summary: [
    "A dispatched run that provably did nothing is safe to retry until time, not an arbitrary count, expires. Chat/follow-up items get 30 minutes; routine occurrences get 5 minutes. Runs that made model/tool progress retain the two-attempt fence, so work is never repeated blindly.",
  ],
  sections: [
    ["1. Age is the effect-none backstop", [
      "The first queue age survives later queue-wait resets through the private requeue log. The boundary is inclusive: a requeue at the window is accepted, one after it is refused `409 wrong_state`.",
      "The widened attempt field is an additive wire change. Values 1 through 100 are representable; the controller's increasing retry delays make the age windows the operative bound.",
    ]],
    ["2. Effectful runs stay fenced", [
      "A `read_only` or `side_effect_possible` request is still refused after two prior requeues in total. Earlier `none` attempts do not reset or evade that fence.",
    ]],
    ["3. Rollout order", [
      "Apply migration 0257 before releasing the controller that depends on attempts above two. Releasing the controller first remains safe but preserves the old honest terminal notice until the platform migration lands.",
    ]],
  ],
  migrationsNote: "Migration 0257 widens the stored attempt envelope and replaces only `atum.cloud_controller_agent`; it changes no public grant or role.",
});
