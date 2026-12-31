import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import test from "node:test";
import { companyHostRoute } from "./company-host.ts";
import {
  COMPANY_TURN_WIRE,
  companyTurnNoticeDigest,
  companyTurnReplyDigest,
  isLockedCompanyTurnNoticeDigest,
  isMonotonicRoomManifestUpdate,
  lockedNoticeKindForDigest,
  parseCompanyAgentRoomManifest,
  parseCompanyTurnV2Request,
  validateCompanyTurnV2Receipt,
} from "./company-turn-v2.ts";
import { parseCompanyMatrixSessionProjection } from "./hermes-signup.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { providerCustody, sealProviderKey } from "./provider-connection-custody.ts";
import { hostBinding, otherId } from "../../../../spec/company-host/fixtures.ts";

const SPEC_ROOT = resolve(import.meta.dirname, "../../../../spec/company-turn/v2");
const HOST_SECRET = "host-secret";
const HOST_DIGEST = createHash("sha256").update(HOST_SECRET).digest("hex");
const CAP_DIGEST = "5ab4957f129646d893c001168ff83b8c87eb3aa89e663c1d9d1f9fda02314691";
const REPLY_DIGEST_0 = "cb3a9f6aca0c00850a249d4891d34e479b71efcedab6bdbe7d65b7e2a590c753";
const BUSY_VI_DIGEST = "6a89b81349fa4ecf426b0e3575abfc0874e4547a2ecb8a021e7d8ecee647453a";

const CHANNEL_ID = "77000000-0000-4000-8000-000000000091";
const MEMBER_ID = "77000000-0000-4000-8000-000000000092";
const INCARNATION_ID = "77000000-0000-4000-8000-000000000093";
const EXECUTOR_ID = "77000000-0000-4000-8000-000000000094";
const ATTEMPT_ID = "77000000-0000-4000-8000-000000000095";

const DEFAULT_ROOM = "!default-channel:example.invalid";
const PAIR_ROOM = "!pair-room:example.invalid";
const EVENT_ID = "$event-turn-001";
const THREAD_ROOT = "$thread-root-001";

const MEMBER_MXID = "@alice:example.invalid";
const OTHER_MEMBER_MXID = "@bob:example.invalid";
const AGENT_MXID = "@evelyn:example.invalid";
const MANAGER_MXID = "@room-manager:example.invalid";
const OBSOLETE_MANAGER_MXID = "@old-room-manager:example.invalid";
const SERVICE_MXID = "@project-reader:example.invalid";
const OUTSIDER_MXID = "@outsider:example.invalid";

const MEMBER_BINDING = {
  ...structuredClone(hostBinding),
  audience: { kind: "member" as const, id: MEMBER_ID },
  memberPrincipal: MEMBER_ID,
  membershipIncarnation: INCARNATION_ID,
  membershipEpoch: 5,
  budgetScope: INCARNATION_ID,
};

function makeRequest(path: string, value: unknown, headers: Record<string, string> = {}) {
  return new Request(`https://shell.invalid/api/matrix/v1/cloud/host/company/${path}`, {
    method: "POST",
    headers: {
      "X-Atum-Host-Bridge-Contract": "atum.s2.host-bridge/1.0.0",
      "X-Atum-Company-Host": "1",
      "content-type": "application/json",
      authorization: `Bearer ${HOST_SECRET}`,
      "X-Atum-Runtime-Credential": "runtime-secret",
      "X-Atum-Computer": hostBinding.computer,
      "X-Atum-Incarnation": hostBinding.incarnation,
      ...headers,
    },
    body: JSON.stringify(value),
  });
}

function channelRoomState(options: {
  members?: Array<[string, string]>;
  historyVisibility?: string;
  tombstoned?: boolean;
} = {}) {
  const members = options.members ?? [
    [MEMBER_MXID, "join"],
    [AGENT_MXID, "join"],
    [MANAGER_MXID, "join"],
    [SERVICE_MXID, "join"],
  ];
  const state: Record<string, unknown>[] = [
    {
      type: "m.room.create",
      state_key: "",
      content: {
        type: "io.atum.company_channel.v1",
        "io.atum.company_channel": { companyId: hostBinding.companyId, channelId: CHANNEL_ID },
      },
    },
    {
      type: "m.room.history_visibility",
      state_key: "",
      content: { history_visibility: options.historyVisibility ?? "shared" },
    },
    ...members.map(([userId, membership]) => ({
      type: "m.room.member",
      state_key: userId,
      content: { membership },
    })),
  ];
  if (options.tombstoned) {
    state.push({ type: "m.room.tombstone", state_key: "", content: { replacement_room: "!next:example.invalid" } });
  }
  return { state };
}

function pairRoomState(options: {
  members?: Array<[string, string]>;
  roomType?: string;
  joinRule?: string;
  historyVisibility?: string;
  guestAccess?: string;
  markerContent?: Record<string, unknown> | null;
  encrypted?: boolean;
  tombstoned?: boolean;
} = {}) {
  const members = options.members ?? [
    [MEMBER_MXID, "join"],
    [AGENT_MXID, "join"],
    [MANAGER_MXID, "leave"],
  ];
  const state: Record<string, unknown>[] = [
    { type: "m.room.create", sender: MANAGER_MXID, state_key: "", content: {
      type: options.roomType ?? "io.atum.assistant", room_version: "11",
    } },
    { type: "m.room.power_levels", state_key: "", content: {
      users: { [MANAGER_MXID]: 100, [MEMBER_MXID]: 0, [AGENT_MXID]: 0 },
      users_default: 0, events_default: 0, state_default: 100, invite: 100, kick: 100, ban: 100, redact: 100,
    } },
    { type: "m.room.join_rules", state_key: "", content: { join_rule: options.joinRule ?? "invite" } },
    { type: "m.room.history_visibility", state_key: "", content: { history_visibility: options.historyVisibility ?? "joined" } },
    { type: "m.room.guest_access", state_key: "", content: { guest_access: options.guestAccess ?? "forbidden" } },
    ...members.map(([userId, membership]) => ({
      type: "m.room.member",
      state_key: userId,
      content: { membership },
    })),
  ];
  if (options.markerContent !== null) {
    state.push({
      type: "io.atum.company_private_cos",
      state_key: "",
      content: options.markerContent ?? {
        v: 1,
        classification: "company_private_cos",
        companyId: hostBinding.companyId,
        membershipIncarnation: INCARNATION_ID,
        executorId: EXECUTOR_ID,
        attemptId: ATTEMPT_ID,
      },
    });
  }
  if (options.encrypted) {
    state.push({ type: "m.room.encryption", state_key: "", content: { algorithm: "m.megolm.v1.aes-sha2" } });
  }
  if (options.tombstoned) {
    state.push({ type: "m.room.tombstone", state_key: "", content: { replacement_room: "!next:example.invalid" } });
  }
  return { state };
}

function pairEventContext(options: {
  sender?: string;
  originServerTs?: number;
  msgtype?: string;
  redacted?: boolean;
  edited?: boolean;
  state?: Record<string, unknown>[];
} = {}) {
  return {
    state: options.state ?? pairRoomState().state,
    event: {
      room_id: PAIR_ROOM,
      event_id: EVENT_ID,
      sender: options.sender ?? MEMBER_MXID,
      type: "m.room.message",
      origin_server_ts: options.originServerTs ?? 1_700_000_000_000,
      content: {
        msgtype: options.msgtype ?? "m.text",
        body: "Hello Evelyn",
        ...(options.edited ? { "m.relates_to": { rel_type: "m.replace", event_id: "$orig" } } : {}),
      },
      ...(options.redacted ? { unsigned: { redacted_because: { event_id: "$red" } } } : {}),
    },
  };
}

// ── 1. Frozen spec/company-turn/v2 fixture pack round-trip ─────────────────────────────────

