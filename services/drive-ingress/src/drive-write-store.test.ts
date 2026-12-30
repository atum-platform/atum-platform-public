import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer, request as httpRequest, type Server } from "node:http";
import test from "node:test";
import {
  driveWriteEnvConfig,
  supabaseDriveWriteStore,
  wireDriveWriteFromEnv,
} from "./drive-write-store.ts";
import type { DriveWriteRow } from "./drive-write-types.ts";
import { createDriveIngress, UploadLedger, type DriveIngressConfig } from "./ingress.ts";

const SUB_A = "01HZZZZZZZZZZZZZZZZZZZZZZA";
const SUB_B = "01HZZZZZZZZZZZZZZZZZZZZZZB";
const STORAGE = "1284d238-aa92-42ce-bdc4-0b0000009157";
const SPACE_A = `${STORAGE}$aaaaaaaa-0000-4000-8000-00000000000a`;
const ROOT_A = `${SPACE_A}!aaaaaaaa-0000-4000-8000-00000000000a`;
const OP_1 = "06440000-0000-4000-8000-000000000001";

function baseConfig(supabaseUrl = "https://sql.test/", openCloudOrigin = "http://127.0.0.1:9200/"): DriveIngressConfig {
  return {
    issuer: "https://mas.test/",
    companionClientId: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
    introspectionClientId: "reader",
    introspectionClientSecret: "fixture",
    openCloudOrigin,
    publicOrigin: "https://drive.test/",
    openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl,
    supabaseApiKey: "anon-key-fixture",
    authorityToken: "ingress-jwt-fixture",
    allowInsecureTransport: true,
  };
}

function sampleRow(overrides: Partial<DriveWriteRow> = {}): DriveWriteRow {
  return {
    operationKey: OP_1,
    fingerprintHex: "1".repeat(64),
    kind: "upload",
    spaceId: SPACE_A,
    parentId: ROOT_A,
    onConflict: "keep_both",
    declaredLength: 1024,
    checksum: "sha1 2fd4e1c67a2d28fced849ee1bb76e7391b93eb12",
    templateVersion: null,
    suffixN: null,
    leafKeyHex: null,
    nodeId: null,
    state: "pending",
    phase: "opened",
    sealed: false,
    version: 1,
    reason: null,
    transferUrl: null,
    providerSessionId: null,
    dispatchDeadlineMs: null,
    sessionDeadlineMs: null,
    finalizeDeadlineMs: null,
    parentIdAtCreation: null,
    publishedSize: null,
    publishedChecksum: null,
    publishedAt: null,
    createdAtMs: 1_700_000_000_000,
    updatedAtMs: 1_700_000_000_000,
    finalAtMs: null,
    ...overrides,
  };
}

