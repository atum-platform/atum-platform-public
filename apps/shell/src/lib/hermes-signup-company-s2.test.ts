import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import test from "node:test";
import {
  COMPANY_BOT_RECONCILE_CALLER_HEADER,
  COMPANY_BOT_RECONCILE_CALLER_S2,
  companyBotReconcileController,
} from "./company-bot-profile.ts";
import { bridgeHeader, bridgeVersion } from "./connection-device-flow.ts";
import {
  hermesMatrixToken,
  revokeCompanyMatrixSessions,
  revokeMasSessionIdempotent,
} from "./hermes-signup.ts";
import { hostGoogle } from "./host-google.ts";
import { hostMatrixToken } from "./host-matrix-token.ts";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "./matrix-authority.ts";

const OWNER = "0a000000-0000-4000-8000-00000000c001";
const AGENT_COS = "0a000000-0000-4000-8000-00000000a001";
const AGENT_PAIR = "0a000000-0000-4000-8000-00000000a002";
const COMPUTER = "0a000000-0000-4000-8000-00000000d001";
const INCARNATION = "0a000000-0000-4000-8000-00000000e001";
const MEMBERSHIP_INC = "0a000000-0000-4000-8000-00000000e002";
const DEVICE_COS = `ATUM_HERMES_${AGENT_COS.replaceAll("-", "")}`;
const DEVICE_PAIR = `ATUM_HERMES_${AGENT_PAIR.replaceAll("-", "")}`;

const ATUM_REVIEW_TEAM = "c1c00001-0000-4000-8000-000000000001";
const SKINEXA = "d6e07954-be2e-42d0-bcda-7b9efe7e02ce";
const CONTROLLER_ID = "11111111-1111-4111-8111-111111111111";

const COS_PROJECTION = {
  companyRole: "company-cos" as const,
  owner: OWNER,
  agent: AGENT_COS,
  masUser: "01M640R9GFQTY9FX7ADMZSX5TY",
  deviceId: DEVICE_COS,
  generation: 4,
  computer: COMPUTER,
  incarnation: INCARNATION,
};

const PAIR_PROJECTION = {
  companyRole: "member-pair" as const,
  owner: OWNER,
  agent: AGENT_PAIR,
  masUser: "01M6SPW5DPRWRZTAYCA29GBFMH",
  deviceId: DEVICE_PAIR,
  generation: 4,
  computer: COMPUTER,
  incarnation: INCARNATION,
  membershipIncarnation: MEMBERSHIP_INC,
};

// ── 1. Matrix Session Rotation & Ledger (§4.4 / U1-6) ──────────────────────────────────────

test("company-cos and member-pair Matrix token pull is refused when flag is off with zero MAS or ledger calls", async () => {
  for (const proj of [COS_PROJECTION, PAIR_PROJECTION]) {
    let masCalls = 0;
    let ledgerCalls = 0;
    const rpc: Rpc = async name => {
      if (name === "agent_runtime_matrix_session") return proj;
      ledgerCalls++;
      throw new Error(`unexpected ${name}`);
    };
    const mas = {
      personalSessions: async () => { masCalls++; return []; },
      session: async () => { masCalls++; return {}; },
    } as unknown as MasAuthority;

    await assert.rejects(
      hermesMatrixToken(rpc, {}, mas)("cred-1"),
      (err: unknown) => err instanceof MatrixAuthorityError && err.status === 403,
    );
    await assert.rejects(
      hermesMatrixToken(rpc, { ATUM_COMPANY_S2_RUNTIME_ENABLED: "false" }, mas)("cred-1"),
      (err: unknown) => err instanceof MatrixAuthorityError && err.status === 403,
    );
    assert.equal(masCalls, 0);
    assert.equal(ledgerCalls, 0);
  }
});

const OPERATION = "0a000000-0000-4000-8000-00000000f001";

