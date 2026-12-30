// atum.agent-home/2.3 — fenced Matrix publication without an invocation/occurrence ledger ID.
import { T, constant, enumOf, fixture, int, nullable, obj, oneOf, readme, ref, str } from "./cloud-computer-common.mjs";

const DIR = "spec/agent-home/v2.3";
const BASE = "spec/agent-home/v2.2";
const KINDS = ["notice", "routine_result", "group_notice", "task_event", "task_file"];

function carriedFixtures(basePack, baseContract) {
  return Object.fromEntries(baseContract.fixtures.map((entry) => {
    const { file, message, machine, expect, violation } = entry;
    return [file, {
      ...(message ? { message } : { machine }), expect, ...(violation ? { violation } : {}),
      value: JSON.parse(basePack.files.get(file).toString("utf8")),
    }];
  }));
}

export function buildAgentHome23({ base }) {
  const previous = base(BASE);
  const previousContract = previous.contract ?? JSON.parse(previous.files.get("contract.json").toString("utf8"));
  const { pack_files: _files, fixtures: _fixtures, version: _version, ...baseContract } = previousContract;
  const common = {
    meta: ref("executor_meta"), fence: ref("executor_lease_fence"),
    expectedPlacementRevision: ref("epoch"), moveSerializationRevision: ref("epoch"),
    outboxId: ref("uuid"), publicationKind: ref("unledgered_publication_kind"),
    clientKey: ref("unledgered_publication_client_key"), roomId: ref("room_id"),
    transactionId: str(1, 255), payloadSha256: ref("sha256_hex"), payloadBytes: int(2, 131_072),
  };
  const receipt = {
    outboxId: ref("uuid"), fence: ref("executor_lease_fence"),
    publicationKind: ref("unledgered_publication_kind"), clientKey: ref("unledgered_publication_client_key"),
    moveSerializationRevision: ref("epoch"),
  };
  const contract = {
    ...baseContract,
    version: "2.3",
    base: {
      contract: "atum.agent-home/2.2", path: BASE, kind: "pack", sha256: previous.digest,
      rule: "additive unledgered-publication minor; every 2.2 fixture remains byte-identical",
    },
    row: "Current-home Matrix publication for notices, routine results, group notices, task events and owner task files without a ledgered invocation",
    unledgeredPublication: {
      kinds: KINDS,
      operationIdentity: "absent",
      authority: "the current home epoch, executor term, live lease, placement revision and pinned signer; the move drain closes new admission",
      idempotencyScope: ["homeId", "publicationKind", "clientKey"],
      replayRule: "an exact immutable replay against the active key returns the stored receipt, including after drain acknowledgement; any changed outbox, fence, placement revision, room, Matrix transaction, payload digest/size, event type, payload bytes or signer key conflicts",
      epochReuseRule: "only a refused row with no event from an older home epoch is idempotency-superseded; the current epoch may reuse its client key with a new outbox and transaction; queued, admitted, sending, published, uncertain and partial rows remain active across epochs and are never re-sent",
      replayAdmissionRule: "nonce, command, sequence or clock-window refusal occurs before supersession or insert and persists no outbox row",
      sizeBounds: { clientKeyAsciiBytes: { min: 1, max: 255 }, payloadDecodedBytes: { min: 2, max: 131_072 }, parts: 1 },
      worker: "the existing fenced agent-home publication outbox and Matrix publisher",
    },
    types: {
      ...baseContract.types,
      unledgered_publication_kind: enumOf(KINDS),
      unledgered_publication_client_key: str(1, 255, "[!-~]+"),
      matrix_unledgered_publication_enqueue: obj(common),
      matrix_unledgered_publication_receipt: oneOf(
        obj({ ...receipt, state: constant("published"), eventId: ref("event_id"), reason: constant(null) }),
        obj({ ...receipt, state: constant("refused"), eventId: constant(null), reason: enumOf(["stale_authority", "move_in_progress", "matrix_error", "effect_unknown"]) }),
        obj({ ...receipt, state: constant("sending"), eventId: nullable(ref("event_id")), reason: constant(null) }),
        obj({ ...receipt, state: enumOf(["queued", "admitted", "uncertain"]), eventId: nullable(ref("event_id")),
          reason: nullable(enumOf(["stale_authority", "move_in_progress", "matrix_error", "effect_unknown"])) }),
      ),
      unledgered_publication_replay_case: obj({
        stored: ref("matrix_unledgered_publication_enqueue"), replay: ref("matrix_unledgered_publication_enqueue"),
        expect: obj({ outcome: enumOf(["exact_replay", "idempotency_conflict"]) }),
      }),
      unledgered_publication_epoch_key_case: obj({
        prior: obj({ homeEpoch: ref("epoch"), state: enumOf(["queued", "admitted", "sending", "published", "refused", "uncertain", "partial"]), eventId: nullable(ref("event_id")) }),
        currentHomeEpoch: ref("epoch"),
        expect: obj({ outcome: enumOf(["supersede_refused", "retain_key"]) }),
      }),
    },
    messages: {
      ...baseContract.messages,
      "matrix.unledgered-publication.enqueue": { direction: "computer_to_controller", schema: ref("matrix_unledgered_publication_enqueue") },
      "matrix.unledgered-publication.receipt": { direction: "platform_internal", schema: ref("matrix_unledgered_publication_receipt") },
      "case.unledgered-publication.replay": { direction: "conformance", schema: ref("unledgered_publication_replay_case") },
      "case.unledgered-publication.epoch-key": { direction: "conformance", schema: ref("unledgered_publication_epoch_key_case") },
    },
  };
  const meta = {
    requestId: T.requestId, commandId: T.commandId, signer: "mac_executor", signerKeyId: T.keyId,
    deviceServiceId: T.computerId, sequence: 12, issuedAt: T.now, expiresAt: T.now + 15_000,
    nonce: T.nonce, signature: T.signature,
  };
  const fence = {
    ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId,
    homeEpoch: 4, executorTerm: 12, leaseId: T.leaseId, leaseExpiresAtPlatform: T.now + 60_000,
  };
  const enqueue = {
    meta, fence, expectedPlacementRevision: 9, moveSerializationRevision: 9,
    outboxId: T.jobId, publicationKind: "notice", clientKey: "desktop:notice:42",
    roomId: "!room:atum.example", transactionId: "agent-home-unledgered-42",
    payloadSha256: T.sha256, payloadBytes: 56,
  };
  const exactReplay = { ...enqueue, meta: { ...meta, requestId: T.migrationId, commandId: T.installerId, sequence: 13 } };
  const fixtures = {
    ...carriedFixtures(previous, previousContract),
    ...Object.fromEntries(KINDS.map((publicationKind) => [
      `fixtures/matrix.unledgered-publication.${publicationKind}.enqueue.json`,
      fixture("matrix.unledgered-publication.enqueue", { ...enqueue, publicationKind, clientKey: `desktop:${publicationKind}:42` }),
    ])),
    "fixtures/matrix.unledgered-publication.receipt.json": fixture("matrix.unledgered-publication.receipt", {
      outboxId: T.jobId, fence, publicationKind: "notice", clientKey: "desktop:notice:42",
      moveSerializationRevision: 9, state: "published", eventId: "$event:atum.example", reason: null,
    }),
    "fixtures/unledgered-publication.replay.exact.json": fixture("case.unledgered-publication.replay", {
      stored: enqueue, replay: exactReplay, expect: { outcome: "exact_replay" },
    }),
    "fixtures/unledgered-publication.replay.changed.json": fixture("case.unledgered-publication.replay", {
      stored: enqueue, replay: { ...exactReplay, payloadSha256: "e".repeat(64) }, expect: { outcome: "idempotency_conflict" },
    }),
    "fixtures/unledgered-publication.epoch-key.supersede-refused.json": fixture("case.unledgered-publication.epoch-key", {
      prior: { homeEpoch: 4, state: "refused", eventId: null }, currentHomeEpoch: 5,
      expect: { outcome: "supersede_refused" },
    }),
    "fixtures/unledgered-publication.epoch-key.retain-published.json": fixture("case.unledgered-publication.epoch-key", {
      prior: { homeEpoch: 4, state: "published", eventId: "$event:atum.example" }, currentHomeEpoch: 5,
      expect: { outcome: "retain_key" },
    }),
    "fixtures/unledgered-publication.epoch-key.retain-current-refusal.json": fixture("case.unledgered-publication.epoch-key", {
      prior: { homeEpoch: 5, state: "refused", eventId: null }, currentHomeEpoch: 5,
      expect: { outcome: "retain_key" },
    }),
    "fixtures/reject-unledgered-publication-kind.json": fixture("matrix.unledgered-publication.enqueue", { ...enqueue, publicationKind: "answer" }, "reject", "enum"),
    "fixtures/reject-unledgered-publication-operation.json": fixture("matrix.unledgered-publication.enqueue", { ...enqueue, fence: { ...fence, operation: { kind: "invocation", id: T.migrationId } } }, "reject", "unknown_field"),
    "fixtures/reject-unledgered-publication-client-key.json": fixture("matrix.unledgered-publication.enqueue", { ...enqueue, clientKey: "" }, "reject", "bound"),
    "fixtures/reject-unledgered-publication-payload-small.json": fixture("matrix.unledgered-publication.enqueue", { ...enqueue, payloadBytes: 1 }, "reject", "bound"),
    "fixtures/reject-unledgered-publication-payload-large.json": fixture("matrix.unledgered-publication.enqueue", { ...enqueue, payloadBytes: 131_073 }, "reject", "bound"),
    "fixtures/reject-unledgered-publication-direct-token.json": fixture("matrix.unledgered-publication.enqueue", { ...enqueue, accessToken: "forbidden" }, "reject", "forbidden_field"),
  };
  return {
    dir: DIR, carriesBase: BASE, contract, fixtures,
    readme: readme("atum.agent-home", "2.3", [
      "This additive minor gives the current agent home one fenced Matrix publication lane for output that is not the answer to a ledgered invocation or routine occurrence.",
      "",
      "The closed kinds are notice, routine_result, group_notice, task_event and task_file. The enqueue carries no operation or invocation ID. It uses the same signed executor metadata, home epoch, executor term, live lease, placement revision, pinned signer, replay ledger, drain barrier and existing Matrix outbox worker as a ledgered publication.",
      "",
      "The client key is printable ASCII from 1 through 255 bytes. A decoded JSON event payload is 2 through 131,072 bytes and is exactly one Matrix event. Idempotency is scoped by (homeId, publicationKind, clientKey): an exact immutable replay returns the stored receipt even after drain acknowledgement; a changed replay conflicts.",
      "",
      "Only a refused/no-event row from an older home epoch is superseded for idempotency, allowing the new epoch to use the same deterministic client key with a new outbox and Matrix transaction. Published and every other state retain the key across epochs and are never re-sent. Replay-admission refusal happens before insert and leaves no row.",
      "",
      "Every 2.2 fixture remains byte-identical.",
    ].join("\n")),
  };
}
