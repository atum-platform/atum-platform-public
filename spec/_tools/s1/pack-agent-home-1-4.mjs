// atum.agent-home/1.4 — P2.9's additive status vocabulary and access-mode
// behavior vectors. Every v1.2 shape and fixture remains byte-for-byte.
import { arr, enumOf, int, obj, ref } from "./lib.mjs";
import { buildAgentHome12 } from "./pack-agent-home-1-2.mjs";
import { registerIntro } from "./readme.mjs";

const BASE_DIR = "spec/agent-home/v1.2";
const ACCESS_CODES = ["turn_limit", "reminder_missed", "stuck", "access_final"];

export function buildAgentHome14({ base }) {
  const v12 = buildAgentHome12({ base });
  const contract = structuredClone(v12.contract);
  const statusCodes = contract.types.status_code?.enum;
  if (!Array.isArray(statusCodes) || ACCESS_CODES.some(code => statusCodes.includes(code)))
    throw new Error("agent-home/1.2 status vocabulary changed");

  contract.version = "1.4";
  contract.base = {
    contract: "atum.agent-home/1.2",
    path: BASE_DIR,
    sha256: base(BASE_DIR).digest,
    rule: "additive: every v1.2 type, message, invariant, machine and fixture is carried unchanged; four status codes and one conformance vector are added",
  };
  contract.row = "Cloud parity P2.9: turn/access completion and never-silent access-mode notices";
  contract.types.status_code = enumOf([...statusCodes, ...ACCESS_CODES]);
  contract.types.access_status_vector = obj({
    code: enumOf(ACCESS_CODES),
    source: enumOf(["turn", "occurrence", "access"]),
    messageDisposition: enumOf(["complete", "keep_pending"]),
    earliestNoticeMs: int(0, 2_592_000_000),
    dedupe: enumOf(["turn", "occurrence", "refusal_episode", "access_lapse"]),
    sessionRotation: enumOf(["unchanged", "stop_after_notice"]),
  });
  contract.messages["access.status.vectors"] = {
    direction: "conformance",
    schema: obj({ vectors: arr(ref("access_status_vector"), { min: 4, max: 4, unique: true }) }),
  };

  const fixtures = { ...v12.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const status = fixtures["fixtures/status.body.json"].value;
  for (const code of ACCESS_CODES)
    add(`status-${code.replaceAll("_", "-")}.body.json`, "outbox.body", { ...status, statusCode: code, devices: [] });
  const answer = fixtures["fixtures/answer.body.json"].value;
  add("answer-turn-limit.body.json", "outbox.body", { ...answer, statusCode: "turn_limit" }, "reject", "variant");
  add("access-status.vectors.json", "access.status.vectors", { vectors: [
    { code: "turn_limit", source: "turn", messageDisposition: "complete", earliestNoticeMs: 0,
      dedupe: "turn", sessionRotation: "unchanged" },
    { code: "reminder_missed", source: "occurrence", messageDisposition: "complete", earliestNoticeMs: 0,
      dedupe: "occurrence", sessionRotation: "unchanged" },
    { code: "stuck", source: "access", messageDisposition: "keep_pending", earliestNoticeMs: 300_000,
      dedupe: "refusal_episode", sessionRotation: "unchanged" },
    { code: "access_final", source: "access", messageDisposition: "keep_pending", earliestNoticeMs: 2_592_000_000,
      dedupe: "access_lapse", sessionRotation: "stop_after_notice" },
  ] });

  return { dir: "spec/agent-home/v1.4", carriesBase: BASE_DIR, contract, fixtures };
}

registerIntro("atum.agent-home/1.4", {
  title: "`atum.agent-home/1.4`: P2.9 turn and access status vocabulary",
  meta: c => [
    `- **Row:** ${c.row}. Authored on 2026-10-15; renumbered from the unmerged C1 /1.3 candidate on 2026-10-18 because merged R3 owns /1.3.`,
    `- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every v1.2 fixture is carried byte-for-byte.`,
    "- **Provider:** DA status/outbox authority. **Consumers:** cloud controller, desktop and mobile status renderers.",
    "- **Boundary:** contract and fixtures only. No migration, runtime, copy activation or production action is included.",
    "- **Checked by:** the S1 author drift check plus both independent contract-pack checkers.",
  ],
  summary: [
    "P2.9 adds four closed status codes without renaming any existing code. This is an additive overlay on /1.2 independent of R3's /1.3 requeue amendment; consumers that need both must vendor both pins. The controller publishes rendered user text; these wire values remain product-neutral and contain no Hermes or Matrix wording.",
  ],
  sections: [
    ["1. Four additive outcomes", [
      "`turn_limit` completes a bounded turn after preserving its home and partial conversation; a later owner message may continue it. `reminder_missed` completes one skipped occurrence and is published once against that job/event.",
      "`stuck` keeps the owner's pending message and may appear only after five continuous minutes under one unchanged non-access refusal. `access_final` keeps the pending message but ends session rotation after 30 continuous days with access unavailable; normal assignment may attach again after access returns.",
    ]],
    ["2. Copy and access remedy", [
      "`accessRemedy` is a consumer-owned five-locale copy key, not a client-settable authority field. `trial_expired` and `unfunded` append it; `stuck` and `access_final` use their own copy. The Matrix event body carries rendered text so an older client still shows the notice even when it does not know the new code.",
      "The provider emits no claim that an operator was paged. Dedupe is per turn, occurrence, refusal episode or access lapse as frozen in `access-status.vectors.json`.",
    ]],
    ["3. Rollout floor", [
      "A provider migration must widen both 0182 status checks before a controller emits these values. Desktop/mobile may learn the codes earlier because unknown status text remains renderable. Rollback first stops all 1.4 emitters, then proves no durable 1.4-only row would be made unreadable.",
    ]],
  ],
  migrationsNote: "The contract remains data-only. Its provider implementation is allocated migration 0240 after the merged Sprint R chain through 0239; Google custody follows at 0241.",
});