test("spec/company-turn/v2 frozen turn request, receipt, vector, and matrix-session fixtures validate exactly", () => {
  const turnDir = join(SPEC_ROOT, "fixtures/turn");
  const turnFiles = readdirSync(turnDir).sort();
  let reqAccept = 0, reqReject = 0, rcptAccept = 0, rcptReject = 0;

  for (const file of turnFiles) {
    const doc = JSON.parse(readFileSync(join(turnDir, file), "utf8"));
    const isReject = file.endsWith(".reject.json");
    if (file.includes(".request.")) {
      const parsed = parseCompanyTurnV2Request(doc);
      if (isReject) {
        assert.equal(parsed, null, `expected reject request to fail: ${file}`);
        reqReject++;
      } else {
        assert.notEqual(parsed, null, `expected accept request to pass: ${file}`);
        if (parsed!.phase === "check" && parsed!.request.kind === "notice") {
          assert.equal(isLockedCompanyTurnNoticeDigest(parsed!.request.payloadDigest), true, `locked notice digest: ${file}`);
        }
        reqAccept++;
      }
    } else if (file.includes(".receipt.")) {
      const phase = file.startsWith("reserve.") ? "reserve" : file.startsWith("check.") ? "check" : "settle";
      const audiences: Array<"company" | "member"> = file.includes(".company.")
        ? ["company"]
        : file.includes(".member.")
          ? ["member"]
          : ["company", "member"];
      if (isReject) {
        for (const audience of audiences) {
          assert.equal(validateCompanyTurnV2Receipt(phase, audience, doc), null, `expected reject receipt to fail (${audience}): ${file}`);
        }
        rcptReject++;
      } else {
        for (const audience of audiences) {
          assert.notEqual(validateCompanyTurnV2Receipt(phase, audience, doc), null, `expected accept receipt to pass (${audience}): ${file}`);
        }
        rcptAccept++;
      }
    }
  }
  assert.ok(reqAccept >= 20 && reqReject >= 6, `requests accept=${reqAccept} reject=${reqReject}`);
  assert.ok(rcptAccept >= 18 && rcptReject >= 5, `receipts accept=${rcptAccept} reject=${rcptReject}`);

  // All 10 locked notice vectors match exact SHA-256 NFC digest.
  const vecDir = join(SPEC_ROOT, "fixtures/vector");
  let noticeVectors = 0, replyVectors = 0;
  for (const file of readdirSync(vecDir).sort()) {
    const doc = JSON.parse(readFileSync(join(vecDir, file), "utf8"));
    if (file.startsWith("notice-line.") && !file.endsWith(".reject.json")) {
      assert.equal(companyTurnNoticeDigest(doc.body), doc.payloadDigest, file);
      assert.equal(lockedNoticeKindForDigest(doc.payloadDigest), doc.kind, file);
      noticeVectors++;
    } else if (file.startsWith("payload-digest.")) {
      assert.equal(companyTurnReplyDigest(doc.messageType, doc.body), doc.payloadDigest, file);
      replyVectors++;
    }
  }
  assert.equal(noticeVectors, 10);
  assert.equal(replyVectors, 3);

  // Matrix session projection fixtures.
  const projDir = join(SPEC_ROOT, "fixtures/projection");
  for (const file of readdirSync(projDir).sort()) {
    if (!file.startsWith("matrix-session.")) continue;
    const doc = JSON.parse(readFileSync(join(projDir, file), "utf8"));
    const parsed = parseCompanyMatrixSessionProjection(doc);
    if (file.endsWith(".reject.json")) {
      assert.equal(parsed, null, `expected reject projection to fail: ${file}`);
    } else {
      assert.notEqual(parsed, null, `expected accept projection to pass: ${file}`);
    }
  }
});

// ── 2. Default-OFF flag ATUM_COMPANY_S2_RUNTIME_ENABLED=false ──────────────────────────────

test("default-OFF flag blocks turn v2, source v2, and health with zero SQL or Synapse calls while preserving v1 source", async () => {
  let rpcCalls = 0;
  let synapseCalls = 0;
  const deps = {
    enrollments: async () => [{
      computer: hostBinding.computer, incarnation: hostBinding.incarnation, digest: HOST_DIGEST, owners: [hostBinding.owner],
    }],
    rpc: async (name: string) => {
      rpcCalls++;
      if (name === "company_host_binding") return hostBinding;
      if (name === "s2_company_turn") return { state: "reserved" };
      throw new Error(`unexpected rpc ${name}`);
    },
    verifyEvidence: async () => ({}),
    verifySource: async () => {
      synapseCalls++;
      return {
        room: DEFAULT_ROOM, event: EVENT_ID, channelId: CHANNEL_ID, memberPrincipal: MEMBER_ID,
        admissionGeneration: 1, channelGeneration: 1, threadRootEventId: THREAD_ROOT, originServerTs: Date.now(),
      };
    },
    roomState: async () => { synapseCalls++; return channelRoomState(); },
  };

  // Flag omitted (default false): turn, source-with-request, and health all return 503 with ZERO SQL/Synapse calls.
  const turnRoute = companyHostRoute(deps, "turn");
  const sourceRoute = companyHostRoute(deps, "source");
  const healthRoute = companyHostRoute(deps, "health");

  const v2Body = { room: DEFAULT_ROOM, event: EVENT_ID, phase: "reserve", request: { capabilityDigest: CAP_DIGEST } };
  assert.equal((await turnRoute(makeRequest("turn", v2Body))).status, 503);
  assert.equal((await sourceRoute(makeRequest("source", v2Body))).status, 503);
  assert.equal((await healthRoute(makeRequest("health", {
    schemaVersion: 1,
    healthy: true,
    pluginRevision: "rev-1",
    imageLabel: true,
    joinedRooms: [DEFAULT_ROOM],
    pendingInvites: [],
    containerStartedAt: "2026-12-15T00:00:00Z",
  }))).status, 503);
  assert.equal(rpcCalls, 0);
  assert.equal(synapseCalls, 0);

  // Legacy v1 source route remains untouched when flag is OFF.
  const v1Res = await sourceRoute(makeRequest("source", { room: DEFAULT_ROOM, event: EVENT_ID, phase: "reserve" }));
  assert.equal(v1Res.status, 200);
  assert.equal((await v1Res.json()).receipt.state, "reserved");
});

// ── 3. Default Channel (company) Reader-Set & Manager Matrix (U1-2 + R3-3) ─────────────────

function channelHarness(options: {
  roomState?: unknown | null;
  authorized?: Record<string, unknown>;
  originServerTs?: number;
  nowMs?: number;
  turnReceipt?: unknown;
  verifySourceThrows?: Error;
  senderUserId?: string;
  readersDenied?: boolean;
  mode?: "turn" | "relay";
  runtime?: boolean;
  replyCheck?: (call: number) => unknown;
} = {}) {
  const nowMs = options.nowMs ?? 1_700_000_000_000;
  const sqlCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const route = companyHostRoute({
    companyS2RuntimeEnabled: () => options.runtime ?? true,
    now: () => nowMs,
    enrollments: async () => [{
      computer: hostBinding.computer, incarnation: hostBinding.incarnation, digest: HOST_DIGEST, owners: [hostBinding.owner],
    }],
    rpc: async (name, args) => {
      sqlCalls.push({ name, args });
      if (name === "company_host_binding") return hostBinding;
      if (name === "company_turn_readers") {
        // Exactly atum.company_turn_readers (0655 §3.2) for the default channel.
        assert.deepEqual(args, { p_credential: "runtime-secret", p_room: DEFAULT_ROOM });
        if (options.readersDenied) throw new MatrixAuthorityError(403);
        return options.authorized ?? {
          schemaVersion: 1,
          audience: "company",
          room: DEFAULT_ROOM,
          channelId: CHANNEL_ID,
          agentUserId: AGENT_MXID,
          historyVisibility: "shared",
          managerUserId: MANAGER_MXID,
          memberUserIds: [MEMBER_MXID, OTHER_MEMBER_MXID],
          serviceUserIds: [SERVICE_MXID],
        };
      }
      if (name === "scoped_work_route") return { route: "wallet" };
      if (name === "scoped_work_stop_route") return { unavailable: true };
      if (name === "scoped_work_reply_check" && options.replyCheck)
        return options.replyCheck(sqlCalls.filter(c => c.name === name).length);
      if (name === "company_turn" || name === "scoped_work_reserve") {
        if (name === "scoped_work_reserve") {
          assert.equal(Object.hasOwn(args, "p_phase"), false);
          return { state: "reserved", thread: THREAD_ROOT };
        }
        if (options.turnReceipt !== undefined) return options.turnReceipt;
        if (args.p_phase === "reserve") return { state: "reserved", thread: THREAD_ROOT };
        if (args.p_phase === "check") {
          const src = args.p_source as { readersProved?: boolean };
          return src.readersProved ? { state: "checked", thread: THREAD_ROOT } : { state: "closed" };
        }
        return { state: "settled", publication: "reply" };
      }
      throw new Error(`unexpected rpc ${name}`);
    },
    verifyEvidence: async () => ({}),
    verifySource: async () => {
      if (options.verifySourceThrows) throw options.verifySourceThrows;
      return {
        room: DEFAULT_ROOM,
        event: EVENT_ID,
        channelId: CHANNEL_ID,
        memberPrincipal: MEMBER_ID,
        admissionGeneration: 2,
        channelGeneration: 4,
        threadRootEventId: THREAD_ROOT,
        originServerTs: options.originServerTs ?? nowMs - 10_000,
        senderUserId: options.senderUserId ?? MEMBER_MXID,
      };
    },
    roomState: async () => options.roomState === undefined ? channelRoomState() : options.roomState,
  }, options.mode ?? "turn");
  return { route, sqlCalls };
}

