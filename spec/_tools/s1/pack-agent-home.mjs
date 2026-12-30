// atum.agent-home/1: the agent queue, home pointer and status outbox routes, the S3 layout, the
// home manifest and the hydration allowlist (S1 build plan section 3.5).
import { COMMON_TYPES, arr, bool, constant, enumOf, int, nullable, obj, oneOf, ref, str } from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";

export const STATUS_CODES = ["stopped", "failed", "deadline", "couldnt_confirm", "unfunded", "trial_expired",
  "queue_full", "memory_not_saved", "couldnt_verify_mac", "resuming_on_device", "attachment_unsupported",
  "thread_unsupported", "saved_to_drive", "saved_as_copy", "save_unconfirmed"];
export const AGENT_REASONS = ["invalid", "not_eligible", "stale_term", "stale_generation", "queue_full", "not_taken",
  "already_dispatched", "wrong_state"];
export const HYDRATE_RULES = ["allow:sqlite", "allow:soul", "allow:memories", "allow:skills", "allow:cron",
  "deny:path", "deny:non_regular", "deny:sqlite_sidecar", "deny:dependency_tree", "deny:settings", "deny:plugins",
  "deny:runtime_state", "deny:not_allowlisted"];
const P = { live_items_per_agent: 100, live_items_per_owner: 200, claim_ms: 120000, home_max_bytes: 536870912,
  home_max_files: 20000, home_path_max_bytes: 512, quiesce_max_ms: 60000, outbox_body_max_bytes: 262144 };

const UUID = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
const T = {
  ...COMMON_TYPES,
  seq: int(1, 9007199254740991),
  generation: int(0, 9007199254740991),
  lease_generation: int(1, 9007199254740991),
  digest: str(undefined, undefined, "sha256:[0-9a-f]{64}"),
  source: enumOf(["matrix", "occurrence", "followup"]),
  queue_state: enumOf(["queued", "waiting_device", "taken", "done", "dropped"]),
  outcome: enumOf(["answered", "stopped", "failed", "uncertain"]),
  status_code: enumOf(STATUS_CODES),
  origin: oneOf(
    obj({ kind: constant("device"), deviceServiceId: ref("uuid"), assertionHash: ref("b64u_sha256") }),
    obj({ kind: constant("other") }),
    obj({ kind: constant("schedule") }),
  ),
  manifest_key: str(undefined, undefined, `v1/${UUID}/${UUID}/generations/(?:0|[1-9][0-9]{0,15})[.]manifest`),
  body_key: str(undefined, undefined, `v1/${UUID}/${UUID}/outbox/${UUID}`),
  home_ref: obj({ generation: ref("generation"), manifestKey: ref("manifest_key"), manifestSha256: ref("sha256_hex"),
    sizeBytes: int(0, P.home_max_bytes), imageDigest: ref("digest"), configDigest: ref("digest"), quiesced: bool }),
  outbox_ref: oneOf(
    obj({ outboxId: ref("uuid"), kind: constant("answer"), bodySha256: ref("sha256_hex"), bodyKey: ref("body_key") },
      { statusCode: enumOf(["memory_not_saved", "saved_to_drive", "saved_as_copy", "save_unconfirmed"]) }),
    obj({ outboxId: ref("uuid"), kind: constant("status"), statusCode: ref("status_code"), bodySha256: ref("sha256_hex"), bodyKey: ref("body_key") }),
    obj({ outboxId: ref("uuid"), kind: constant("file"), bodySha256: ref("sha256_hex"), bodyKey: ref("body_key") }),
  ),
  queued_item: obj({
    seq: ref("seq"), source: ref("source"), hashVersion: constant(2), origin: ref("origin"), enqueuedAt: ref("timestamp_ms"),
    takenLeaseGeneration: ref("lease_generation"),
  }, {
    roomId: ref("room_id"), eventId: ref("event_id"), occurrenceId: ref("uuid"), parentInvocationId: ref("uuid"),
    waitDeviceServiceId: ref("uuid"), requestHash: ref("sha256_hex"), senderDevice: ref("device_id"),
    originReceiptEvent: ref("event_id"),
  }),
  manifest_file: obj({ path: str(1, 512, "hermes/[^\\u0000]+"), sha256: ref("sha256_hex"), size: int(0, P.home_max_bytes),
    mode: int(0, 511), kind: enumOf(["sqlite", "file"]) }),
  conversation_link: obj({ room: ref("room_id"), storedSession: str(1, 128, "[A-Za-z0-9_.:-]+"),
    unsubmittedInvocation: nullable(ref("uuid")),
    snapshot: obj({ imageDigest: ref("digest"), configDigest: ref("digest"), toolsDigest: ref("digest"),
      systemDigest: ref("digest"), contextLength: int(4096, 2000000) }) }),
  schedule_summary: obj({ scheduleId: str(1, 64, "[A-Za-z0-9_-]+"), definitionDigest: ref("sha256_hex"),
    nextOccurrenceAt: ref("timestamp_ms"), catchupWindowMs: int(120000, 7200000) }),
};