/** The exact 0655 §3.4 session ledger, recording every call. */
function ledgerRpc(
  proj: Record<string, unknown>,
  options: {
    revoke?: string[];
    trace?: string[];
    begin?: unknown;
    revoked?: unknown;
    record?: (args: Record<string, unknown>) => unknown;
    session?: (read: number) => unknown;
  } = {},
): Rpc {
  let reads = 0;
  return async (name, args) => {
    options.trace?.push(`rpc:${name}`);
    if (name === "agent_runtime_matrix_session") {
      reads++;
      return options.session ? options.session(reads) : proj;
    }
    if (name === "company_s2_session_begin") {
      assert.deepEqual(args, { p_credential: args.p_credential });
      return options.begin ?? { schemaVersion: 1, operation: OPERATION, session: proj, revoke: options.revoke ?? [] };
    }
    if (name === "company_s2_session_revoked") {
      assert.equal(args.p_agent, proj.agent);
      return options.revoked ?? { schemaVersion: 1, revoked: true };
    }
    if (name === "company_s2_session_record") {
      assert.deepEqual(Object.keys(args).sort(), ["p_credential", "p_expires_at", "p_operation", "p_session_id"]);
      assert.equal(args.p_operation, OPERATION);
      return options.record ? options.record(args) : { schemaVersion: 1, recorded: true, session: proj };
    }
    throw new Error(`unexpected rpc ${name}`);
  };
}

test("company-cos and member-pair follow 0655's revoke-then-create ledger: begin, MAS revoke + read-back, revoked, create, record", async () => {
  for (const proj of [COS_PROJECTION, PAIR_PROJECTION]) {
    const trace: string[] = [];
    const activeSessions = new Map<string, { id: string; humanName: string; scope: string }>([
      ["OLDSESS1", { id: "OLDSESS1", humanName: "old", scope: `urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:${proj.deviceId}` }],
      ["OTHERDEV", { id: "OTHERDEV", humanName: "other", scope: "urn:matrix:org.matrix.msc2967.client:device:ATUM_HERMES_ffffffffffffffffffffffffffffffff" }],
    ]);
    const ledgerRecords: Array<Record<string, unknown>> = [];
    const revokedAcks: string[] = [];
    const base = ledgerRpc(proj, {
      revoke: ["OLDSESS1"],
      trace,
      record: args => { ledgerRecords.push(args); return { schemaVersion: 1, recorded: true, session: proj }; },
    });
    const rpc: Rpc = async (name, args) => {
      if (name === "company_s2_session_revoked") revokedAcks.push(String(args.p_session_id));
      return base(name, args);
    };

    const mas = {
      personalSessions: async ({ masUser, deviceId }: { masUser: string; deviceId: string }) => {
        trace.push("mas:list");
        assert.equal(masUser, proj.masUser);
        assert.equal(deviceId, proj.deviceId);
        return [...activeSessions.values()];
      },
      session: async (action: string, input: any) => {
        trace.push(`mas:${action}:${input.sessionId ?? input.deviceId}`);
        if (action === "revoke") {
          activeSessions.delete(input.sessionId);
          return null;
        }
        assert.equal(action, "create");
        assert.equal(input.kind, "hermes");
        assert.equal(input.masUser, proj.masUser);
        assert.equal(input.deviceId, proj.deviceId);
        assert.equal(input.executorId, proj.agent);
        const newId = "FRESH24HSESSION";
        activeSessions.set(newId, {
          id: newId,
          humanName: `Atum Matrix executor ${proj.agent}`,
          scope: `urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:${proj.deviceId}`,
        });
        return {
          data: {
            id: newId,
            attributes: {
              access_token: "synthetic-company-token",
              expires_at: new Date(Date.now() + 86_400_000).toISOString(),
            },
          },
        };
      },
    } as unknown as MasAuthority;

    const result = await hermesMatrixToken(rpc, { ATUM_COMPANY_S2_RUNTIME_ENABLED: "true" }, mas)("cred-ok");
    assert.equal(result.accessToken, "synthetic-company-token");
    assert.deepEqual(trace, [
      "rpc:agent_runtime_matrix_session",
      "rpc:company_s2_session_begin",
      "mas:list",
      "mas:revoke:OLDSESS1",
      "mas:list",
      "rpc:company_s2_session_revoked",
      `mas:create:${proj.deviceId}`,
      "rpc:agent_runtime_matrix_session",
      "rpc:company_s2_session_record",
      "mas:list",
    ]);
    // Other device session untouched; only one live session on this device.
    assert.equal(activeSessions.has("OTHERDEV"), true);
    assert.equal(activeSessions.has("OLDSESS1"), false);
    assert.equal(activeSessions.has("FRESH24HSESSION"), true);
    assert.deepEqual(revokedAcks, ["OLDSESS1"]);
    assert.equal(ledgerRecords.length, 1);
    assert.equal(ledgerRecords[0]!.p_session_id, "FRESH24HSESSION");
    assert.equal(ledgerRecords[0]!.p_credential, "cred-ok");
  }
});

