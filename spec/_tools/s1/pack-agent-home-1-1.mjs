// atum.agent-home/1.1 — atum.agent-home/1 plus three additive changes (cloud program plan §4.4;
// WS-2's contract follow-ups 2 and 3): `take` names each stale item fully, a status code for a
// reply whose quoted message can't be read, and stopping a follow-up or an occurrence by its
// synthetic event. Every v1 type, message, rule and fixture is carried unchanged.
import { arr, bool, constant, enumOf, obj, oneOf, ref, str } from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";
import { STATUS_CODES, buildAgentHome } from "./pack-agent-home.mjs";
import { registerIntro } from "./readme.mjs";

const BASE_DIR = "spec/agent-home/v1";
const UUID = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
export const STATUS_CODES_11 = [...STATUS_CODES, "reply_unreadable"];

/** The event a follow-up's own invocation is claimed under (WS-2 `followupEventId`). */
export const followupEvent = (parentInvocationId, waitDeviceServiceId) => `$atum-followup-${parentInvocationId}.${waitDeviceServiceId}`;
/** The event a scheduled occurrence's invocation is claimed under (0181). */
export const occurrenceEvent = (occurrenceId) => `$atum-occurrence-${occurrenceId}`;

/** The stop target that reaches a queue item's work (README "Stopping a follow-up or an occurrence"). */
export function stopTargetFor(item) {
  const eventId = item.source === "followup" ? followupEvent(item.parentInvocationId, item.waitDeviceServiceId)
    : item.source === "occurrence" ? occurrenceEvent(item.occurrenceId) : item.eventId;
  return { kind: "turn", roomId: item.roomId, eventId };
}

const TYPES11 = {
  synthetic_event: str(undefined, undefined, `[$]atum-(?:followup-${UUID}[.]${UUID}|occurrence-${UUID})`),
  stale_item: obj({ seq: ref("seq"), source: ref("source"), takenLeaseGeneration: ref("lease_generation"), dispatched: bool }, {
    roomId: ref("room_id"), eventId: ref("event_id"), occurrenceId: ref("uuid"), parentInvocationId: ref("uuid"),
    waitDeviceServiceId: ref("uuid"), invocationId: ref("uuid"),
  }),
  stop_target: obj({ kind: constant("turn"), roomId: ref("room_id"), eventId: ref("event_id") }),
};