test("driveWriteEnvConfig: absent, off, on, canary, and fail-closed validation", () => {
  // Absent => undefined (engine not wired)
  assert.equal(driveWriteEnvConfig({}), undefined);

  // Off => enabled=false, empty grants even if grants env is set
  const off = driveWriteEnvConfig({
    ATUM_DRIVE_WRITE_ENABLED: "false",
    ATUM_DRIVE_WRITE_GRANTS: "upload,folder",
    ATUM_DRIVE_WRITE_CANARY_SUBJECTS: SUB_A,
  });
  assert.ok(off);
  assert.equal(off.enabled, false);
  assert.deepEqual([...off.grants], []);
  assert.deepEqual([...off.canarySubjects!], [SUB_A]);

  // On with none/unset grants => enabled=true, empty grants
  const onEmpty = driveWriteEnvConfig({ ATUM_DRIVE_WRITE_ENABLED: "true" });
  assert.ok(onEmpty);
  assert.equal(onEmpty.enabled, true);
  assert.deepEqual([...onEmpty.grants], []);
  assert.equal(onEmpty.canarySubjects, undefined);

  const onNone = driveWriteEnvConfig({
    ATUM_DRIVE_WRITE_ENABLED: "true",
    ATUM_DRIVE_WRITE_GRANTS: "none",
    ATUM_DRIVE_WRITE_CANARY_SUBJECTS: "everyone",
  });
  assert.ok(onNone);
  assert.deepEqual([...onNone.grants], []);
  assert.equal(onNone.canarySubjects, undefined);

  // On with specific grants & canary subjects
  const onCanary = driveWriteEnvConfig({
    ATUM_DRIVE_WRITE_ENABLED: "true",
    ATUM_DRIVE_WRITE_GRANTS: "upload,document,folder",
    ATUM_DRIVE_WRITE_CANARY_SUBJECTS: `${SUB_A},${SUB_B}`,
  });
  assert.ok(onCanary);
  assert.equal(onCanary.enabled, true);
  assert.deepEqual([...onCanary.grants], ["upload", "document", "folder"]);
  assert.deepEqual([...onCanary.canarySubjects!], [SUB_A, SUB_B]);

  // Fail closed on malformed flags
  assert.throws(() => driveWriteEnvConfig({ ATUM_DRIVE_WRITE_ENABLED: "yes" }), /invalid_ATUM_DRIVE_WRITE_ENABLED/);
  assert.throws(() => driveWriteEnvConfig({ ATUM_DRIVE_WRITE_ENABLED: "true", ATUM_DRIVE_WRITE_GRANTS: "" }), /invalid_ATUM_DRIVE_WRITE_GRANTS/);
  assert.throws(() => driveWriteEnvConfig({ ATUM_DRIVE_WRITE_ENABLED: "true", ATUM_DRIVE_WRITE_GRANTS: "upload,upload" }), /invalid_ATUM_DRIVE_WRITE_GRANTS/);
  assert.throws(() => driveWriteEnvConfig({ ATUM_DRIVE_WRITE_ENABLED: "true", ATUM_DRIVE_WRITE_GRANTS: "delete" }), /invalid_ATUM_DRIVE_WRITE_GRANTS/);
  assert.throws(() => driveWriteEnvConfig({ ATUM_DRIVE_WRITE_ENABLED: "true", ATUM_DRIVE_WRITE_CANARY_SUBJECTS: "not-a-ulid" }), /invalid_ATUM_DRIVE_WRITE_CANARY_SUBJECTS/);
  assert.throws(() => driveWriteEnvConfig({ ATUM_DRIVE_WRITE_ENABLED: "true", ATUM_DRIVE_WRITE_CANARY_SUBJECTS: `${SUB_A},${SUB_A}` }), /invalid_ATUM_DRIVE_WRITE_CANARY_SUBJECTS/);
});