test("the existing host and room authorize Work with the same turn capability", async () => {
  const request = { room: DEFAULT_ROOM, event: EVENT_ID, capabilityDigest: CAP_DIGEST, phase: "start", message: "Hello" };
  const previous = process.env.ATUM_COMPANY_BASE_MAC_ENABLED;
  try {
    process.env.ATUM_COMPANY_BASE_MAC_ENABLED = "true";
    const reserve = channelHarness();
    assert.equal((await reserve.route(makeRequest("turn", {
      room: DEFAULT_ROOM, event: EVENT_ID, phase: "reserve", request: { capabilityDigest: CAP_DIGEST },
    }))).status, 200);
    assert.equal(reserve.sqlCalls.filter(c => c.name === "scoped_work_reserve").length, 1);
    const relay = channelHarness({ mode: "relay" });
    const send = (input: unknown) => relay.route(makeRequest("relay", input));
    assert.equal((await send({ ...request, endpoint: "https://elsewhere.invalid" })).status, 400);
    assert.equal((await send({ ...request, threadId: "another-thread" })).status, 400);
    assert.equal((await send({ ...request, phase: "reserve" })).status, 400);
    assert.equal((await relay.route(makeRequest("relay", request, { "X-Atum-Principal": "owner" }))).status, 403);
    assert.equal(relay.sqlCalls.length, 0);
    const ok = await send(request);
    assert.equal(ok.status, 200);
    assert.deepEqual((await ok.json()).receipt, { route: "wallet" });
    assert.deepEqual(relay.sqlCalls.filter(c => c.name !== "company_host_binding"), [{
      name: "scoped_work_route", args: {
        p_credential: "runtime-secret", p_room: DEFAULT_ROOM, p_event: EVENT_ID,
        p_capability_digest: CAP_DIGEST, p_grant: null, p_thread: null, p_run: null,
      },
    }]);
    const off = channelHarness({ mode: "relay", runtime: false });
    assert.equal((await off.route(makeRequest("relay", request))).status, 503);
    assert.equal(off.sqlCalls.length, 0);
    delete process.env.ATUM_COMPANY_BASE_MAC_ENABLED;
    const disabled = channelHarness({ mode: "relay" });
    assert.deepEqual((await (await disabled.route(makeRequest("relay", request))).json()).receipt, { route: "wallet" });
    assert.ok(disabled.sqlCalls.every(c => c.name === "company_host_binding"));
  } finally {
    if (previous === undefined) delete process.env.ATUM_COMPANY_BASE_MAC_ENABLED;
    else process.env.ATUM_COMPANY_BASE_MAC_ENABLED = previous;
  }
});

test("a stop keeps the host and binding checks, skips only the live room proof, and reports an undeliverable stop", async t => {
  const previous = process.env;
  process.env = { ...previous, ATUM_COMPANY_BASE_MAC_ENABLED: "true" };
  t.after(() => { process.env = previous; });
  const stop = { room: DEFAULT_ROOM, event: EVENT_ID, capabilityDigest: CAP_DIGEST, grantId: randomUUID(), phase: "interrupt" };
  // The room can no longer be proved. A stop only withholds, so it must still reach the SQL fence.
  const h = channelHarness({ mode: "relay", readersDenied: true, roomState: null });
  const res = await h.route(makeRequest("relay", stop));
  // SQL fenced the run but named no deliverable target: unavailable, never {interrupted:true}.
  assert.equal(res.status, 503);
  assert.equal(Object.hasOwn(await res.json(), "receipt"), false);
  assert.deepEqual(h.sqlCalls.map(c => c.name),
    ["company_host_binding", "company_host_binding", "scoped_work_stop_route"]);
  assert.deepEqual(h.sqlCalls.at(-1)?.args, {
    p_credential: "runtime-secret", p_room: DEFAULT_ROOM, p_event: EVENT_ID,
    p_capability_digest: CAP_DIGEST, p_grant: stop.grantId,
  });
  // Another computer's attestation, or a body naming a target, never reaches SQL.
  for (const [body, headers, status] of [
    [stop, { "X-Atum-Computer": otherId }, 403], [{ ...stop, threadId: "thread:x", runId: "run:x" }, {}, 400],
  ] as const) {
    const refused = channelHarness({ mode: "relay" });
    assert.equal((await refused.route(makeRequest("relay", body, headers))).status, status);
    assert.equal(refused.sqlCalls.some(c => c.name === "scoped_work_stop_route"), false);
  }
});