const request = (operation, required, optional) => obj({ executorId: ref("uuid"), operation: constant(operation), ...required }, optional);
const MESSAGES = {
  "agent.enqueue.request": { direction: "controller_to_platform", schema: oneOf(
    request("enqueue", { source: constant("matrix"), roomId: ref("room_id"), eventId: ref("event_id"), requestHash: ref("sha256_hex"),
      hashVersion: constant(2), senderDevice: ref("device_id"), origin: ref("origin") }),
    request("enqueue", { source: constant("occurrence"), occurrenceId: ref("uuid"), origin: obj({ kind: constant("schedule") }) },
      { roomId: ref("room_id") }),
    request("enqueue", { source: constant("followup"), roomId: ref("room_id"), eventId: ref("event_id"), requestHash: ref("sha256_hex"),
      hashVersion: constant(2), parentInvocationId: ref("uuid"), waitDeviceServiceId: ref("uuid"), origin: ref("origin") },
      { senderDevice: ref("device_id") }),
  ) },
  "agent.enqueue.response": { direction: "platform_to_controller", schema: obj({ seq: ref("seq"),
    state: enumOf(["queued", "waiting_device", "taken", "done", "dropped"]), duplicate: bool }) },
  "agent.receipt.request": { direction: "controller_to_platform", schema: request("receipt", { seq: ref("seq"), originReceiptEvent: ref("event_id") }) },
  "agent.wake.request": { direction: "controller_to_platform", schema: request("wake", { deviceServiceId: ref("uuid") }) },
  "agent.wake.response": { direction: "platform_to_controller", schema: obj({ woken: arr(ref("seq"), { max: 100 }) }) },
  "agent.take.request": { direction: "controller_to_platform", schema: request("take", { leaseToken: ref("uuid") }) },
  "agent.take.response": { direction: "platform_to_controller", schema: obj({ item: nullable(ref("queued_item")),
    stale: arr(ref("seq"), { max: 100, unique: true }) }) },
  "agent.dispatched.request": { direction: "controller_to_platform", schema: request("dispatched", { seq: ref("seq"),
    leaseToken: ref("uuid"), invocationId: ref("uuid") }) },
  "agent.release.request": { direction: "controller_to_platform", schema: request("release", { seq: ref("seq"), leaseToken: ref("uuid") }) },
  "agent.commit.request": { direction: "controller_to_platform", schema: oneOf(
    request("commit", { seq: ref("seq"), leaseToken: ref("uuid"), leaseGeneration: ref("lease_generation"), invocationId: ref("uuid"),
      outcome: ref("outcome"), usage: obj({ computeSeconds: int(0, 86400) }), expectedGeneration: ref("generation"), outbox: ref("outbox_ref") },
      { home: ref("home_ref") }),
    request("commit", { seq: ref("seq"), leaseToken: ref("uuid"), leaseGeneration: ref("lease_generation"), occurrenceId: ref("uuid"),
      outcome: ref("outcome"), usage: obj({ computeSeconds: int(0, 86400) }), expectedGeneration: ref("generation"), outbox: ref("outbox_ref") },
      { home: ref("home_ref") }),
  ) },
  "agent.commit.response": { direction: "platform_to_controller", schema: obj({ transactionId: ref("uuid"), homeGeneration: ref("generation") }) },
  "agent.learn.request": { direction: "controller_to_platform", schema: request("learn", { leaseToken: ref("uuid"),
    leaseGeneration: ref("lease_generation"), expectedGeneration: ref("generation"), home: ref("home_ref") }) },
  "agent.learn.response": { direction: "platform_to_controller", schema: obj({ homeGeneration: ref("generation") }) },
  "agent.abandon.request": { direction: "controller_to_platform", schema: request("abandon", { seq: ref("seq"), leaseToken: ref("uuid"),
    leaseGeneration: ref("lease_generation"), reason: enumOf(["stale", "unfunded", "trial_expired", "unverified_origin", "unsupported", "failed"]),
    outbox: ref("outbox_ref") }) },
  "agent.abandon.response": { direction: "platform_to_controller", schema: obj({ transactionId: ref("uuid"),
    state: enumOf(["done", "dropped"]), outcome: nullable(constant("uncertain")) }) },
  "agent.outbox.request": { direction: "controller_to_platform", schema: request("outbox", { leaseToken: ref("uuid") }) },
  "agent.outbox.response": { direction: "platform_to_controller", schema: obj({ rows: arr(obj({
    outboxId: ref("uuid"), kind: enumOf(["answer", "status", "file"]), statusCode: nullable(ref("status_code")),
    bodySha256: ref("sha256_hex"), bodyKey: ref("body_key"), transactionId: ref("uuid"), queueSeq: nullable(ref("seq")),
    invocationId: nullable(ref("uuid")), occurrenceId: nullable(ref("uuid")), roomId: nullable(ref("room_id")),
    eventId: nullable(ref("event_id")), createdAt: ref("timestamp_ms") }), { max: 100 }) }) },
  "agent.published.request": { direction: "controller_to_platform", schema: request("published", { outboxId: ref("uuid"), publishedEvent: ref("event_id") }) },
  "agent.home.request": { direction: "controller_to_platform", schema: request("home", {}) },
  "agent.home.response": { direction: "platform_to_controller", schema: oneOf(
    obj({ generation: constant(0), manifestKey: nul(), manifestSha256: nul(), committedAt: nul() }),
    obj({ generation: int(1, 9007199254740991), manifestKey: ref("manifest_key"), manifestSha256: ref("sha256_hex"),
      sizeBytes: int(0, P.home_max_bytes), imageDigest: ref("digest"), configDigest: ref("digest"), quiesced: bool,
      parentGeneration: ref("generation"), committedAt: ref("timestamp_ms") }),
  ) },
  "agent.ok.response": { direction: "platform_to_controller", schema: obj({ ok: constant(true) }) },
  "agent.error": { direction: "platform_to_client", schema: obj({ error: enumOf(["matrix_400", "matrix_403", "matrix_404", "matrix_409", "matrix_503"]) },
    { details: obj({ reason: enumOf(AGENT_REASONS) }) }) },
  "home.manifest": { direction: "controller_store", schema: obj({
    v: constant(1), owner: ref("uuid"), agent: ref("uuid"), generation: int(1, 9007199254740991), parent: ref("generation"),
    createdAt: ref("timestamp_ms"), imageDigest: ref("digest"), configDigest: ref("digest"), quiesced: bool,
    hermes: obj({ version: str(1, 64), stateDbUserVersion: int(0, 1000000) }),
    files: arr(ref("manifest_file"), { max: P.home_max_files }),
    controller: obj({ conversations: arr(ref("conversation_link"), { max: 1000 }), schedules: arr(ref("schedule_summary"), { max: 16 }) }),
  }) },
  "outbox.body": { direction: "controller_store", schema: oneOf(
    obj({ v: constant(1), kind: constant("answer"), roomId: ref("room_id"), text: str(1, 65536) },
      { eventId: ref("event_id"), statusCode: enumOf(["memory_not_saved", "saved_to_drive", "saved_as_copy", "save_unconfirmed"]) }),
    obj({ v: constant(1), kind: constant("status"), roomId: ref("room_id"), statusCode: ref("status_code") },
      { eventId: ref("event_id"), devices: arr(str(1, 64), { max: 8 }) }),
    obj({ v: constant(1), kind: constant("file"), roomId: ref("room_id"), name: str(1, 255), size: int(0, 8388608),
      sha256: ref("sha256_hex"), artifactKey: str(1, 512) }, { eventId: ref("event_id") }),
  ) },
  "hydration.vectors": { direction: "conformance", schema: obj({ vectors: arr(obj({
    path: str(1, 600), entry: enumOf(["file", "dir", "symlink", "hardlink", "device", "socket", "fifo"]),
    decision: enumOf(["hydrate", "deny"]), rule: enumOf(HYDRATE_RULES) }), { min: 1, max: 128 }) }) },
};
function nul() { return { type: "null" }; }

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, ...extra });
const INVARIANTS = [
  inv("commit.home_is_next_generation", "agent.commit.request", "eq", "home.generation", ["expectedGeneration"], { offset: 1 }),
  inv("learn.home_is_next_generation", "agent.learn.request", "eq", "home.generation", ["expectedGeneration"], { offset: 1, required: true }),
  inv("manifest.parent", "home.manifest", "eq", "generation", ["parent"], { offset: 1, required: true }),
];