test("hyphenated deviceId, bad begin, failed ack, failed ledger record, post-IO drift and incomplete revoke all fail closed with no leaked session", async () => {
  const env = { ATUM_COMPANY_S2_RUNTIME_ENABLED: "true" };

  // 1. Hyphenated deviceId rejected before the ledger or MAS.
  let masCalls = 0;
  const countingMas = {
    personalSessions: async () => { masCalls++; return []; },
    session: async () => { masCalls++; return {}; },
  } as unknown as MasAuthority;
  await assert.rejects(
    hermesMatrixToken(async () => ({ ...COS_PROJECTION, deviceId: `ATUM_HERMES_${AGENT_COS}` }), env, countingMas)("cred-1"),
    (err: unknown) => err instanceof MatrixAuthorityError && err.status === 403,
  );
  assert.equal(masCalls, 0);

  // 2. A malformed begin, or one naming another projection, refuses before any MAS call.
  for (const begin of [
    {},
    { schemaVersion: 1, operation: OPERATION, session: COS_PROJECTION },
    { schemaVersion: 1, operation: "not-a-uuid", session: COS_PROJECTION, revoke: [] },
    { schemaVersion: 1, operation: OPERATION, session: COS_PROJECTION, revoke: ["has_underscore"] },
    { schemaVersion: 1, operation: OPERATION, session: { ...COS_PROJECTION, generation: 5 }, revoke: [] },
  ]) {
    await assert.rejects(
      hermesMatrixToken(ledgerRpc(COS_PROJECTION, { begin }), env, countingMas)("cred-begin"),
      (err: unknown) => err instanceof MatrixAuthorityError && err.status === 403,
    );
  }
  assert.equal(masCalls, 0);

  // 3. A refused revocation acknowledgement creates nothing.
  let created = 0;
  const emptyMas = {
    personalSessions: async () => [],
    session: async (action: string) => { if (action === "create") created++; return null; },
  } as unknown as MasAuthority;
  await assert.rejects(
    hermesMatrixToken(ledgerRpc(COS_PROJECTION, { revoke: ["OLDSESS1"], revoked: { schemaVersion: 1 } }), env, emptyMas)("cred-ack"),
    /runtime_session_ledger_failed/,
  );
  assert.equal(created, 0);
  // A ledger session MAS still reports active is never acknowledged.
  const acks: string[] = [];
  const stillActive = { ...emptyMas, personalSessionStatus: async () => "active" } as unknown as MasAuthority;
  const ackRpc = ledgerRpc(COS_PROJECTION, { revoke: ["OLDSESS1"] });
  await assert.rejects(
    hermesMatrixToken(async (name, args) => {
      if (name === "company_s2_session_revoked") acks.push(String(args.p_session_id));
      return ackRpc(name, args);
    }, env, stillActive)("cred-status"),
    /runtime_session_revoke_incomplete/,
  );
  assert.deepEqual(acks, []);
  assert.equal(created, 0);

  // 4. Post-I/O authority drift revokes the newly created session and never writes the ledger.
  const revoked: string[] = [];
  const masDrift = {
    personalSessions: async () => [],
    session: async (action: string, input: any) => {
      if (action === "revoke") { revoked.push(input.sessionId); return null; }
      return { data: { id: "ORPHAN1", attributes: { access_token: "tok", expires_at: new Date(Date.now() + 86_400_000).toISOString() } } };
    },
  } as unknown as MasAuthority;
  let ledgerWrites = 0;
  await assert.rejects(
    hermesMatrixToken(ledgerRpc(COS_PROJECTION, {
      session: read => read === 1 ? COS_PROJECTION : { ...COS_PROJECTION, generation: 5 },
      record: () => { ledgerWrites++; return { schemaVersion: 1, recorded: true, session: COS_PROJECTION }; },
    }), env, masDrift)("cred-drift"),
    (err: unknown) => err instanceof MatrixAuthorityError && err.status === 403,
  );
  assert.deepEqual(revoked, ["ORPHAN1"]);
  assert.equal(ledgerWrites, 0);

  // 5. session_record failing (SQL refuses while an earlier session is not revoked) revokes before throwing.
  revoked.length = 0;
  await assert.rejects(
    hermesMatrixToken(ledgerRpc(COS_PROJECTION, { record: () => { throw new MatrixAuthorityError(403); } }), env, masDrift)("cred-ledger-fail"),
    (err: unknown) => err instanceof MatrixAuthorityError && err.status === 403,
  );
  assert.deepEqual(revoked, ["ORPHAN1"]);

  for (const receipt of [
    {}, [], { schemaVersion: 1, recorded: false, session: COS_PROJECTION },
    { schemaVersion: 1, recorded: true }, { schemaVersion: 1, recorded: true, session: { ...COS_PROJECTION, generation: 5 } },
    { schemaVersion: 1, recorded: true, session: COS_PROJECTION, sessionId: "OTHER" },
  ]) {
    revoked.length = 0;
    await assert.rejects(
      hermesMatrixToken(ledgerRpc(COS_PROJECTION, { record: () => receipt }), env, masDrift)("cred-ledger-negative"),
      /runtime_session_ledger_failed/,
    );
    assert.deepEqual(revoked, ["ORPHAN1"]);
  }

  // 6. Incomplete prior revocation on read-back refuses before creating a second session or acknowledging.
  let createdCount = 0;
  const stickyAcks: string[] = [];
  const stickyMas = {
    personalSessions: async () => [{ id: "STICKY", humanName: "old", scope: `urn:matrix:org.matrix.msc2967.client:device:${DEVICE_COS}` }],
    session: async (action: string) => {
      if (action === "create") createdCount++;
      return null;
    },
  } as unknown as MasAuthority;
  const stickyRpc = ledgerRpc(COS_PROJECTION, { revoke: ["STICKY"] });
  await assert.rejects(
    hermesMatrixToken(async (name, args) => {
      if (name === "company_s2_session_revoked") stickyAcks.push(String(args.p_session_id));
      return stickyRpc(name, args);
    }, env, stickyMas)("cred-sticky"),
    /runtime_session_revoke_incomplete/,
  );
  assert.equal(createdCount, 0);
  assert.deepEqual(stickyAcks, []);
});