test("an enabled company reply check asks SQL whether the reply is scoped, and releases a scoped one only after the original run and SQL both still agree", async t => {
  const previous = process.env;
  process.env = {
    ...previous, ATUM_COMPANY_BASE_MAC_ENABLED: "true",
    ATUM_PROVIDER_CONNECTION_SEALING_KEY: Buffer.alloc(32, 15).toString("base64url"),
    ATUM_COMPANY_BASE_MAC_ENDPOINT_SUFFIXES: ".relay.example",
  };
  t.after(() => { process.env = previous; });
  const reply = { room: DEFAULT_ROOM, event: EVENT_ID, phase: "check", request: {
    capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 0, chunkCount: 3, payloadDigest: REPLY_DIGEST_0,
  } };
  const checked = { state: "checked", thread: THREAD_ROOT };
  const owner = randomUUID(), deviceServiceId = randomUUID(), turnId = randomUUID();
  const url = "https://linked-mac.relay.example/mcp", expiresAt = Date.now() + 420_000;
  const original = { threadId: "thread:private", runId: "run:private" };
  const scoped = { kind: "scoped", receipt: checked, route: {
    route: "work", companyId: hostBinding.companyId, agentId: randomUUID(), turnId, roomIncarnation: randomUUID(),
    processGeneration: 1, epoch: 1, environmentId: randomUUID(), environmentKeySha256: "d".repeat(64), owner, plan: "claude",
    server: { deviceServiceId, url, expiresAt, keyVersion: 1, sealedCredential: sealProviderKey("opaque-bearer",
      providerCustody()!, "work_t3_mcp", JSON.stringify([owner, deviceServiceId, url, expiresAt])) },
    grantId: randomUUID(), ...original,
  } };
  // A bound Work server: only initialization and teardown are ever acceptable here.
  const work = { answer: "verified" as string | null | 403, steps: [] as string[], probes: [] as (string | null)[] };
  t.mock.method(globalThis, "fetch", async (input: string, init: RequestInit) => {
    assert.equal(input, url);
    const headers = new Headers(init.headers);
    assert.equal(headers.get("authorization"), "Bearer opaque-bearer");
    work.probes.push(headers.get("x-atum-work-original"));
    if (init.method === "DELETE") { work.steps.push("DELETE"); return new Response(null, { status: 204 }); }
    const { method, id, params } = JSON.parse(String(init.body));
    work.steps.push(method);
    if (method === "notifications/initialized") return new Response(null, { status: 202 });
    assert.equal(method, "initialize");
    if (work.answer === 403) return new Response(null, { status: 403 });
    return Response.json({ jsonrpc: "2.0", id, result: {
      protocolVersion: params.protocolVersion, serverInfo: { name: "Work", version: "1" }, capabilities: { tools: {} },
    } }, { headers: { "x-atum-work-binding": "accepted", "mcp-session-id": "bound", ...(work.answer ? { "x-atum-work-original": work.answer } : {}) } });
  });
  const run = async (options: Parameters<typeof channelHarness>[0], body: unknown = reply) => {
    work.steps = [];
    work.probes = [];
    const h = channelHarness(options);
    const res = await h.route(makeRequest("turn", body));
    return { status: res.status, body: await res.json(), checks: h.sqlCalls.filter(c => c.name === "scoped_work_reply_check"),
      plain: h.sqlCalls.filter(c => c.name === "company_turn").length };
  };

  // Ordinary turn: the wrapper's receipt is the 0672 receipt, with no Work traffic at all.
  const ordinary = await run({ replyCheck: () => ({ kind: "ordinary", receipt: checked }) });
  assert.equal(ordinary.status, 200);
  assert.deepEqual(ordinary.body.receipt, checked);
  assert.equal(ordinary.plain, 0);
  assert.equal(ordinary.checks.length, 1);
  assert.deepEqual(Object.keys(ordinary.checks[0]!.args).sort(), ["p_credential", "p_event", "p_request", "p_room", "p_source"]);
  assert.deepEqual(ordinary.checks[0]!.args.p_request, reply.request);
  assert.equal((ordinary.checks[0]!.args.p_source as { readersProved?: boolean }).readersProved, true);
  assert.deepEqual(work.steps, []);

  // A notice stays on the plain check and never costs a Work request.
  const notice = await run({}, { ...reply, request: { ...reply.request, kind: "notice", chunkCount: 1, payloadDigest: BUSY_VI_DIGEST } });
  assert.deepEqual([notice.status, notice.plain, notice.checks.length, work.steps.length], [200, 1, 0, 0]);

  // Scoped: one content-free question to the original run, then the same SQL check again.
  const released = await run({ replyCheck: () => scoped });
  assert.equal(released.status, 200);
  assert.deepEqual(released.body.receipt, checked);
  assert.equal(JSON.stringify(released.body).includes(original.runId), false);
  assert.equal(released.checks.length, 2);
  assert.deepEqual(released.checks[1]!.args, released.checks[0]!.args);
  assert.deepEqual(work.steps, ["initialize", "notifications/initialized", "DELETE"]);
  assert.deepEqual(JSON.parse(Buffer.from(work.probes[0]!, "base64url").toString()), [turnId, original.threadId, original.runId]);
  assert.deepEqual(work.probes.slice(1), [null, null]);

  // An unbound HTTP refusal proves nothing about the run. Withhold the reply
  // both then and when a bound server answers without verifying the original.
  for (const answer of ["v1", null, "accepted", 403] as const) {
    work.answer = answer;
    const withheld = await run({ replyCheck: () => scoped });
    assert.equal(withheld.status, answer === 403 ? 503 : 403);
    assert.equal(Object.hasOwn(withheld.body, "receipt"), false);
    assert.equal(withheld.checks.length, 1);
    assert.deepEqual(work.steps, answer === 403 ? ["initialize"] : ["initialize", "notifications/initialized", "DELETE"]);
  }
  work.answer = "verified";

  // A cloud withdrawal, replacement or a different answer between the two SQL checks withholds the reply.
  for (const second of [
    { kind: "blocked", receipt: { state: "closed" } }, { kind: "ordinary", receipt: checked },
    { ...scoped, route: { ...scoped.route, epoch: 2 } }, { ...scoped, receipt: { state: "checked", thread: "$other" } },
  ]) {
    const raced = await run({ replyCheck: call => call === 1 ? scoped : second });
    assert.equal(raced.status, 403, JSON.stringify(second));
    assert.equal(Object.hasOwn(raced.body, "receipt"), false);
  }

  // Blocked never releases. A refusal SQL already recorded passes through unchanged.
  const blocked = await run({ replyCheck: () => ({ kind: "blocked", receipt: checked }) });
  assert.deepEqual([blocked.status, Object.hasOwn(blocked.body, "receipt"), work.steps.length], [403, false, 0]);
  const closed = await run({ replyCheck: () => ({ kind: "blocked", receipt: { state: "closed" } }) });
  assert.deepEqual([closed.status, closed.body.receipt], [200, { state: "closed" }]);

  // Anything the contract does not describe is the platform's fault, and no Work server hears of it.
  for (const malformed of [
    checked, { kind: "ordinary", receipt: checked, route: scoped.route }, { kind: "scoped", receipt: checked },
    { kind: "scoped", receipt: { state: "closed" }, route: scoped.route }, { kind: "other", receipt: checked },
    { kind: "scoped", receipt: checked, route: { ...scoped.route, runId: null } }, { kind: "ordinary" }, null,
  ]) {
    const refused = await run({ replyCheck: () => malformed });
    assert.equal(refused.status, 503, JSON.stringify(malformed));
    assert.equal(Object.hasOwn(refused.body, "receipt"), false);
    assert.deepEqual(work.steps, []);
  }

  // A lost live proof still records the cancellation through the same wrapper, without Work.
  const lost = await run({ readersDenied: true, replyCheck: () => ({ kind: "ordinary", receipt: { state: "closed" } }) });
  assert.deepEqual([lost.status, lost.body.receipt, lost.checks[0]!.args.p_source], [200, { state: "closed" }, { readersProved: false }]);

  // Flag off: exactly the plain 0672 check as before.
  delete process.env.ATUM_COMPANY_BASE_MAC_ENABLED;
  const off = await run({});
  assert.deepEqual([off.status, off.body.receipt, off.plain, off.checks.length, work.steps.length], [200, checked, 1, 0, 0]);
});

test("default channel reserve accepts managed room with active manager joined and rejects every R3-3 / U1-2 reader violation", async () => {
  const reserveReq = { room: DEFAULT_ROOM, event: EVENT_ID, phase: "reserve", request: { capabilityDigest: CAP_DIGEST } };

  // Valid default room with active manager joined -> 200 reserved with thread.
  const ok = channelHarness();
  const okRes = await ok.route(makeRequest("turn", reserveReq));
  assert.equal(okRes.status, 200);
  const okBody = await okRes.json();
  assert.equal(okBody.wire, COMPANY_TURN_WIRE);
  assert.deepEqual(okBody.receipt, { state: "reserved", thread: THREAD_ROOT });

  // Every failure case must refuse 403 BEFORE calling company_turn SQL!
  const cases: Array<[string, Parameters<typeof channelHarness>[0]]> = [
    ["manager absent", { roomState: channelRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"]] }) }],
    ["manager only invited", { roomState: channelRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [MANAGER_MXID, "invite"]] }) }],
    ["obsolete manager joined", { roomState: channelRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [MANAGER_MXID, "join"], [OBSOLETE_MANAGER_MXID, "join"]] }) }],
    ["extra joined outsider", { roomState: channelRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [MANAGER_MXID, "join"], [OUTSIDER_MXID, "join"]] }) }],
    ["pending invite to outsider", { roomState: channelRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [MANAGER_MXID, "join"], [OUTSIDER_MXID, "invite"]] }) }],
    ["tombstoned room", { roomState: channelRoomState({ tombstoned: true }) }],
    ["history not shared", { roomState: channelRoomState({ historyVisibility: "joined" }) }],
    ["event older than 180s", { originServerTs: 1_700_000_000_000 - 180_001 }],
    ["event >5s in future", { originServerTs: 1_700_000_000_000 + 5_001 }],
    ["sender not in expectedMembers (removal in flight)", { senderUserId: OUTSIDER_MXID }],
    ["room state missing", { roomState: null }],
  ];
  for (const [label, opts] of cases) {
    const h = channelHarness(opts);
    const res = await h.route(makeRequest("turn", reserveReq));
    assert.equal(res.status, 403, label);
    assert.equal(h.sqlCalls.some(c => c.name === "company_turn"), false, `${label}: must not call company_turn`);
  }
});

// ── 4. Private Pair Room (member) Two-Party Proof Matrix (U1-2 + R3-3) ─────────────────────