test("supabaseDriveWriteStore invokes exact 7 PostgREST RPCs with atum profile and maps Binding Amendment D invalidation", async () => {
  const calls: Array<{ path: string; body: unknown; headers: Record<string, string> }> = [];
  const row1 = sampleRow();
  const row2 = sampleRow({ phase: "reserved", version: 2, leafKeyHex: "a".repeat(64) });
  const rowInvalidated = sampleRow({ state: "failed", phase: "failed", reason: "claim_invalidated", version: 2 });

  const fakeFetch: typeof fetch = (async (url, init) => {
    const parsed = new URL(String(url));
    const body = JSON.parse(String(init?.body ?? "{}"));
    const headers = Object.fromEntries(Object.entries((init?.headers ?? {}) as Record<string, string>));
    calls.push({ path: parsed.pathname, body, headers });

    assert.equal(headers.Authorization, "Bearer ingress-jwt-fixture");
    assert.equal(headers.apikey, "anon-key-fixture");
    assert.equal(headers["Content-Profile"], "atum");
    assert.equal(headers["Accept-Profile"], "atum");

    let payload: unknown;
    switch (parsed.pathname) {
      case "/rest/v1/rpc/drive_write_open":
        payload = { status: "ok", created: true, row: row1 };
        break;
      case "/rest/v1/rpc/drive_write_claim":
        payload = { status: "claimed", row: row2 };
        break;
      case "/rest/v1/rpc/drive_write_advance":
        payload = { status: "advanced", row: { ...row2, transferUrl: "/data/tus-1", version: 3 } };
        break;
      case "/rest/v1/rpc/drive_write_settle":
        if (body.p_input?.requiredPhase === "opened") {
          payload = { status: "settled", row: rowInvalidated };
        } else {
          payload = { status: "settled", row: { ...row2, state: "unknown", phase: "unknown", sealed: true, version: 4 } };
        }
        break;
      case "/rest/v1/rpc/drive_write_read":
        payload = row2;
        break;
      case "/rest/v1/rpc/drive_write_reap":
        payload = { released: [{ subject: SUB_A, operationKey: OP_1 }], purgedCount: 1 };
        break;
      case "/rest/v1/rpc/drive_write_live_reservations":
        payload = [{ subject: SUB_A, operationKey: OP_1, byteLength: 1024, createdAtMs: 1_700_000_000_000 }];
        break;
      default:
        return new Response("not found", { status: 404 });
    }
    return new Response(JSON.stringify(payload), { status: 200, headers: { "content-type": "application/json" } });
  }) as typeof fetch;

  const store = supabaseDriveWriteStore(baseConfig(), fakeFetch);

  const opened = await store.open("https://mas.test/", SUB_A, {
    operationKey: OP_1,
    fingerprintHex: "1".repeat(64),
    kind: "upload",
    spaceId: SPACE_A,
    parentId: ROOT_A,
    onConflict: "keep_both",
    declaredLength: 1024,
    checksum: "sha1 2fd4e1c67a2d28fced849ee1bb76e7391b93eb12",
    templateVersion: null,
  });
  assert.equal(opened.status, "ok");
  assert.equal(opened.created, true);

  const claimed = await store.claim("https://mas.test/", SUB_A, {
    operationKey: OP_1,
    expectedVersion: 1,
    suffixN: null,
    leafKeyHex: "a".repeat(64),
    folderNodeId: null,
    budgetBytes: 1024 * 1024,
    providerRemainingBytes: null,
  });
  assert.equal(claimed.status, "claimed");

  const inv = await store.invalidateUnclaimed("https://mas.test/", SUB_A, OP_1, 1);
  assert.equal(inv.status, "invalidated");
  assert.equal(inv.row.reason, "claim_invalidated");

  const adv = await store.advance("https://mas.test/", SUB_A, {
    operationKey: OP_1,
    expectedVersion: 2,
    step: "session",
    transferUrl: "/data/tus-1",
  });
  assert.equal(adv.status, "advanced");

  const settled = await store.settle("https://mas.test/", SUB_A, {
    operationKey: OP_1,
    expectedVersion: 3,
    outcome: "unknown_sealed",
    reason: "deadline_elapsed",
  });
  assert.equal(settled.status, "settled");

  const read = await store.read("https://mas.test/", SUB_A, OP_1);
  assert.equal(read?.version, 2);

  const reaped = await store.reap(100);
  assert.deepEqual(reaped.released, [{ subject: SUB_A, operationKey: OP_1 }]);

  const live = await store.liveReservations();
  assert.equal(live.length, 1);
  assert.equal(live[0]!.subject, SUB_A);

  // Confirm ONLY the 7 reviewed RPC endpoints were ever called.
  const uniquePaths = [...new Set(calls.map(c => c.path))].sort();
  assert.deepEqual(uniquePaths, [
    "/rest/v1/rpc/drive_write_advance",
    "/rest/v1/rpc/drive_write_claim",
    "/rest/v1/rpc/drive_write_live_reservations",
    "/rest/v1/rpc/drive_write_open",
    "/rest/v1/rpc/drive_write_read",
    "/rest/v1/rpc/drive_write_reap",
    "/rest/v1/rpc/drive_write_settle",
  ]);
});