test("rotation confirms an empty device before creation and refuses overlapping sessions", async () => {
  const trace: string[] = [];
  const mas = {
    personalSessions: async () => {
      trace.push("list");
      return trace.includes("create") ? ["CURRENT", "CONCURRENT"].map(id => ({
        id, humanName: id, scope: `urn:matrix:org.matrix.msc2967.client:device:${DEVICE_COS}`,
      })) : [];
    },
    session: async (action: string, input: { sessionId?: string }) => {
      if (action === "revoke") { trace.push("revoke:" + input.sessionId); return null; }
      trace.push("create");
      return { data: { id: "CURRENT", attributes: {
        access_token: "synthetic", expires_at: new Date(Date.now() + 86_400_000).toISOString(),
      } } };
    },
  } as unknown as MasAuthority;
  await assert.rejects(hermesMatrixToken(
    ledgerRpc(COS_PROJECTION),
    { ATUM_COMPANY_S2_RUNTIME_ENABLED: "true" }, mas,
  )("cred"), /runtime_session_rotation_conflict/);
  assert.deepEqual(trace, ["list", "list", "create", "list", "revoke:CURRENT"]);
});

test("MAS revocation is idempotent (already-revoked session reads back revoked) and revokeCompanyMatrixSessions confirms empty", async () => {
  const statusMap = new Map<string, "active" | "revoked">([
    ["SESS_ALREADY_REVOKED", "revoked"],
    ["SESS_LIVE", "active"],
  ]);
  const mas = {
    personalSessions: async () =>
      statusMap.get("SESS_LIVE") === "active"
        ? [{ id: "SESS_LIVE", humanName: "live", scope: `urn:matrix:org.matrix.msc2967.client:device:${DEVICE_COS}` }]
        : [],
    session: async (action: string, input: { sessionId: string }) => {
      assert.equal(action, "revoke");
      if (statusMap.get(input.sessionId) === "revoked") {
        throw new MatrixAuthorityError(409);
      }
      statusMap.set(input.sessionId, "revoked");
      return null;
    },
    personalSessionStatus: async (sessionId: string) => statusMap.get(sessionId) ?? "active",
  } as unknown as MasAuthority;

  await revokeMasSessionIdempotent(mas, "SESS_ALREADY_REVOKED");
  const res = await revokeCompanyMatrixSessions(mas, {
    masUser: COS_PROJECTION.masUser,
    deviceId: DEVICE_COS,
    sessionIds: ["SESS_ALREADY_REVOKED"],
  });
  assert.deepEqual(res.revokedSessionIds.sort(), ["SESS_ALREADY_REVOKED", "SESS_LIVE"]);
  assert.equal(statusMap.get("SESS_LIVE"), "revoked");
});

