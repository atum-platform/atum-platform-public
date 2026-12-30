// atum.agent-home/1.7 — the daily-cap status codes over the 1.5 home line.
// 1.5 is the 1.4/status-enum line (2 GiB homes and claim liveness); 1.6 is the separate
// 1.3-line requeue overlay and carries no status enum. 1.7 is additive over 1.5 and adds
// exactly the two status codes the daily-cap slice emits: the one-time 80% warning and the
// 100% refusal. The outbox shape, routes, parameters and machines do not change.
import { buildAgentHome15 } from "./pack-agent-home-1-5.mjs";
import { registerIntro } from "./readme.mjs";

const BASE_DIR = "spec/agent-home/v1.5";
export const DAILY_CAP_STATUS_CODES = ["daily_cap", "daily_cap_warning"];

export function buildAgentHome17({ base }) {
  const v15 = buildAgentHome15({ base });
  const contract = structuredClone(v15.contract);
  if (contract.contract_id !== "atum.agent-home" || contract.version !== "1.5")
    throw new Error(`${BASE_DIR} is not atum.agent-home/1.5`);

  contract.version = "1.7";
  contract.base = {
    contract: "atum.agent-home/1.5",
    path: BASE_DIR,
    sha256: base(BASE_DIR).digest,
    rule: "additive: every 1.5 type, message, invariant, machine and fixture is carried unchanged; the status-code enum adds the daily-cap warning and refusal codes",
  };
  contract.row = "Reliability-first program item 23 (D25/S18): daily-cap status codes";
  contract.types.status_code.enum = [...contract.types.status_code.enum, ...DAILY_CAP_STATUS_CODES];
  contract.amendments = [
    ...(contract.amendments ?? []),
    {
      id: "A13",
      sections: ["status_code", "outbox.body"],
      change: "the closed status-code enum adds daily_cap_warning (the one-time quiet 80% line in the agent's main conversation; it does not close the message or the turn) and daily_cap (the 100% refusal: the current call finishes, later calls and later turns are refused for the rest of the Asia/Ho_Chi_Minh day, and the status is terminal for that message). Neither code is couldnt_confirm. A cap of 0 emits neither code; a routine refused by the cap records reason daily_cap and posts one summary line. The status body shape, outbox machine, routes and parameters do not change",
    },
  ];

  const fixtures = structuredClone(v15.fixtures);
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const status = structuredClone(fixtures["fixtures/status.body.json"].value);
  add("status-daily-cap.body.json", "outbox.body", { ...status, statusCode: "daily_cap" });
  add("status-daily-cap-warning.body.json", "outbox.body", { ...status, statusCode: "daily_cap_warning" });

  return { dir: "spec/agent-home/v1.7", carriesBase: BASE_DIR, contract, fixtures };
}

registerIntro("atum.agent-home/1.7", {
  title: "`atum.agent-home/1.7`: daily-cap warning and refusal statuses",
  meta: c => [
    `- **Row:** ${c.row}. Authored on 2026-10-21.`,
    `- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every 1.5 fixture is carried byte-for-byte; only the status-code enum widens.`,
    "- **Provider:** DA status/outbox authority. **Consumers:** cloud controller and desktop local executor.",
    "- **Overlay:** 1.7 follows the 1.4 status line through 1.5 (2 GiB homes and claim liveness). It does not replace 1.6, the independent 1.3-line requeue overlay; a consumer needing both vendors both pins.",
    "- **Checked by:** the S1 author drift check, both contract-pack checkers and `packages/protocol/test/agent-home-1.7.test.ts`.",
  ],
  summary: [
    "The daily-cap slice posts one quiet line at 80% of an agent's day and refuses later work at 100%. Both are status rows in the existing outbox wire, so the only contract change is two new values of the closed status-code enum.",
  ],
  sections: [
    ["1. The two codes", [
      "`daily_cap_warning` is the one-time 80% notice. It is an ordinary status body: the agent's main conversation, `v: 1`, `kind: status`, a room id and this code. It closes nothing, so the turn that crossed 80% continues to its normal end.",
      "`daily_cap` is the 100% refusal. The call that crossed the cap finishes; this status is then terminal for that message and later calls and turns are refused for the rest of the `Asia/Ho_Chi_Minh` day. Its body has the same shape as every other status; the copy and the cap numbers are rendered by the active runtime, not carried as raw ids.",
      "Neither code is `couldnt_confirm` and neither changes the queue or outbox machines. A cap of `0` means uncapped and emits neither code.",
    ]],
    ["2. Routines and delivery", [
      "A scheduled occurrence refused by the cap is not dispatched; it records `skipReason: daily_cap` and contributes one summary line, not one line per occurrence.",
      "Exactly one runtime posts the 80% line: the cloud controller's outbox for a cloud turn, or the desktop's status sender for a Mac turn. The platform's notice claim is keyed `daily-cap-notice:<agent>:<YYYY-MM-DD>:eighty_percent`; a runtime posts only a claimed notice and records the key, so a replay does not duplicate it. The 100% refusal status belongs to its message and needs no separate key.",
    ]],
    ["3. Rollout", [
      "The codes are additive: an older consumer that does not know them must keep the message pending rather than fail the turn, and a platform may emit them only after its consumer list includes this pack. Cap enforcement and the notice claim are platform behavior and land separately; this pack changes no SQL, route, parameter or flag.",
    ]],
  ],
});