const MACHINES = {
  queue_item: {
    states: ["queued", "waiting_device", "taken", "done", "dropped"], initial: ["queued", "waiting_device"], terminal: ["done", "dropped"],
    transitions: [
      ["waiting_device", "queued", "wake"], ["queued", "taken", "take"], ["taken", "queued", "release_before_dispatch"],
      ["taken", "done", "commit"], ["taken", "done", "abandon_after_dispatch"], ["taken", "dropped", "abandon_before_dispatch"],
    ],
  },
  outbox_row: { states: ["committed", "published"], initial: ["committed"], terminal: ["published"],
    transitions: [["committed", "published", "published"]] },
};

// ------------------------------------------------------------------ fixtures

const OWNER = ID.ownerPrincipal, AGENT = ID.agentPrincipal;
const key = (kind, name) => `v1/${OWNER}/${AGENT}/${kind}/${name}`;
const sha = (n) => n.toString(16).padStart(2, "0").repeat(32);
const digest = (n) => `sha256:${sha(n)}`;
const home = (generation) => ({ generation, manifestKey: key("generations", `${generation}.manifest`), manifestSha256: sha(generation),
  sizeBytes: 1835008, imageDigest: digest(0xa1), configDigest: digest(0xc1), quiesced: true });
const outbox = (kind, extra = {}) => ({ outboxId: ID.queueOutbox, kind, bodySha256: sha(0x0b), bodyKey: key("outbox", ID.queueOutbox), ...extra });
const deviceOrigin = { kind: "device", deviceServiceId: ID.macbook, assertionHash: "o4n7hY3cB0kT2xW9vR5mL8qJ1fD6sA3zE0pU7iK4gN2" };