// ── 2. Dedicated hostMatrixToken admission vs owner-only Google broker (§4.4) ──────────────

test("hostMatrixToken admits company/member only when flag is ON and running/active, while hostGoogle remains owner-only", async () => {
  const hostSecret = "synthetic-host-secret";
  const digest = createHash("sha256").update(hostSecret).digest("hex");
  let runtimeBinding = {
    owner: OWNER,
    agent: AGENT_COS,
    computer: COMPUTER,
    incarnation: INCARNATION,
    generation: 4,
    audience: "company",
    desired: "running",
    runtime: "hermes",
    state: "active",
  };

  function postMatrix(body: Record<string, unknown>) {
    return new Request("https://shell.test/api/matrix/v1/cloud/host/matrix-token", {
      method: "POST",
      headers: {
        [bridgeHeader]: bridgeVersion,
        authorization: `Bearer ${hostSecret}`,
        "x-atum-computer": COMPUTER,
        "x-atum-incarnation": INCARNATION,
        "x-atum-runtime-credential": "proc-cred",
        "content-type": "application/json",
      },
      body: JSON.stringify(body),
    });
  }

  const envelope = {
    owner: OWNER,
    agent: AGENT_COS,
    generation: 4,
    operationId: "op-1",
    processCredentialId: "a".repeat(64),
  };

  // Flag OFF -> company audience refused 403!
  const offRoute = hostMatrixToken({
    companyS2RuntimeEnabled: () => false,
    enrollments: async () => [{ computer: COMPUTER, incarnation: INCARNATION, digest, owners: [OWNER] }],
    checkRuntime: async () => runtimeBinding,
    hostToken: async () => ({ accessToken: "must-not-release", expiresAt: "2099-01-01T00:00:00Z" }),
  });
  assert.equal((await offRoute(postMatrix(envelope))).status, 403);

  // Flag ON -> company & member admitted when active+running, refused when stopped/paused/draining/moving!
  const onRoute = hostMatrixToken({
    companyS2RuntimeEnabled: () => true,
    enrollments: async () => [{ computer: COMPUTER, incarnation: INCARNATION, digest, owners: [OWNER] }],
    checkRuntime: async () => runtimeBinding,
    hostToken: async () => ({ accessToken: "synthetic-tok", expiresAt: "2099-01-01T00:00:00Z" }),
  });
  assert.equal((await onRoute(postMatrix(envelope))).status, 200);
  runtimeBinding = { ...runtimeBinding, audience: "member" };
  assert.equal((await onRoute(postMatrix(envelope))).status, 200);

  for (const badState of [{ desired: "stopped" }, { desired: "draining" }, { state: "moving" }]) {
    runtimeBinding = { ...runtimeBinding, audience: "company", desired: "running", state: "active", ...badState };
    assert.equal((await onRoute(postMatrix(envelope))).status, 403, JSON.stringify(badState));
  }

  let cleanupCalls = 0;
  runtimeBinding = { ...runtimeBinding, state: "active", desired: "running" };
  const changedHost = hostMatrixToken({
    companyS2RuntimeEnabled: () => true,
    enrollments: async () => [{ computer: COMPUTER, incarnation: INCARNATION, digest, owners: [OWNER] }],
    checkRuntime: async () => runtimeBinding,
    hostToken: async (_, onCompanySession) => {
      onCompanySession(async () => { cleanupCalls++; });
      runtimeBinding = { ...runtimeBinding, desired: "stopped" };
      return { accessToken: "synthetic" };
    },
  });
  assert.equal((await changedHost(postMatrix(envelope))).status, 403);
  assert.equal(cleanupCalls, 1);

  // Google broker (default admitHostBackend) ALWAYS refuses company & member audiences!
  const googleRoute = hostGoogle({
    authenticateSupervisor: async () => ({
      owner: OWNER, agent: AGENT_COS, computer: COMPUTER, incarnation: INCARNATION, generation: 4, audience: "company",
    }),
    hostToken: async () => { throw new Error("must not reach google mint"); },
  });
  assert.equal((await googleRoute(postMatrix(envelope))).status, 403);
});