function pairHarness(options: {
  roomState?: unknown | null;
  roomEvent?: unknown | null;
  pairIncarnation?: string;
  nowMs?: number;
  turnReceipt?: unknown;
} = {}) {
  const nowMs = options.nowMs ?? 1_700_000_000_000;
  const sqlCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const route = companyHostRoute({
    companyS2RuntimeEnabled: () => true,
    now: () => nowMs,
    enrollments: async () => [{
      computer: hostBinding.computer, incarnation: hostBinding.incarnation, digest: HOST_DIGEST, owners: [hostBinding.owner],
    }],
    rpc: async (name, args) => {
      sqlCalls.push({ name, args });
      if (name === "company_host_binding") return MEMBER_BINDING;
      if (name === "company_turn_readers") {
        // Exactly atum.company_turn_readers (0655 §3.2) for a private pair room.
        assert.deepEqual(args, { p_credential: "runtime-secret", p_room: PAIR_ROOM });
        return {
          schemaVersion: 1,
          audience: "member",
          room: PAIR_ROOM,
          agentUserId: AGENT_MXID,
          memberUserId: MEMBER_MXID,
          historyVisibility: "joined",
          joinRule: "invite",
          roomType: "io.atum.assistant",
          pairState: {
            v: 1,
            classification: "company_private_cos",
            companyId: hostBinding.companyId,
            membershipIncarnation: options.pairIncarnation ?? INCARNATION_ID,
            executorId: EXECUTOR_ID,
            attemptId: ATTEMPT_ID,
          },
        };
      }
      if (name === "company_turn") {
        if (options.turnReceipt !== undefined) return options.turnReceipt;
        if (args.p_phase === "reserve") return { state: "reserved" };
        if (args.p_phase === "check") {
          const src = args.p_source as { readersProved?: boolean };
          return src.readersProved ? { state: "checked" } : { state: "closed" };
        }
        return { state: "settled", publication: "reply" };
      }
      throw new Error(`unexpected rpc ${name}`);
    },
    verifyEvidence: async () => ({}),
    roomState: async () => options.roomState === undefined ? pairRoomState() : options.roomState,
    roomEvent: async () => options.roomEvent === undefined ? pairEventContext({ originServerTs: nowMs - 5_000 }) : options.roomEvent,
  }, "turn");
  return { route, sqlCalls };
}

test("pair room reserve enforces exact two-party proof (no manager, no third user, exact marker & policy)", async () => {
  const reserveReq = { room: PAIR_ROOM, event: EVENT_ID, phase: "reserve", request: { capabilityDigest: CAP_DIGEST } };

  // Valid two-party room -> 200 reserved with NO thread key.
  const ok = pairHarness();
  const okRes = await ok.route(makeRequest("turn", reserveReq));
  assert.equal(okRes.status, 200);
  assert.deepEqual((await okRes.json()).receipt, { state: "reserved" });

  // Member receipt illegally returning a thread key must fail closed 503.
  const badReceipt = pairHarness({ turnReceipt: { state: "reserved", thread: THREAD_ROOT } });
  assert.equal((await badReceipt.route(makeRequest("turn", reserveReq))).status, 503);

  const cases: Array<[string, Parameters<typeof pairHarness>[0]]> = [
    ["SQL names another membership incarnation", { pairIncarnation: otherId }],
    ["third member joined", { roomState: pairRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [OTHER_MEMBER_MXID, "join"]] }) }],
    ["manager joined as third user", { roomState: pairRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [MANAGER_MXID, "join"]] }) }],
    ["extra invitee", { roomState: pairRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [OUTSIDER_MXID, "invite"]] }) }],
    ["missing incarnation marker", { roomState: pairRoomState({ markerContent: null }) }],
    ["wrong incarnation marker", {
      roomState: pairRoomState({
        markerContent: {
          v: 1, classification: "company_private_cos", companyId: hostBinding.companyId,
          membershipIncarnation: otherId, executorId: EXECUTOR_ID, attemptId: ATTEMPT_ID,
        },
      }),
    }],
    ["join rule not invite", { roomState: pairRoomState({ joinRule: "public" }) }],
    ["history visibility not joined", { roomState: pairRoomState({ historyVisibility: "shared" }) }],
    ["guest access not forbidden", { roomState: pairRoomState({ guestAccess: "can_join" }) }],
    ["wrong room type", { roomState: pairRoomState({ roomType: "io.atum.company_channel.v1" }) }],
    ["encrypted room", { roomState: pairRoomState({ encrypted: true }) }],
    ["tombstoned pair room", { roomState: pairRoomState({ tombstoned: true }) }],
    ["sender is agent", { roomEvent: pairEventContext({ sender: AGENT_MXID, originServerTs: 1_700_000_000_000 - 1_000 }) }],
    ["stale event >180s", { roomEvent: pairEventContext({ originServerTs: 1_700_000_000_000 - 180_001 }) }],
  ];
  for (const [label, opts] of cases) {
    const h = pairHarness(opts);
    const res = await h.route(makeRequest("turn", reserveReq));
    assert.equal(res.status, 403, label);
    assert.equal(h.sqlCalls.some(c => c.name === "company_turn"), false, `${label}: must not call company_turn`);
  }
});

// ── 5. Publication check & settle rules (U1-3 + R3-4) ──────────────────────────────────────

test("check validates notice digest before cancellation, forwards failed live proof to cancel, and settle strips raw secrets", async () => {
  // Valid reply check for channel.
  const okCheck = channelHarness();
  const replyCheckRes = await okCheck.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 0, chunkCount: 3, payloadDigest: REPLY_DIGEST_0 },
  }));
  assert.equal(replyCheckRes.status, 200);
  assert.deepEqual((await replyCheckRes.json()).receipt, { state: "checked", thread: THREAD_ROOT });

  // Valid locked notice check.
  const noticeOk = channelHarness();
  const noticeRes = await noticeOk.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "notice", chunkIndex: 0, chunkCount: 1, payloadDigest: BUSY_VI_DIGEST },
  }));
  assert.equal(noticeRes.status, 200);

  // Notice digest NOT in frozen table -> refused 403 BEFORE calling SQL (cannot cancel another execution's plan!).
  const badDigest = channelHarness();
  const badDigestRes = await badDigest.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "notice", chunkIndex: 0, chunkCount: 1, payloadDigest: "f".repeat(64) },
  }));
  assert.equal(badDigestRes.status, 403);
  assert.equal(badDigest.sqlCalls.some(c => c.name === "company_turn"), false);

  // Failed live reader-set proof at check (outsider joined between chunks) MUST still call company_turn with readersProved=false so SQL cancels!
  const failedProof = channelHarness({
    roomState: channelRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [MANAGER_MXID, "join"], [OUTSIDER_MXID, "join"]] }),
  });
  const cancelledRes = await failedProof.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 1, chunkCount: 3, payloadDigest: REPLY_DIGEST_0 },
  }));
  assert.equal(cancelledRes.status, 200);
  assert.deepEqual((await cancelledRes.json()).receipt, { state: "closed" });
  const turnCall = failedProof.sqlCalls.find(c => c.name === "company_turn");
  assert.ok(turnCall);
  // 0655 §3.1: a failed check sends exactly {"readersProved": false}, which SQL records as a cancellation.
  assert.deepEqual(turnCall.args.p_source, { readersProved: false });

  // SQL refusing the reader set itself (room not reconciled, manager released) is also a lost proof at check.
  const readersRefused = channelHarness({ readersDenied: true });
  const refusedRes = await readersRefused.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 1, chunkCount: 3, payloadDigest: REPLY_DIGEST_0 },
  }));
  assert.equal(refusedRes.status, 200);
  assert.deepEqual((await refusedRes.json()).receipt, { state: "closed" });
  assert.deepEqual(readersRefused.sqlCalls.find(c => c.name === "company_turn")!.args.p_source, { readersProved: false });

  // Defense-in-depth: if SQL erroneously returned checked when readersProved=false, Shell MUST fail closed 503.
  const buggySql = channelHarness({
    roomState: channelRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [OUTSIDER_MXID, "join"]] }),
    turnReceipt: { state: "checked", thread: THREAD_ROOT },
  });
  assert.equal((await buggySql.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 0, chunkCount: 1, payloadDigest: REPLY_DIGEST_0 },
  }))).status, 503);

  // Pair room failed proof at check (manager joined as 3rd user) also notifies SQL with readersProved=false.
  const pairFailed = pairHarness({
    roomState: pairRoomState({ members: [[MEMBER_MXID, "join"], [AGENT_MXID, "join"], [MANAGER_MXID, "join"]] }),
  });
  const pairCancelRes = await pairFailed.route(makeRequest("turn", {
    room: PAIR_ROOM, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 0, chunkCount: 1, payloadDigest: REPLY_DIGEST_0 },
  }));
  assert.equal(pairCancelRes.status, 200);
  assert.deepEqual((await pairCancelRes.json()).receipt, { state: "closed" });
  const pairCall = pairFailed.sqlCalls.find(c => c.name === "company_turn");
  assert.deepEqual(pairCall!.args.p_source, { readersProved: false });

  // Settle: normal answered=true -> reply; leaking capability from SQL -> 503.
  const settleOk = channelHarness({ turnReceipt: { state: "settled", publication: "reply" } });
  const settleRes = await settleOk.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "settle",
    request: { capabilityDigest: CAP_DIGEST, answered: true },
  }));
  assert.equal(settleRes.status, 200);
  assert.deepEqual((await settleRes.json()).receipt, { state: "settled", publication: "reply" });

  const settleLeak = channelHarness({ turnReceipt: { state: "settled", publication: "reply", capability: "leak" } });
  assert.equal((await settleLeak.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "settle",
    request: { capabilityDigest: CAP_DIGEST, answered: true },
  }))).status, 503);
});

