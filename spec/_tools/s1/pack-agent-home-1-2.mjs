// atum.agent-home/1.2 — monotonic storage bounds for the limits release. Every v1.1 shape and
// fixture is carried unchanged; only three maximums move outwards.
import { buildAgentHome11 } from "./pack-agent-home-1-1.mjs";
import { registerIntro } from "./readme.mjs";

const BASE_DIR = "spec/agent-home/v1.1";
const OUTBOX_BODY_MAX_BYTES = 2_097_152;
const ANSWER_TEXT_MAX = 524_288;
const SCHEDULES_MAX = 64;

export function buildAgentHome12({ base }) {
  const v11 = buildAgentHome11({ base });
  const contract = structuredClone(v11.contract);
  contract.version = "1.2";
  contract.base = { contract: "atum.agent-home/1.1", path: BASE_DIR, sha256: base(BASE_DIR).digest,
    rule: "additive: every v1.1 type, message, invariant, machine and fixture is carried unchanged; only three maxima widen" };
  contract.row = "Cloud parity P0b: larger answer outboxes and up to 64 cloud schedules";
  contract.parameters.outbox_body_max_bytes = OUTBOX_BODY_MAX_BYTES;

  const schedules = contract.messages["home.manifest"]?.schema?.required?.controller?.required?.schedules;
  const answer = contract.messages["outbox.body"]?.schema?.anyOf?.find((variant) => variant.required?.kind?.const === "answer");
  if (schedules?.max !== 16 || answer?.required?.text?.max !== 65_536)
    throw new Error("agent-home/1.1 bound paths changed");
  schedules.max = SCHEDULES_MAX;
  answer.required.text.max = ANSWER_TEXT_MAX;

  const fixtures = { ...v11.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const manifest = structuredClone(fixtures["fixtures/home.manifest.json"].value);
  const schedule = manifest.controller.schedules[0];
  manifest.controller.schedules = Array.from({ length: SCHEDULES_MAX }, (_, index) => ({
    ...schedule,
    scheduleId: `schedule-${index + 1}`,
    definitionDigest: (index + 1).toString(16).padStart(2, "0").repeat(32),
    nextOccurrenceAt: schedule.nextOccurrenceAt + index * 60_000,
  }));
  add("home-manifest-64-schedules.manifest.json", "home.manifest", manifest);
  add("home-manifest-65-schedules.manifest.json", "home.manifest",
    { ...manifest, controller: { ...manifest.controller, schedules: [...manifest.controller.schedules, {
      ...schedule, scheduleId: "schedule-65", definitionDigest: "41".repeat(32),
      nextOccurrenceAt: schedule.nextOccurrenceAt + SCHEDULES_MAX * 60_000,
    }] } }, "reject", "bound");

  const answerBody = structuredClone(fixtures["fixtures/answer.body.json"].value);
  add("answer-524288.body.json", "outbox.body", { ...answerBody, text: "x".repeat(ANSWER_TEXT_MAX) });
  add("answer-524289.body.json", "outbox.body", { ...answerBody, text: "x".repeat(ANSWER_TEXT_MAX + 1) }, "reject", "variant");

  return { dir: "spec/agent-home/v1.2", carriesBase: BASE_DIR, contract, fixtures };
}

registerIntro("atum.agent-home/1.2", {
  title: "`atum.agent-home/1.2`: larger answer outboxes and 64 cloud schedules",
  meta: (c) => [
    `- **Row:** ${c.row}. Authored on 2026-10-11.`,
    `- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every v1.1 shape and fixture is carried; only the three maxima below widen.`,
    `- **Provider(s):** ${c.providers.join("; ")}.`,
    `- **Consumer(s):** ${c.consumers.join("; ")}.`,
    "- **Status:** unmerged 1.2 candidate; frozen when merged, and never edited after.",
    "- **Checked by** `pnpm verify:s1-contracts` (both independent pack checkers, monotonic-bound tests and author drift check).",
  ],
  summary: [
    "The limits release already makes the cloud controller preserve long answers in deterministic Matrix parts and exports up to 64 runnable schedules. This additive pack lets its durable home and outbox represent those values without changing routes, states, identifiers, trust, funding or publication semantics.",
  ],
  sections: [
    ["1. Widened bounds", [
      "`parameters.outbox_body_max_bytes` is 2,097,152 bytes (from 262,144). The `answer` variant of `outbox.body` accepts 524,288 Unicode code points (from 65,536). `home.manifest.controller.schedules` accepts 64 entries (from 16). Every smaller v1.1 value remains valid.",
      "The authoring harness treats schema minima moving down, schema maxima moving up, and this named byte-ceiling parameter moving up as additive. Its regression tests reject the inverse and reject changes to unrelated scalar parameters.",
    ]],
    ["2. Rollout and rollback floor", [
      "The platform pack lands before a controller advertises `atum.agent-home/1.2`. Once any home contains more than 16 schedules, or any outbox body uses the larger v1.2 limits, a v1.1 controller cannot safely take its lease: it would reject that durable state. Operations record that runtime floor and roll forward rather than handing such a home to an older controller.",
      "This pack changes no production row and allocates no migration. Its concrete 64/65-schedule and 524,288/524,289-answer fixtures prove both sides of the new boundaries.",
    ]],
  ],
  migrationsNote: "1.2 allocates no migration. The controller runtime and its vendored pack move together before the larger durable values are written.",
});