// ── 3. Reconcile Cohort Gate (U1-12: Atum Review Team freeze) ──────────────────────────────

test("reconcile cohort gate makes ZERO DB writes and ZERO MAS calls for Atum Review Team while keeping existing callers byte-identical", async () => {
  function controllerRequest(url: string, method: "GET" | "POST", body?: unknown, extraHeaders: Record<string, string> = {}) {
    return new Request(url, {
      method,
      headers: {
        authorization: `Bearer ${"A".repeat(43)}`,
        "x-atum-controller": CONTROLLER_ID,
        ...(body !== undefined ? { "content-type": "application/json" } : {}),
        ...extraHeaders,
      },
      ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
    });
  }

  let legacyBytes: string | undefined;
  let denyController = false;
  for (const s2Flag of [false, true]) {
    const rpcCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
    let masCalls = 0;
    const handler = companyBotReconcileController(
      async (name, args) => {
        rpcCalls.push({ name, args });
        if (name === "company_s2_reconcile_eligible") {
          // 0655 §3.6: STABLE, (p_controller, p_company) only.
          assert.deepEqual(Object.keys(args).sort(), ["p_company", "p_controller"]);
          return args.p_company === SKINEXA;
        }
        if (name === "company_s2_reconcile_companies") {
          assert.deepEqual(args, { p_controller: CONTROLLER_ID });
          return { schemaVersion: 1, companies: [{ companyId: SKINEXA }] };
        }
        if (name === "company_bot_profile_reconcile_work") {
          if (denyController) throw { code: "P0001", message: "matrix_denied" };
          return { schemaVersion: 1, items: [{ companyId: ATUM_REVIEW_TEAM }, { companyId: SKINEXA }], nextCursor: null };
        }
        if (name === "company_bot_profile_reconcile_plan") {
          return {
            schemaVersion: 1,
            companyId: args.p_company,
            profileRevision: 1,
            reconciledProfileRevision: 0,
            needsReconcile: true,
            displayName: args.p_company === SKINEXA ? "Evelyn" : "Atum Review Team CoS",
            avatarMxc: null,
            handle: args.p_company === SKINEXA ? "evelyn_bot" : "atum_review_team_cos_bot",
            targets: [{
              kind: "shared",
              agentPrincipal: AGENT_COS,
              issuer: "https://auth.atumplatform.com/",
              masUser: "01MASSHARED000000000000001",
              matrixUser: "@agent-01:atumplatform.com",
            }],
          };
        }
        if (name === "company_bot_profile_reconcile_complete") {
          return {
            schemaVersion: 1,
            companyId: args.p_company,
            profileRevision: 1,
            reconciledProfileRevision: 1,
            applied: true,
            handle: "evelyn_bot",
          };
        }
        throw new Error(`unexpected rpc ${name}`);
      },
      { updateAgentProfile: async () => { masCalls++; } },
      () => true,
      { s2RuntimeEnabled: () => s2Flag },
    );

    // New caller class targeting Atum Review Team (reconciled_profile_revision: 0):
    // MUST return 503 unavailable with ZERO DB writes (never calls reconcile_plan/complete!) and ZERO MAS calls!
    const freezeRes = await handler(
      controllerRequest(
        "https://shell.test/api/matrix/v1/cloud/controller/company-ai/bot-profile-reconcile",
        "POST",
        { schemaVersion: 1, companyId: ATUM_REVIEW_TEAM },
        { [COMPANY_BOT_RECONCILE_CALLER_HEADER]: COMPANY_BOT_RECONCILE_CALLER_S2 },
      ),
      "reconcile",
    );
    assert.equal(freezeRes.status, 503, `flag=${s2Flag}`);
    assert.deepEqual(await freezeRes.json(), { schemaVersion: 1, error: { code: "unavailable" } });
    assert.equal(masCalls, 0, `flag=${s2Flag}: zero MAS calls`);
    assert.equal(rpcCalls.some(c => c.name === "company_bot_profile_reconcile_plan"), false, `flag=${s2Flag}: zero plan writes`);
    assert.equal(rpcCalls.some(c => c.name === "company_bot_profile_reconcile_complete"), false, `flag=${s2Flag}: zero complete writes`);
    if (!s2Flag) {
      assert.equal(rpcCalls.length, 0, "flag=false: zero RPC calls at all");
    } else {
      // Authenticated by the read-only listing, then the STABLE gate: neither writes.
      assert.deepEqual(rpcCalls.map(c => c.name), ["company_bot_profile_reconcile_work", "company_s2_reconcile_eligible"]);
    }

    // Work listing for new caller class never uses all-company listing.
    rpcCalls.length = 0;
    const workRes = await handler(
      controllerRequest(
        "https://shell.test/api/matrix/v1/cloud/controller/company-ai/bot-profile-reconcile-work",
        "GET",
        undefined,
        { [COMPANY_BOT_RECONCILE_CALLER_HEADER]: COMPANY_BOT_RECONCILE_CALLER_S2 },
      ),
      "work",
    );
    if (!s2Flag) {
      assert.equal(workRes.status, 503);
      assert.equal(rpcCalls.length, 0);
    } else {
      assert.equal(workRes.status, 200);
      assert.deepEqual(rpcCalls.map(c => c.name), ["company_bot_profile_reconcile_work", "company_s2_reconcile_companies"]);
      assert.deepEqual((await workRes.json()).items, [{ companyId: SKINEXA }]);
    }

    // Cohort company (Skinexa) succeeds when flag ON and fails 503 with zero calls when flag OFF.
    rpcCalls.length = 0;
    masCalls = 0;
    const cohortRes = await handler(
      controllerRequest(
        "https://shell.test/api/matrix/v1/cloud/controller/company-ai/bot-profile-reconcile",
        "POST",
        { schemaVersion: 1, companyId: SKINEXA },
        { [COMPANY_BOT_RECONCILE_CALLER_HEADER]: COMPANY_BOT_RECONCILE_CALLER_S2 },
      ),
      "reconcile",
    );
    if (!s2Flag) {
      assert.equal(cohortRes.status, 503);
      assert.equal(rpcCalls.length, 0);
      assert.equal(masCalls, 0);
    } else {
      assert.equal(cohortRes.status, 200);
      assert.deepEqual(rpcCalls.map(c => c.name), [
        "company_bot_profile_reconcile_work",
        "company_s2_reconcile_eligible",
        "company_bot_profile_reconcile_plan",
        "company_bot_profile_reconcile_complete",
      ]);
      assert.equal(masCalls, 1);

      // A stale or foreign controller credential is refused before the cohort gate is even asked.
      rpcCalls.length = 0;
      masCalls = 0;
      denyController = true;
      const denied = await handler(
        controllerRequest(
          "https://shell.test/api/matrix/v1/cloud/controller/company-ai/bot-profile-reconcile",
          "POST",
          { schemaVersion: 1, companyId: SKINEXA },
          { [COMPANY_BOT_RECONCILE_CALLER_HEADER]: COMPANY_BOT_RECONCILE_CALLER_S2 },
        ),
        "reconcile",
      );
      denyController = false;
      assert.equal(denied.status, 403);
      assert.deepEqual(rpcCalls.map(c => c.name), ["company_bot_profile_reconcile_work"]);
      assert.equal(masCalls, 0);
    }

    // Unknown caller header value fails closed 400 with zero RPC/MAS calls.
    rpcCalls.length = 0;
    masCalls = 0;
    const badHeaderRes = await handler(
      controllerRequest(
        "https://shell.test/api/matrix/v1/cloud/controller/company-ai/bot-profile-reconcile",
        "POST",
        { schemaVersion: 1, companyId: SKINEXA },
        { [COMPANY_BOT_RECONCILE_CALLER_HEADER]: "unrecognized" },
      ),
      "reconcile",
    );
    assert.equal(badHeaderRes.status, 400);
    assert.equal(rpcCalls.length, 0);
    assert.equal(masCalls, 0);

    // Existing unmarked caller (no header) returns byte-identical response regardless of flag!
    rpcCalls.length = 0;
    masCalls = 0;
    const legacyRes = await handler(
      controllerRequest(
        "https://shell.test/api/matrix/v1/cloud/controller/company-ai/bot-profile-reconcile",
        "POST",
        { schemaVersion: 1, companyId: SKINEXA },
      ),
      "reconcile",
    );
    assert.equal(legacyRes.status, 200);
    const responseBytes = await legacyRes.text();
    legacyBytes ??= responseBytes;
    assert.equal(responseBytes, legacyBytes);
    assert.deepEqual(JSON.parse(responseBytes), {
      schemaVersion: 1,
      companyId: SKINEXA,
      profileRevision: 1,
      reconciledProfileRevision: 1,
      applied: true,
      targetsUpdated: 1,
      handle: "evelyn_bot",
    });
    assert.deepEqual(rpcCalls.map(c => c.name), [
      "company_bot_profile_reconcile_plan",
      "company_bot_profile_reconcile_complete",
    ]);
  }
});