export function buildAgentHome11({ base }) {
  const v1 = buildAgentHome();
  const c1 = v1.contract;
  for (const key of Object.keys(TYPES11)) if (c1.types[key]) throw new Error(`type ${key} already exists in ${BASE_DIR}`);
  const types = { ...c1.types, status_code: enumOf(STATUS_CODES_11), ...TYPES11 };

  // agent.take.response gains an optional `staleItems`.
  const take = c1.messages["agent.take.response"];
  const takeSchema = { ...take.schema, optional: { ...(take.schema.optional ?? {}), staleItems: arr(ref("stale_item"), { max: 100 }) } };
  // outbox.body gains a fourth variant: a `resuming_on_device` notice that names, in `stopEvent`,
  // the synthetic event a Stop must target. The v1 status variant is unchanged, so no other
  // status code can carry `stopEvent`.
  const body = c1.messages["outbox.body"];
  const statusVariant = body.schema.anyOf.find((variant) => variant.required.kind?.const === "status");
  if (!statusVariant) throw new Error("outbox.body has no status variant");
  const resumingVariant = obj({ ...statusVariant.required, statusCode: constant("resuming_on_device"), stopEvent: ref("synthetic_event") },
    statusVariant.optional);
  const bodyVariants = [...body.schema.anyOf, resumingVariant];
  const messages = {
    ...c1.messages,
    "agent.take.response": { ...take, schema: takeSchema },
    "outbox.body": { ...body, schema: { anyOf: bodyVariants } },
    "stop.vectors": { direction: "conformance", schema: obj({ vectors: arr(obj({
      name: str(1, 80),
      item: obj({ source: ref("source"), roomId: ref("room_id") }, { eventId: ref("event_id"), occurrenceId: ref("uuid"),
        parentInvocationId: ref("uuid"), waitDeviceServiceId: ref("uuid") }),
      target: ref("stop_target"),
    }), { min: 1, max: 16 }) }) },
  };

  const fx = { ...v1.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    if (fx[`fixtures/${file}`]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fx[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const E = ID.executor, L = ID.leaseToken;
  const sha = (n) => n.toString(16).padStart(2, "0").repeat(32);
  const outboxKey = `v1/${ID.ownerPrincipal}/${ID.agentPrincipal}/outbox/${ID.queueOutbox}`;
  const followupInvocation = "a2b3c4d5-e6f7-4a8b-9c0d-1e2f3a4b5c6d";

  // 1. Stale items, named fully.
  const staleItems = [
    { seq: 15, source: "matrix", takenLeaseGeneration: 40, dispatched: true, roomId: ID.room, eventId: ID.event, invocationId: ID.invocation },
    { seq: 16, source: "occurrence", takenLeaseGeneration: 40, dispatched: false, roomId: ID.room, occurrenceId: ID.occurrence },
    { seq: 19, source: "followup", takenLeaseGeneration: 40, dispatched: true, roomId: ID.room, eventId: ID.event,
      parentInvocationId: ID.invocation, waitDeviceServiceId: ID.mini, invocationId: followupInvocation },
  ];
  add("take-stale-items.response.json", "agent.take.response", { item: null, stale: [15, 16, 19], staleItems });
  add("take-stale-items-with-item.response.json", "agent.take.response", { item: { seq: 20, source: "matrix", roomId: ID.otherRoom,
    eventId: ID.otherEvent, requestHash: sha(0x5b), hashVersion: 2, senderDevice: ID.phoneMatrixDevice, origin: { kind: "other" },
    enqueuedAt: T0 + 60000, takenLeaseGeneration: 41 }, stale: [15], staleItems: [staleItems[0]] });
  add("take-stale-item-unknown-source.response.json", "agent.take.response",
    { item: null, stale: [15], staleItems: [{ ...staleItems[0], source: "phone" }] }, "reject", "enum");
  add("take-stale-item-names-token.response.json", "agent.take.response",
    { item: null, stale: [15], staleItems: [{ ...staleItems[0], leaseTokenHash: sha(0x01) }] }, "reject", "forbidden_field");

  // 2. The reply's quoted message can't be read.
  add("abandon-reply-unreadable.request.json", "agent.abandon.request", { executorId: E, operation: "abandon", seq: 17, leaseToken: L,
    leaseGeneration: 41, reason: "unsupported", outbox: { outboxId: ID.queueOutbox, kind: "status", statusCode: "reply_unreadable",
      bodySha256: sha(0x0c), bodyKey: outboxKey } });
  add("status-reply-unreadable.body.json", "outbox.body", { v: 1, kind: "status", roomId: ID.room, eventId: ID.event, statusCode: "reply_unreadable" });
  add("answer-reply-unreadable.body.json", "outbox.body",
    { v: 1, kind: "answer", roomId: ID.room, eventId: ID.event, text: "Done.", statusCode: "reply_unreadable" }, "reject", "variant");
  add("outbox-reply-unreadable.response.json", "agent.outbox.response", { rows: [{ outboxId: ID.queueOutbox, kind: "status",
    statusCode: "reply_unreadable", bodySha256: sha(0x0c), bodyKey: outboxKey, transactionId: ID.transaction, queueSeq: 17,
    invocationId: null, occurrenceId: null, roomId: ID.room, eventId: ID.event, createdAt: T0 + 5000 }] });

  // 3. Stopping a follow-up or an occurrence by its synthetic event.
  add("status-resuming-stop-event.body.json", "outbox.body", { v: 1, kind: "status", roomId: ID.room, eventId: ID.event,
    statusCode: "resuming_on_device", devices: ["Mac mini"], stopEvent: followupEvent(ID.invocation, ID.mini) });
  add("status-stop-event-owner-event.body.json", "outbox.body", { v: 1, kind: "status", roomId: ID.room, eventId: ID.event,
    statusCode: "resuming_on_device", devices: ["Mac mini"], stopEvent: ID.event }, "reject", "variant");
  add("status-stopped-with-stop-event.body.json", "outbox.body", { v: 1, kind: "status", roomId: ID.room, eventId: ID.event,
    statusCode: "stopped", stopEvent: followupEvent(ID.invocation, ID.mini) }, "reject", "variant");

  // `staleItems` names exactly the seqs of `stale`, in order (README §1).
  for (const [file, entry] of Object.entries(fx)) {
    const v = entry.value;
    if (entry.message !== "agent.take.response" || entry.expect !== "accept" || !v.staleItems) continue;
    if (JSON.stringify(v.staleItems.map((item) => item.seq)) !== JSON.stringify(v.stale)) throw new Error(`${file}: staleItems does not name stale`);
  }
  const vectorItems = [
    ["an owner's message stops by its own event", { source: "matrix", roomId: ID.room, eventId: ID.event }],
    ["a follow-up stops by its synthetic event, not the owner's message it answers", { source: "followup", roomId: ID.room,
      eventId: ID.event, parentInvocationId: ID.invocation, waitDeviceServiceId: ID.mini }],
    ["an occurrence stops by its synthetic event in the schedule's room", { source: "occurrence", roomId: ID.room, occurrenceId: ID.occurrence }],
  ];
  add("stop-targets.vectors.json", "stop.vectors", { vectors: vectorItems.map(([name, item]) => ({ name, item, target: stopTargetFor(item) })) });

  const contract = {
    contract_id: c1.contract_id, version: "1.1", status: "frozen",
    base: { contract: "atum.agent-home/1", path: BASE_DIR, sha256: base(BASE_DIR).digest,
      rule: "additive: every v1 type, message, invariant, machine and fixture is carried unchanged; 1.1 only adds" },
    row: "Cloud program P-1 (cloud program plan §4.4): agent-home/1.1, stale items, reply_unreadable, Stop by synthetic event",
    providers: c1.providers,
    consumers: [...c1.consumers, "Owner clients (desktop, phone): Stop of a follow-up or an occurrence"],
    routes: c1.routes,
    s3: c1.s3,
    hydration: c1.hydration,
    parameters: c1.parameters,
    migrations: c1.migrations,
    synthetic_events: {
      followup: "$atum-followup-<parentInvocationId>.<waitDeviceServiceId>, in the item's room (the follow-up's own invocation; WS-2 followupEventId)",
      occurrence: "$atum-occurrence-<occurrenceId>, in the schedule's room (the occurrence's invocation; 0181)",
    },
    types,
    directions: c1.directions,
    messages,
    invariants: c1.invariants,
    state_machines: c1.state_machines,
  };
  return { dir: "spec/agent-home/v1.1", carriesBase: BASE_DIR, contract, fixtures: fx };
}

registerIntro("atum.agent-home/1.1", {
  title: "`atum.agent-home/1.1`: `atum.agent-home/1` plus full stale items, `reply_unreadable`, and Stop by synthetic event",
  meta: (c) => [
    `- **Row:** ${c.row}. Authored by the launch coordinator on 2026-10-05 in the cloud program's contracts PR (P-1).`,
    `- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. **Additive:** every v1 type, message, invariant, state machine and fixture is carried unchanged (the authoring harness checks that each base schema is kept or only widened, and that each base fixture is carried byte for byte); 1.1 adds one optional field to \`agent.take.response\`, a fourth variant to \`outbox.body\` (a \`resuming_on_device\` notice with \`stopEvent\`), one value to \`status_code\`, and the \`stop.vectors\` conformance shape.`,
    `- **Provider(s):** ${c.providers.join("; ")}.`,
    `- **Consumer(s):** ${c.consumers.join("; ")}.`,
    "- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after (an amendment is a new version directory). It defines wire shapes, states and rules; it builds no route, migration, service or host and changes nothing in production.",
    "- **Canonical JSON** is the one platform function, `packages/protocol/src/host-fs.ts` `canonicalJson`. atum-app vendors this pack in place of v1 (it is a superset) under `packages/device-protocol/fixtures/`. `version` is the string `\"1.1\"`.",
    "- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.",
  ],
  summary: [
    "WS-2 built the cloud brain against `atum.agent-home/1` and recorded three gaps that only the contract can close (its session log, follow-ups 2 and 3). 1.1 closes them without changing anything v1 already says. **The owner is still always a person**: an organization owner or payer (the company AI release) is a later, additive `agent-home/2`, not part of 1.1.",
  ],
  sections: [
    ["1. `take` names its stale items", [
      "In v1, `agent.take.response.stale` lists only the sequence numbers of items an older lease term took. A controller that lost its local state (a restart onto a fresh volume, a restore) cannot tell the owner what happened to them: it has no room to post in, so each stays `taken` forever (it does not block the queue). 1.1 adds `staleItems`: for each seq in `stale`, in the same order and with the same seqs, the item's `source`, the `takenLeaseGeneration`, whether it was `dispatched`, and, when the queue row has them, its `roomId`, `eventId`, `occurrenceId`, `parentInvocationId`, `waitDeviceServiceId` and `invocationId`. That is enough to abandon the item with a `couldnt_confirm` notice in the right room, replying to the right message, and to name the computers a dispatched invocation may have reached (S1 build plan §5, test 7).",
      "DA (0182, P-2) sends `staleItems` whenever `stale` is non-empty. It is optional only so every v1 fixture stays valid: a controller whose response parser is strict must speak 1.1 before a DA that sends it is deployed (A-1 vendors this pack before P-2 deploys; neither is in production today). The checkers cannot relate the two arrays, so the rule is the controller's: it ignores a `staleItems` entry whose seq is not in `stale`, and handles a seq in `stale` that has no entry as v1 does (from its own record, or not at all).",
    ]],
    ["2. `reply_unreadable`", [
      "A reply carries the words it quotes. When the quoted message can't be read and checked (it is gone, or not the owner's or the agent's), the controller never answers the bare words; in v1 the only notice it could post was `failed`. 1.1 adds the status code `reply_unreadable`: the controller abandons the item (`reason: \"unsupported\"`) with a `status` outbox row carrying it, and the owner reads \"I can't read the message you replied to\". It is a `status` code only: an `answer` row or body never carries it. DA's `status_code` checks (0182, P-2) admit it.",
    ]],
    ["3. Stopping a follow-up or an occurrence", [
      "A follow-up (a turn resumed when a Mac comes back) and a scheduled occurrence are claimed in the invocation ledger under **synthetic events**, not under an owner's message: `$atum-followup-<parentInvocationId>.<waitDeviceServiceId>` in the item's room, and `$atum-occurrence-<occurrenceId>` in the schedule's room (`synthetic_events` in `contract.json`). The queue item of a follow-up still names the owner's message, which is re-read, and the answer still replies to it. So an owner's Stop that names the owner's message reaches only the original turn, which ended with `resuming_on_device` and answers `completed`; the follow-up runs on.",
      "To stop one, the owner's client sends `atum.cloud-execution/1` `POST /cloud/stop` with the unchanged turn target `{kind: \"turn\", roomId, eventId}` naming the **synthetic event**. DA records it under `(room, event, agent)` like any turn's stop. A follow-up's later claim is refused `403 stopped`, and an occurrence's dispatch is skipped as `stopped` (0181 already checks this key; P-2); the controller then abandons the item with a `stopped` notice. One already dispatched is `stop_requested`. No route or SQL changes: the deployed route and `atum.cloud_stop_request` already accept any `$`-prefixed event. `stop.vectors` gives the target for each kind of item.",
      "The client learns the synthetic event from the notice: a `resuming_on_device` status body may carry `stopEvent` (a fourth `outbox.body` variant, in which `statusCode` can only be `resuming_on_device`), and the controller publishes it beside `status` as `io.atum.result.stopEvent`. No other status code carries it: `resuming_on_device` is the only notice about work that has not ended. An occurrence that has published nothing yet can be stopped only by a client that already knows its ID.",
    ]],
  ],
  migrationsNote: "1.1 reserves no new number: 0182 (WS-1, unmerged) implements `staleItems` and admits `reply_unreadable` in its `status_code` checks before it is first applied.",
});