export function hydrationDecision(path, entry) {
  const bytes = Buffer.byteLength(path, "utf8");
  const parts = path.split("/");
  if (bytes > 512 || path.startsWith("/") || path.includes("\0") || parts.some((part) => part === "" || part === "." || part === ".."))
    return ["deny", "deny:path"];
  if (entry !== "file" && entry !== "dir") return ["deny", "deny:non_regular"];
  const name = parts.at(-1);
  if (/-(?:wal|shm|journal)$/u.test(name)) return ["deny", "deny:sqlite_sidecar"];
  if (parts.some((part) => ["node_modules", ".venv", "venv", "site-packages", "__pycache__", ".cache", ".git"].includes(part)))
    return ["deny", "deny:dependency_tree"];
  if (parts.length === 1 && ["config.yaml", ".env", "auth.json"].includes(name)) return ["deny", "deny:settings"];
  if (parts[0] === "plugins") return ["deny", "deny:plugins"];
  if (parts.length === 1 && (/[.]pid$/u.test(name) || /[.]lock$/u.test(name) || ["processes.json", "gateway_state.json"].includes(name)))
    return ["deny", "deny:runtime_state"];
  if (parts.length === 1 && ["state.db", "kanban.db", "projects.db"].includes(name)) return entry === "file" ? ["hydrate", "allow:sqlite"] : ["deny", "deny:not_allowlisted"];
  if (parts.length === 1 && name === "SOUL.md") return entry === "file" ? ["hydrate", "allow:soul"] : ["deny", "deny:not_allowlisted"];
  if (parts[0] === "memories" && parts.length > 1) return ["hydrate", "allow:memories"];
  if (parts[0] === "skills" && parts.length > 1) return ["hydrate", "allow:skills"];
  if (path === "cron/jobs.json" && entry === "file") return ["hydrate", "allow:cron"];
  return ["deny", "deny:not_allowlisted"];
}