test("each check re-proves the pair event and epoch and binds the channel receipt to the verified thread", async () => {
  const payload = { room: PAIR_ROOM, event: EVENT_ID, phase: "check", request: {
    capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 0, chunkCount: 1, payloadDigest: REPLY_DIGEST_0,
  } };
  for (const options of [
    { pairIncarnation: otherId }, { roomEvent: null }, { roomEvent: pairEventContext({ redacted: true }) },
    { roomEvent: pairEventContext({ sender: OTHER_MEMBER_MXID }) },
  ]) {
    const h = pairHarness(options);
    const res = await h.route(makeRequest("turn", payload));
    assert.equal(res.status, 200);
    assert.deepEqual((await res.json()).receipt, { state: "closed" });
    const call = h.sqlCalls.find(c => c.name === "company_turn");
    assert.deepEqual(call?.args.p_source, { readersProved: false });
  }
  const wrongThread = channelHarness({ turnReceipt: { state: "checked", thread: "$wrong" } });
  assert.equal((await wrongThread.route(makeRequest("turn", { ...payload, room: DEFAULT_ROOM }))).status, 503);
});

test("all ten frozen EN/VI notice digests reach publication check for both audiences", async () => {
  const dir = join(SPEC_ROOT, "fixtures/vector");
  let count = 0;
  for (const name of readdirSync(dir).filter(n => n.startsWith("notice-line.") && !n.endsWith(".reject.json"))) {
    const { payloadDigest } = JSON.parse(readFileSync(join(dir, name), "utf8"));
    for (const [room, h] of [[PAIR_ROOM, pairHarness()], [DEFAULT_ROOM, channelHarness()]] as const) {
      const res = await h.route(makeRequest("turn", { room, event: EVENT_ID, phase: "check",
        request: { capabilityDigest: CAP_DIGEST, kind: "notice", chunkIndex: 0, chunkCount: 1, payloadDigest } }));
      assert.equal(res.status, 200, name);
      assert.equal((await res.json()).receipt.state, "checked", name);
      count++;
    }
  }
  assert.equal(count, 20);
});

// ── 6. Health Report Route (§4.7 / U1-7) ───────────────────────────────────────────────────

test("health route forwards exactly 0655's p_report and validates its exact receipt", async () => {
  const seen: Array<Record<string, unknown>> = [];
  let healthReceipt: unknown = { schemaVersion: 1, recorded: true, restartPending: false, outsidePartition: false };
  let currentBinding: unknown = hostBinding;
  const route = companyHostRoute({
    companyS2RuntimeEnabled: () => true,
    enrollments: async () => [{
      computer: hostBinding.computer, incarnation: hostBinding.incarnation, digest: HOST_DIGEST, owners: [hostBinding.owner],
    }],
    rpc: async (name, args) => {
      if (name === "company_host_binding") return currentBinding;
      assert.equal(name, "company_s2_health_report");
      seen.push(args);
      return healthReceipt;
    },
    verifyEvidence: async () => ({}),
  }, "health");

  const payload = {
    schemaVersion: 1,
    healthy: true,
    pluginRevision: "2026.12.15-u1",
    imageLabel: true,
    joinedRooms: [DEFAULT_ROOM],
    pendingInvites: [],
    containerStartedAt: "2026-12-15T04:00:00.000Z",
  };
  const res = await route(makeRequest("health", payload));
  assert.equal(res.status, 200);
  assert.deepEqual((await res.json()).health, healthReceipt);
  assert.deepEqual(seen[0], { p_credential: "runtime-secret", p_report: payload });

  // Member pair audience also accepted; SQL's breach signal is relayed as recorded.
  currentBinding = MEMBER_BINDING;
  healthReceipt = { schemaVersion: 1, recorded: true, restartPending: true, outsidePartition: true };
  const pairRes = await route(makeRequest("health", {
    ...payload,
    healthy: false,
    imageLabel: false,
    joinedRooms: [PAIR_ROOM, DEFAULT_ROOM],
    pendingInvites: ["!extra:example.invalid"],
    containerStartedAt: "2026-12-15T04:00:00Z",
  }));
  assert.equal(pairRes.status, 200);
  assert.deepEqual((await pairRes.json()).health, healthReceipt);

  // Anything but exactly 0655's seven keys -> 400 before SQL.
  const before = seen.length;
  const { schemaVersion: _sv, ...withoutVersion } = payload;
  for (const bad of [
    withoutVersion,
    { ...payload, schemaVersion: 2 },
    { ...payload, healthy: "yes" },
    { ...payload, imageLabel: undefined },
    { ...payload, turnLabel: true },
    { ...payload, extra: 1 },
    { ...payload, joinedRooms: [DEFAULT_ROOM, DEFAULT_ROOM] },
    { ...payload, containerStartedAt: "2026-12-15T04:00:00+07:00" },
    { ...payload, pluginRevision: "" },
  ]) {
    assert.equal((await route(makeRequest("health", bad))).status, 400, JSON.stringify(bad));
  }
  assert.equal(seen.length, before);

  // A receipt that is not exactly 0655's -> 503.
  for (const receipt of [
    { state: "ready" },
    { schemaVersion: 1, recorded: false, restartPending: false, outsidePartition: false },
    { schemaVersion: 1, recorded: true, restartPending: false },
    { schemaVersion: 1, recorded: true, restartPending: false, outsidePartition: false, extra: true },
  ]) {
    healthReceipt = receipt;
    assert.equal((await route(makeRequest("health", payload))).status, 503, JSON.stringify(receipt));
  }

  // Specialist audience refused 403.
  const { memberPrincipal: _mp, membershipIncarnation: _mi, membershipEpoch: _me, ...base } = hostBinding;
  currentBinding = {
    ...base, audience: { kind: "company_agent", id: base.agent }, companyRole: "company-agent",
    hireId: otherId, offerId: "researcher", offerVersion: "1", definitionRevision: "pinned", channelId: otherId, admissionRevision: 1,
  };
  healthReceipt = { schemaVersion: 1, recorded: true, restartPending: false, outsidePartition: false };
  assert.equal((await route(makeRequest("health", payload))).status, 403);
});

test("reserve sends exactly 0655's p_source keys for both audiences", async () => {
  const company = channelHarness();
  const companyRes = await company.route(makeRequest("turn", {
    room: DEFAULT_ROOM, event: EVENT_ID, phase: "reserve", request: { capabilityDigest: CAP_DIGEST },
  }));
  assert.equal(companyRes.status, 200);
  const companyCall = company.sqlCalls.find(c => c.name === "company_turn")!;
  assert.deepEqual(companyCall.args, {
    p_credential: "runtime-secret",
    p_room: DEFAULT_ROOM,
    p_event: EVENT_ID,
    p_source: {
      channelId: CHANNEL_ID,
      memberPrincipal: MEMBER_ID,
      admissionGeneration: 2,
      channelGeneration: 4,
      threadRootEventId: THREAD_ROOT,
      readersProved: true,
      originServerTs: 1_700_000_000_000 - 10_000,
    },
    p_phase: "reserve",
    p_request: { capabilityDigest: CAP_DIGEST },
  });

  const pair = pairHarness();
  const pairRes = await pair.route(makeRequest("turn", {
    room: PAIR_ROOM, event: EVENT_ID, phase: "reserve", request: { capabilityDigest: CAP_DIGEST },
  }));
  assert.equal(pairRes.status, 200);
  assert.deepEqual(pair.sqlCalls.find(c => c.name === "company_turn")!.args.p_source, {
    memberPrincipal: MEMBER_ID,
    readersProved: true,
    originServerTs: 1_700_000_000_000 - 5_000,
  });

  // A passing check carries the same proof keys; settle carries SQL null.
  const check = channelHarness();
  await check.route(makeRequest("turn", { room: DEFAULT_ROOM, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 0, chunkCount: 1, payloadDigest: REPLY_DIGEST_0 } }));
  assert.deepEqual(Object.keys(check.sqlCalls.find(c => c.name === "company_turn")!.args.p_source as object).sort(),
    ["admissionGeneration", "channelGeneration", "channelId", "memberPrincipal", "originServerTs", "readersProved",
      "threadRootEventId"]);
  const settle = pairHarness();
  await settle.route(makeRequest("turn", { room: PAIR_ROOM, event: EVENT_ID, phase: "settle",
    request: { capabilityDigest: CAP_DIGEST, answered: false } }));
  assert.equal(settle.sqlCalls.find(c => c.name === "company_turn")!.args.p_source, null);

  // Malformed reader sets from SQL are unavailable, never a pass.
  for (const authorized of [
    { schemaVersion: 1, audience: "company", room: DEFAULT_ROOM, channelId: CHANNEL_ID, agentUserId: AGENT_MXID,
      historyVisibility: "shared", memberUserIds: [MEMBER_MXID], serviceUserIds: [] },
    { schemaVersion: 2, audience: "company", room: DEFAULT_ROOM, channelId: CHANNEL_ID, agentUserId: AGENT_MXID,
      historyVisibility: "shared", managerUserId: MANAGER_MXID, memberUserIds: [MEMBER_MXID], serviceUserIds: [] },
  ]) {
    const h = channelHarness({ authorized });
    const r = await h.route(makeRequest("turn", { room: DEFAULT_ROOM, event: EVENT_ID, phase: "reserve",
      request: { capabilityDigest: CAP_DIGEST } }));
    assert.notEqual(r.status, 200);
    assert.equal(h.sqlCalls.some(c => c.name === "company_turn"), false);
  }
});