test("wireDriveWriteFromEnv enforces absent / off / on / canary modes through createDriveIngress", async t => {
  const cloud = createServer((req, res) => {
    if (req.method === "GET" && (req.url === `/graph/v1.0/drives/${SPACE_A}` || req.url === `/graph/v1.0/drives/${encodeURIComponent(SPACE_A)}`)) {
      const json = JSON.stringify({ id: SPACE_A, driveType: "personal", quota: { remaining: 500_000_000 } });
      res.writeHead(200, { "content-type": "application/json", "content-length": String(Buffer.byteLength(json)) });
      res.end(json);
      return;
    }
    res.writeHead(404);
    res.end();
  });
  cloud.listen(0, "127.0.0.1");
  await once(cloud, "listening");
  const cloudAddr = cloud.address();
  assert.ok(cloudAddr && typeof cloudAddr !== "string");
  const cloudUrl = `http://127.0.0.1:${cloudAddr.port}/`;

  const servers: Server[] = [cloud];
  t.after(async () => {
    for (const s of servers) {
      s.closeAllConnections();
      s.close();
      await once(s, "close");
    }
  });

  const probe = async (env: Record<string, string | undefined>, token: string) => {
    const config = baseConfig("https://sql.test/", cloudUrl);
    const uploads = new UploadLedger(100 * 1024 * 1024);
    const driveWrite = wireDriveWriteFromEnv(config, uploads, env, {
      deferSnapshotLoad: true,
      store: {
        async open() { throw new Error("unexpected"); },
        async claim() { throw new Error("unexpected"); },
        async invalidateUnclaimed() { throw new Error("unexpected"); },
        async advance() { throw new Error("unexpected"); },
        async settle() { throw new Error("unexpected"); },
        async read() { return null; },
        async reap() { return { released: [] }; },
        async liveReservations() { return []; },
      },
    });
    const srv = createDriveIngress(config, {
      introspect: async tok => (tok === "tok-b" ? SUB_B : SUB_A),
      subjectCheck: async () => ({
        known: true,
        kind: "human",
        state: "active",
        boundAsAgent: false,
        mappingState: "active",
        personalSpaceId: SPACE_A,
      }),
      uploads,
      ...(driveWrite ? { driveWrite } : {}),
      log: () => {},
    });
    srv.listen(0, "127.0.0.1");
    await once(srv, "listening");
    servers.push(srv);
    const addr = srv.address();
    assert.ok(addr && typeof addr !== "string");

    return new Promise<{ status: number; body: string }>((resolve, reject) => {
      const req = httpRequest(
        {
          host: "127.0.0.1",
          port: addr.port,
          method: "GET",
          path: "/atum/drive-write/v1/capability",
          headers: { Authorization: `Bearer ${token}` },
        },
        res => {
          const chunks: Buffer[] = [];
          res.on("data", c => chunks.push(Buffer.from(c)));
          res.on("end", () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString("utf8") }));
        },
      );
      req.on("error", reject);
      req.end();
    });
  };

  // Absent mode: 403 route_not_allowed
  const absentRes = await probe({}, "tok-a");
  assert.equal(absentRes.status, 403);

  // Off mode: 200 with rollout="off" and empty grants
  const offRes = await probe({ ATUM_DRIVE_WRITE_ENABLED: "false", ATUM_DRIVE_WRITE_GRANTS: "upload,folder" }, "tok-a");
  assert.equal(offRes.status, 200);
  const offJson = JSON.parse(offRes.body);
  assert.equal(offJson.rollout, "off");
  assert.deepEqual(offJson.grants, []);

  // On mode with canary restricted to SUB_A: SUB_A gets rollout="on" + grants; SUB_B gets rollout="off" + []
  const canaryEnv = {
    ATUM_DRIVE_WRITE_ENABLED: "true",
    ATUM_DRIVE_WRITE_GRANTS: "upload,folder",
    ATUM_DRIVE_WRITE_CANARY_SUBJECTS: SUB_A,
  };
  const onA = await probe(canaryEnv, "tok-a");
  assert.equal(onA.status, 200);
  assert.equal(JSON.parse(onA.body).rollout, "on");
  assert.deepEqual(JSON.parse(onA.body).grants, ["upload", "folder"]);

  const onB = await probe(canaryEnv, "tok-b");
  assert.equal(onB.status, 200);
  assert.equal(JSON.parse(onB.body).rollout, "off");
  assert.deepEqual(JSON.parse(onB.body).grants, []);
});