export function buildAgentHome() {
  const fx = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fx[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const machine = (file, name, steps, expect = "accept") => {
    fx[`fixtures/${file}`] = { machine: name, value: { steps }, expect, ...(expect === "reject" ? { violation: "transition" } : {}) };
  };
  const E = ID.executor, L = ID.leaseToken;

  const enqueue = { executorId: E, operation: "enqueue", source: "matrix", roomId: ID.room, eventId: ID.event,
    requestHash: sha(0x5a), hashVersion: 2, senderDevice: ID.macbookMatrixDevice, origin: deviceOrigin };
  add("enqueue-matrix.request.json", "agent.enqueue.request", enqueue);
  add("enqueue-phone.request.json", "agent.enqueue.request", { ...enqueue, senderDevice: ID.phoneMatrixDevice, origin: { kind: "other" } });
  add("enqueue-occurrence.request.json", "agent.enqueue.request", { executorId: E, operation: "enqueue", source: "occurrence",
    occurrenceId: ID.occurrence, origin: { kind: "schedule" }, roomId: ID.room });
  add("enqueue-followup.request.json", "agent.enqueue.request", { executorId: E, operation: "enqueue", source: "followup", roomId: ID.room,
    eventId: ID.event, requestHash: sha(0x5a), hashVersion: 2, parentInvocationId: ID.invocation, waitDeviceServiceId: ID.mini, origin: { kind: "other" } });
  add("enqueue.response.json", "agent.enqueue.response", { seq: 17, state: "queued", duplicate: false });
  add("enqueue-duplicate.response.json", "agent.enqueue.response", { seq: 17, state: "taken", duplicate: true });
  add("enqueue-names-agent.request.json", "agent.enqueue.request", { ...enqueue, agentPrincipal: AGENT }, "reject", "forbidden_field");
  add("enqueue-hash-v1.request.json", "agent.enqueue.request", { ...enqueue, hashVersion: 1 }, "reject", "variant");
  add("receipt.request.json", "agent.receipt.request", { executorId: E, operation: "receipt", seq: 17, originReceiptEvent: ID.event });
  add("wake.request.json", "agent.wake.request", { executorId: E, operation: "wake", deviceServiceId: ID.mini });
  add("wake.response.json", "agent.wake.response", { woken: [18] });
  add("take.request.json", "agent.take.request", { executorId: E, operation: "take", leaseToken: L });
  add("take.response.json", "agent.take.response", { item: { seq: 17, source: "matrix", roomId: ID.room, eventId: ID.event,
    requestHash: sha(0x5a), hashVersion: 2, senderDevice: ID.macbookMatrixDevice, origin: deviceOrigin, originReceiptEvent: ID.event,
    enqueuedAt: T0, takenLeaseGeneration: 41 }, stale: [] });
  add("take-empty-with-stale.response.json", "agent.take.response", { item: null, stale: [15, 16] });
  add("dispatched.request.json", "agent.dispatched.request", { executorId: E, operation: "dispatched", seq: 17, leaseToken: L, invocationId: ID.invocation });
  add("release.request.json", "agent.release.request", { executorId: E, operation: "release", seq: 17, leaseToken: L });
  const commit = { executorId: E, operation: "commit", seq: 17, leaseToken: L, leaseGeneration: 41, invocationId: ID.invocation,
    outcome: "answered", usage: { computeSeconds: 38 }, expectedGeneration: 16, home: home(17), outbox: outbox("answer") };
  add("commit.request.json", "agent.commit.request", commit);
  add("commit-without-home.request.json", "agent.commit.request", (() => { const { home: _h, ...rest } = commit; return { ...rest, outbox: outbox("answer", { statusCode: "memory_not_saved" }) }; })());
  add("commit-stopped.request.json", "agent.commit.request", { ...commit, outcome: "stopped", outbox: outbox("status", { statusCode: "stopped" }) });
  add("commit-occurrence.request.json", "agent.commit.request", (() => { const { invocationId: _i, ...rest } = commit; return { ...rest, occurrenceId: ID.occurrence }; })());
  add("commit.response.json", "agent.commit.response", { transactionId: ID.transaction, homeGeneration: 17 });
  add("commit-skips-generation.request.json", "agent.commit.request", { ...commit, home: home(18) }, "reject", "invariant");
  add("commit-names-owner.request.json", "agent.commit.request", { ...commit, ownerPrincipal: OWNER }, "reject", "forbidden_field");
  add("commit-status-without-code.request.json", "agent.commit.request", { ...commit, outbox: outbox("status") }, "reject", "variant");
  add("learn.request.json", "agent.learn.request", { executorId: E, operation: "learn", leaseToken: L, leaseGeneration: 41, expectedGeneration: 17, home: home(18) });
  add("learn.response.json", "agent.learn.response", { homeGeneration: 18 });
  add("learn-stale-base.request.json", "agent.learn.request", { executorId: E, operation: "learn", leaseToken: L, leaseGeneration: 41, expectedGeneration: 15, home: home(18) }, "reject", "invariant");
  add("abandon-stale.request.json", "agent.abandon.request", { executorId: E, operation: "abandon", seq: 15, leaseToken: L, leaseGeneration: 41,
    reason: "stale", outbox: outbox("status", { statusCode: "couldnt_confirm" }) });
  add("abandon-dispatched.response.json", "agent.abandon.response", { transactionId: ID.transaction, state: "done", outcome: "uncertain" });
  add("abandon-before-dispatch.response.json", "agent.abandon.response", { transactionId: ID.transaction, state: "dropped", outcome: null });
  add("outbox.request.json", "agent.outbox.request", { executorId: E, operation: "outbox", leaseToken: L });
  add("outbox.response.json", "agent.outbox.response", { rows: [{ outboxId: ID.queueOutbox, kind: "answer", statusCode: null, bodySha256: sha(0x0b),
    bodyKey: key("outbox", ID.queueOutbox), transactionId: ID.transaction, queueSeq: 17, invocationId: ID.invocation, occurrenceId: null,
    roomId: ID.room, eventId: ID.event, createdAt: T0 + 40000 }] });
  add("published.request.json", "agent.published.request", { executorId: E, operation: "published", outboxId: ID.queueOutbox, publishedEvent: ID.otherEvent });
  add("home.request.json", "agent.home.request", { executorId: E, operation: "home" });
  add("home-none.response.json", "agent.home.response", { generation: 0, manifestKey: null, manifestSha256: null, committedAt: null });
  add("home.response.json", "agent.home.response", { ...home(17), parentGeneration: 16, committedAt: T0 + 39000 });
  add("ok.response.json", "agent.ok.response", { ok: true });
  add("stale-term.error.json", "agent.error", { error: "matrix_403", details: { reason: "stale_term" } });
  add("stale-generation.error.json", "agent.error", { error: "matrix_409", details: { reason: "stale_generation" } });
  add("queue-full.error.json", "agent.error", { error: "matrix_409", details: { reason: "queue_full" } });
  add("body-key-elsewhere.request.json", "agent.commit.request", { ...commit, outbox: { ...outbox("answer"), bodyKey: `v1/${OWNER}/${AGENT}/blobs/${sha(1)}` } }, "reject", "variant");

  const manifest = { v: 1, owner: OWNER, agent: AGENT, generation: 17, parent: 16, createdAt: T0 + 38000, imageDigest: digest(0xa1),
    configDigest: digest(0xc1), quiesced: true, hermes: { version: "0.11.0", stateDbUserVersion: 12 },
    files: [
      { path: "hermes/state.db", sha256: sha(0x11), size: 1572864, mode: 384, kind: "sqlite" },
      { path: "hermes/SOUL.md", sha256: sha(0x12), size: 2048, mode: 384, kind: "file" },
      { path: "hermes/memories/MEMORY.md", sha256: sha(0x13), size: 4096, mode: 384, kind: "file" },
      { path: "hermes/cron/jobs.json", sha256: sha(0x14), size: 512, mode: 384, kind: "file" },
    ],
    controller: {
      conversations: [{ room: ID.room, storedSession: "20261004_080000_ab12cd", unsubmittedInvocation: null,
        snapshot: { imageDigest: digest(0xa1), configDigest: digest(0xc1), toolsDigest: digest(0x70), systemDigest: digest(0x5e), contextLength: 75000 } }],
      schedules: [{ scheduleId: "morning-brief", definitionDigest: sha(0x3d), nextOccurrenceAt: T0 + 86400000, catchupWindowMs: 120000 }],
    } };
  add("home.manifest.json", "home.manifest", manifest);
  add("home-manifest-outside-hermes.manifest.json", "home.manifest", { ...manifest, files: [...manifest.files, { path: "controller/keys.json", sha256: sha(0x15), size: 10, mode: 384, kind: "file" }] }, "reject", "pattern");
  add("home-manifest-wrong-parent.manifest.json", "home.manifest", { ...manifest, parent: 15 }, "reject", "invariant");
  add("answer.body.json", "outbox.body", { v: 1, kind: "answer", roomId: ID.room, eventId: ID.event, text: "Done. hello.txt says 2026-10-04." });
  add("status.body.json", "outbox.body", { v: 1, kind: "status", roomId: ID.room, eventId: ID.event, statusCode: "couldnt_confirm", devices: ["MacBook Pro"] });
  add("status-unknown-code.body.json", "outbox.body", { v: 1, kind: "status", roomId: ID.room, statusCode: "oops" }, "reject", "variant");

  machine("queue-run.sequence.json", "queue_item", [{ from: "queued", to: "taken", event: "take" }, { from: "taken", to: "done", event: "commit" }]);
  machine("queue-release.sequence.json", "queue_item", [{ from: "queued", to: "taken", event: "take" }, { from: "taken", to: "queued", event: "release_before_dispatch" }, { from: "queued", to: "taken", event: "take" }, { from: "taken", to: "dropped", event: "abandon_before_dispatch" }]);
  machine("queue-followup.sequence.json", "queue_item", [{ from: "waiting_device", to: "queued", event: "wake" }, { from: "queued", to: "taken", event: "take" }, { from: "taken", to: "done", event: "abandon_after_dispatch" }]);
  machine("queue-rerun-done.sequence.json", "queue_item", [{ from: "queued", to: "taken", event: "take" }, { from: "taken", to: "done", event: "commit" }, { from: "done", to: "queued", event: "release_before_dispatch" }], "reject");
  machine("outbox-publish.sequence.json", "outbox_row", [{ from: "committed", to: "published", event: "published" }]);
  machine("outbox-republish.sequence.json", "outbox_row", [{ from: "committed", to: "published", event: "published" }, { from: "published", to: "published", event: "published" }], "reject");

  const vectors = [
    ["state.db", "file"], ["kanban.db", "file"], ["projects.db", "file"], ["SOUL.md", "file"], ["memories/MEMORY.md", "file"],
    ["memories/USER.md", "file"], ["skills/notes/SKILL.md", "file"], ["skills/notes/scripts/run.py", "file"], ["cron/jobs.json", "file"],
    ["config.yaml", "file"], [".env", "file"], ["auth.json", "file"], ["plugins/atum-device/__init__.py", "file"],
    ["plugins/other/plugin.yaml", "file"], ["state.db-wal", "file"], ["state.db-shm", "file"], ["memories/MEMORY.md-journal", "file"],
    ["logs/agent.log", "file"], ["sessions/abc.json", "file"], ["mcp.json", "file"], ["skins/dark.yaml", "file"], ["hooks/pre.py", "file"],
    ["checkpoints/x.json", "file"], ["gateway.pid", "file"], ["gateway.lock", "file"], ["processes.json", "file"], ["crypto.db", "file"],
    ["response_store.db", "file"], ["skills/notes/.venv/bin/python", "file"], ["skills/notes/node_modules/x/index.js", "file"],
    ["memories/link.md", "symlink"], ["memories/hard.md", "hardlink"], ["skills/sock", "socket"], ["memories/fifo", "fifo"],
    ["../outside.md", "file"], ["/etc/passwd", "file"], ["memories//double.md", "file"], [`memories/${"a".repeat(520)}.md`, "file"],
    ["cron/output/run.txt", "file"], ["state.db", "dir"],
  ].map(([path, entry]) => { const [decision, rule] = hydrationDecision(path, entry); return { path, entry, decision, rule }; });
  add("hydration.vectors.json", "hydration.vectors", { vectors });

  return {
    dir: "spec/agent-home/v1",
    contract: {
      contract_id: "atum.agent-home", version: 1, status: "frozen", row: "S1 C0 (one agent everywhere)",
      providers: ["DA (WS-1): queue, home pointer, outbox, in one transaction with the invocation ledger"],
      consumers: ["CX controller (WS-2): inbox, queue worker, home store, outbox publisher"],
      routes: { controller: { base: "/api/matrix/v1/cloud/controller", operations: { "POST /agent": Object.keys(MESSAGES).filter((m) => m.endsWith(".request")).sort() } } },
      s3: { bucket: "atum-agent-homes-<account>", versioned: true, delete: "never (the executor role has no s3:DeleteObject)",
        layout: { blobs: "v1/<owner>/<agent>/blobs/<sha256 hex of plaintext>", manifests: "v1/<owner>/<agent>/generations/<n>.manifest",
          outbox: "v1/<owner>/<agent>/outbox/<outboxId>", staging: "v1/<owner>/<agent>/staging/<migrationId>/<deviceServiceId>/<path>" },
        sealing: "packages/cloud-controller seal(): AES-256-GCM, key HKDF-SHA256(workloadKey, salt 'atum.cloud-controller.sealed/1', info 'seal\\u0000home:v1:<owner>:<agent>'), associated data 'ATUMSEAL1\\u0000home:v1:<owner>:<agent>\\u0000<kind>:<sha256 hex>'" },
      hydration: { root: "HERMES_HOME", allow: ["state.db", "kanban.db", "projects.db", "SOUL.md", "memories/**", "skills/**", "cron/jobs.json"],
        deny_first: ["path rules", "non-regular files", "SQLite sidecars", "dependency trees", "config.yaml, .env, auth.json", "plugins/**", "runtime state"],
        caps: { bytes: P.home_max_bytes, files: P.home_max_files, path_bytes: P.home_path_max_bytes } },
      parameters: P,
      migrations: { reserved: {
        "0181": "WS-1: occurrences per atum.cloud-execution/1 §9 (claim/dispatch/complete/published at /cloud/controller/occurrences), which enqueue into this pack's queue (reserved as 0177 in C0)",
        "0182": "WS-1: cloud_agent_queue, cloud_agent_home, cloud_agent_home_history, cloud_agent_outbox, atum.cloud_controller_agent (reserved as 0175 in C0; after 0180 and 0181, which it references)",
      } },
      types: T,
      directions: {
        controller_to_platform: { description: "The controller to DA with its credential; DA derives owner and agent from the executor.", forbidden_fields: ["owner", "ownerPrincipal", "principal", "agentPrincipal", "payer", "accessToken", "credential", "token", "privateKey"] },
        platform_to_controller: { description: "DA to the controller.", forbidden_fields: ["credential", "recoveryKey", "privateKey", "leaseTokenHash"] },
        platform_to_client: { description: "DA's error envelope.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken"] },
        controller_store: { description: "Objects the controller seals into S3; never read by DA.", forbidden_fields: ["leaseToken", "credential", "accessToken", "recoveryKey", "privateKey"] },
        conformance: { description: "Typed test vectors; not wire payloads.", forbidden_fields: [] },
      },
      messages: MESSAGES,
      invariants: INVARIANTS,
      state_machines: MACHINES,
    },
    fixtures: fx,
  };
}