// ── 7. Multi-Room Shared Bot (0672 S1): Room-Scoped DM Proof, Manifest & Complete Health ──

const ROOM_KEY_A = "77000000-0000-4000-8000-000000000101";
const STORAGE_ID_A = "77000000-0000-4000-8000-000000000102";
const DM_ROOM_A = "!shared-bot-dm-a:example.invalid";

function sharedBotDmHarness(options: {
  roomState?: unknown | null;
  roomEvent?: unknown | null;
  runtimeGeneration?: number;
  turnReceipt?: unknown;
  readersDenied?: boolean;
} = {}) {
  const nowMs = 1_700_000_000_000;
  const sqlCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const route = companyHostRoute({
    companyS2RuntimeEnabled: () => true,
    now: () => nowMs,
    enrollments: async () => [{
      computer: hostBinding.computer, incarnation: hostBinding.incarnation, digest: HOST_DIGEST, owners: [hostBinding.owner],
    }],
    rpc: async (name, args) => {
      sqlCalls.push({ name, args });
      // Process binding is the SHARED company bot (`audience: 'company'`, `memberPrincipal: owner`, `membershipIncarnation: null`)!
      if (name === "company_host_binding") return hostBinding;
      if (name === "company_turn_readers") {
        assert.deepEqual(args, { p_credential: "runtime-secret", p_room: DM_ROOM_A });
        if (options.readersDenied) throw new MatrixAuthorityError(403);
        return {
          schemaVersion: 2,
          audience: "member",
          room: DM_ROOM_A,
          roomKey: ROOM_KEY_A,
          roomRevision: 3,
          runtimeGeneration: options.runtimeGeneration ?? hostBinding.generation,
          contextEpoch: 2,
          agentUserId: AGENT_MXID,
          memberPrincipal: MEMBER_ID,
          managerUserId: MANAGER_MXID,
          memberUserId: MEMBER_MXID,
          membershipEpoch: 5,
          historyVisibility: "joined",
          joinRule: "invite",
          roomType: "io.atum.assistant",
          pairState: {
            v: 1,
            classification: "company_private_cos",
            companyId: hostBinding.companyId,
            membershipIncarnation: INCARNATION_ID,
            executorId: EXECUTOR_ID,
            attemptId: ATTEMPT_ID,
          },
        };
      }
      if (name === "company_turn") {
        if (options.turnReceipt !== undefined) return options.turnReceipt;
        if (args.p_phase === "reserve") return { state: "reserved" };
        if (args.p_phase === "check") {
          const src = args.p_source as { readersProved?: boolean };
          return src.readersProved ? { state: "checked" } : { state: "closed" };
        }
        return { state: "settled", publication: "reply" };
      }
      throw new Error(`unexpected rpc ${name}`);
    },
    verifyEvidence: async () => ({}),
    verifySource: async () => assert.fail("DM room must not invoke channel verifySource"),
    roomState: async () => options.roomState === undefined ? pairRoomState() : options.roomState,
    roomEvent: async () => options.roomEvent === undefined
      ? {
          state: pairRoomState().state,
          event: {
            room_id: DM_ROOM_A,
            event_id: EVENT_ID,
            sender: MEMBER_MXID,
            type: "m.room.message",
            origin_server_ts: nowMs - 4_000,
            content: { msgtype: "m.text", body: "Hello from DM without mention or thread" },
          },
        }
      : options.roomEvent,
  }, "turn");
  return { route, sqlCalls };
}

test("shared company bot resolves DM room scope via company_turn_readers v2 without branching on process audience", async () => {
  const reserveReq = { room: DM_ROOM_A, event: EVENT_ID, phase: "reserve", request: { capabilityDigest: CAP_DIGEST } };
  const ok = sharedBotDmHarness();
  const res = await ok.route(makeRequest("turn", reserveReq));
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.deepEqual(body.receipt, { state: "reserved" });
  assert.equal(body.source.memberPrincipal, MEMBER_ID);
  assert.notEqual(body.source.memberPrincipal, hostBinding.memberPrincipal);
  const turnCall = ok.sqlCalls.find(c => c.name === "company_turn")!;
  assert.deepEqual(turnCall.args.p_source, {
    memberPrincipal: MEMBER_ID,
    readersProved: true,
    originServerTs: 1_700_000_000_000 - 4_000,
    membershipEpoch: 5,
    roomKey: ROOM_KEY_A,
    roomRevision: 3,
    contextEpoch: 2,
  });

  // Member receipt illegally returning a thread key fails closed 503 even on a company process!
  const badThread = sharedBotDmHarness({ turnReceipt: { state: "reserved", thread: THREAD_ROOT } });
  assert.equal((await badThread.route(makeRequest("turn", reserveReq))).status, 503);

  // Runtime generation mismatch in readers v2 refuses 403 before SQL!
  const staleGen = sharedBotDmHarness({ runtimeGeneration: hostBinding.generation + 1 });
  assert.equal((await staleGen.route(makeRequest("turn", reserveReq))).status, 403);
  assert.equal(staleGen.sqlCalls.some(c => c.name === "company_turn"), false);

  for (const type of ["m.room.power_levels", "m.room.create", "m.room.member"]) {
    const state = pairRoomState().state.filter(event => event.type !== type
      || (type === "m.room.member" && event.state_key !== MANAGER_MXID));
    const missing = sharedBotDmHarness({ roomState: { state } });
    assert.equal((await missing.route(makeRequest("turn", reserveReq))).status, 403);
    assert.equal(missing.sqlCalls.some(call => call.name === "company_turn"), false);
  }

  // Cross-room relation in DM event is rejected 403 before SQL!
  const crossRoom = sharedBotDmHarness({
    roomEvent: {
      state: pairRoomState().state,
      event: {
        room_id: DM_ROOM_A,
        event_id: EVENT_ID,
        sender: MEMBER_MXID,
        type: "m.room.message",
        origin_server_ts: 1_700_000_000_000 - 2_000,
        content: {
          msgtype: "m.text",
          body: "Cross-room probe",
          "m.relates_to": { room_id: DEFAULT_ROOM, event_id: "$foreign" },
        },
      },
    },
  });
  assert.equal((await crossRoom.route(makeRequest("turn", reserveReq))).status, 403);
  assert.equal(crossRoom.sqlCalls.some(c => c.name === "company_turn"), false);

  // Check phase on shared-bot DM validates checked without thread and cancels cleanly on proof loss.
  const checkReq = {
    room: DM_ROOM_A, event: EVENT_ID, phase: "check",
    request: { capabilityDigest: CAP_DIGEST, kind: "reply", chunkIndex: 0, chunkCount: 1, payloadDigest: REPLY_DIGEST_0 },
  };
  const checkOk = sharedBotDmHarness();
  const checkRes = await checkOk.route(makeRequest("turn", checkReq));
  assert.equal(checkRes.status, 200);
  assert.deepEqual((await checkRes.json()).receipt, { state: "checked" });

  const checkLost = sharedBotDmHarness({ readersDenied: true });
  const checkLostRes = await checkLost.route(makeRequest("turn", checkReq));
  assert.equal(checkLostRes.status, 200);
  assert.deepEqual((await checkLostRes.json()).receipt, { state: "closed" });
  assert.deepEqual(checkLost.sqlCalls.find(c => c.name === "company_turn")!.args.p_source, { readersProved: false });
});

test("rooms manifest route exposes versioned monotonic manifest and fails closed on mismatch or flag off", async () => {
  const manifest = {
    schemaVersion: 1,
    companyId: hostBinding.companyId,
    agentPrincipal: hostBinding.agent,
    agentUserId: AGENT_MXID,
    generation: hostBinding.generation,
    contextEpoch: 0,
    manifestRevision: 4,
    defaultChannelRoom: DEFAULT_ROOM,
    rooms: [
      {
        roomKey: CHANNEL_ID, roomId: DEFAULT_ROOM, kind: "channel", phase: "open", joinOnly: false,
        channelId: CHANNEL_ID, memberPrincipal: null, membershipIncarnation: null, admissionEpoch: null,
        scopeEpoch: 1, contextEpoch: 1, storageId: STORAGE_ID_A, storeGeneration: 1, roomRevision: 1,
      },
      {
        roomKey: ROOM_KEY_A, roomId: DM_ROOM_A, kind: "dm", phase: "pending", joinOnly: true,
        channelId: null, memberPrincipal: MEMBER_ID, membershipIncarnation: INCARNATION_ID, admissionEpoch: 5,
        scopeEpoch: 1, contextEpoch: 2, storageId: ATTEMPT_ID, storeGeneration: 1, roomRevision: 3,
      },
    ],
  };
  let returned: unknown = manifest;
  let bindingValue: unknown = hostBinding;
  const route = companyHostRoute({
    companyS2RuntimeEnabled: () => true,
    enrollments: async () => [{
      computer: hostBinding.computer, incarnation: hostBinding.incarnation, digest: HOST_DIGEST, owners: [hostBinding.owner],
    }],
    rpc: async (name) => {
      if (name === "company_host_binding") return bindingValue;
      assert.equal(name, "company_agent_room_manifest");
      return returned;
    },
    verifyEvidence: async () => ({}),
  }, "rooms");

  const ok = await route(makeRequest("rooms", {}));
  assert.equal(ok.status, 200);
  assert.deepEqual((await ok.json()).manifest, manifest);
  assert.equal((await route(makeRequest("rooms", { extra: true }))).status, 400);

  // Generation drift fails closed 503.
  returned = { ...manifest, rooms: manifest.rooms.slice(1) };
  assert.equal((await route(makeRequest("rooms", {}))).status, 503);
  returned = { ...manifest, generation: hostBinding.generation + 1 };
  assert.equal((await route(makeRequest("rooms", {}))).status, 503);

  // Member-only legacy pair process cannot fetch shared-bot room manifest (403).
  returned = manifest;
  bindingValue = MEMBER_BINDING;
  assert.equal((await route(makeRequest("rooms", {}))).status, 403);

  // Flag OFF returns 503 before SQL.
  const offRoute = companyHostRoute({
    companyS2RuntimeEnabled: () => false,
    enrollments: async () => [],
    rpc: async () => assert.fail("unexpected SQL"),
    verifyEvidence: async () => ({}),
  }, "rooms");
  assert.equal((await offRoute(makeRequest("rooms", {}))).status, 503);
});

test("health v2 complete report accepts >256 rooms and refuses truncated complete=false reports", async () => {
  const seen: Array<Record<string, unknown>> = [];
  const route = companyHostRoute({
    companyS2RuntimeEnabled: () => true,
    enrollments: async () => [{
      computer: hostBinding.computer, incarnation: hostBinding.incarnation, digest: HOST_DIGEST, owners: [hostBinding.owner],
    }],
    rpc: async (name, args) => {
      if (name === "company_host_binding") return hostBinding;
      seen.push(args);
      return { schemaVersion: 1, recorded: true, restartPending: false, outsidePartition: false };
    },
    verifyEvidence: async () => ({}),
  }, "health");

  const rooms300 = Array.from({ length: 300 }, (_, i) => `!room-${i}:example.invalid`);
  const okV2 = await route(makeRequest("health", {
    schemaVersion: 2,
    complete: true,
    healthy: true,
    pluginRevision: "2026.12.22-s1",
    imageLabel: true,
    joinedRooms: rooms300,
    pendingInvites: [],
    containerStartedAt: "2026-12-22T00:00:00Z",
  }));
  assert.equal(okV2.status, 200);
  assert.equal(seen.length, 1);

  // Truncated complete=false or v1 >256 rooms refused 400 before SQL.
  assert.equal((await route(makeRequest("health", {
    schemaVersion: 2,
    complete: false,
    healthy: true,
    pluginRevision: "2026.12.22-s1",
    imageLabel: true,
    joinedRooms: [DEFAULT_ROOM],
    pendingInvites: [],
    containerStartedAt: "2026-12-22T00:00:00Z",
  }))).status, 400);
  assert.equal((await route(makeRequest("health", {
    schemaVersion: 1,
    healthy: true,
    pluginRevision: "2026.12.22-s1",
    imageLabel: true,
    joinedRooms: rooms300,
    pendingInvites: [],
    containerStartedAt: "2026-12-22T00:00:00Z",
  }))).status, 400);
  assert.equal(seen.length, 1);
});

test("S1-B manifest rejects duplicate member/admissionEpoch and enforces monotonic updates", () => {
  const baseManifest = {
    schemaVersion: 1,
    companyId: hostBinding.companyId,
    agentPrincipal: hostBinding.agent,
    agentUserId: AGENT_MXID,
    generation: hostBinding.generation,
    contextEpoch: 1,
    manifestRevision: 5,
    defaultChannelRoom: DEFAULT_ROOM,
    rooms: [
      {
        roomKey: CHANNEL_ID, roomId: DEFAULT_ROOM, kind: "channel", phase: "open", joinOnly: false,
        channelId: CHANNEL_ID, memberPrincipal: null, membershipIncarnation: null, admissionEpoch: null,
        scopeEpoch: 1, contextEpoch: 1, storageId: STORAGE_ID_A, storeGeneration: 1, roomRevision: 1,
      },
      {
        roomKey: ROOM_KEY_A, roomId: DM_ROOM_A, kind: "dm", phase: "open", joinOnly: false,
        channelId: null, memberPrincipal: MEMBER_ID, membershipIncarnation: INCARNATION_ID, admissionEpoch: 5,
        scopeEpoch: 1, contextEpoch: 2, storageId: ATTEMPT_ID, storeGeneration: 1, roomRevision: 3,
      },
    ],
  };
  const parsed = parseCompanyAgentRoomManifest(baseManifest);
  assert.ok(parsed);

  // Two DM rooms for the same (memberPrincipal, admissionEpoch) must fail closed.
  const dupMemberEpoch = parseCompanyAgentRoomManifest({
    ...baseManifest,
    rooms: [
      ...baseManifest.rooms,
      {
        roomKey: "77000000-0000-4000-8000-000000000201",
        roomId: "!shared-bot-dm-dup:example.invalid",
        kind: "dm", phase: "pending", joinOnly: true,
        channelId: null, memberPrincipal: MEMBER_ID,
        membershipIncarnation: "77000000-0000-4000-8000-000000000202",
        admissionEpoch: 5, scopeEpoch: 1, contextEpoch: 1,
        storageId: "77000000-0000-4000-8000-000000000203", storeGeneration: 1, roomRevision: 1,
      },
    ],
  });
  assert.equal(dupMemberEpoch, null);

  // Monotonic updates succeed; regressing revision/contextEpoch or defaultChannelRoom drift fails.
  const next = parseCompanyAgentRoomManifest({ ...baseManifest, manifestRevision: 6, contextEpoch: 2 })!;
  assert.equal(isMonotonicRoomManifestUpdate(parsed, next), true);
  assert.equal(isMonotonicRoomManifestUpdate(parsed, { ...parsed, contextEpoch: 2 }), false);
  assert.equal(isMonotonicRoomManifestUpdate(parsed, {
    ...next, rooms: next.rooms.map(row => ({ ...row, contextEpoch: 1 })),
  }), false);
  assert.equal(isMonotonicRoomManifestUpdate(next, parsed), false);
  const drifted = parseCompanyAgentRoomManifest({
    ...baseManifest,
    manifestRevision: 6,
    defaultChannelRoom: "!drifted:example.invalid",
    rooms: [
      { ...baseManifest.rooms[0], roomId: "!drifted:example.invalid" },
      baseManifest.rooms[1],
    ],
  })!;
  assert.equal(isMonotonicRoomManifestUpdate(parsed, drifted), false);
});
