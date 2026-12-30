import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { EventEmitter, once } from "node:events";
import { createServer, type Server } from "node:http";
import { createServer as createHttp2Server, constants as h2Constants, type ServerHttp2Session } from "node:http2";
import test from "node:test";

import { companyFileStorage } from "../src/company-file-storage.ts";
import { BoundedStagedSpaces, sweepStagingOnce } from "../src/company-file-sweeper.ts";
import { createDriveIngress, type DriveIngressConfig } from "../src/ingress.ts";
import {
  closeOpenCloudPrivatePool,
  configureOpenCloudPrivatePoolForTests,
  fields,
  graphServiceToken,
  invalidateServiceAccountToken,
  OpenCloudPrivateError,
  rpc,
  stringField,
  text,
} from "../src/opencloud-private.ts";
import { installShutdownHandlers, sleepAbortable } from "../src/shutdown.ts";
import { fakeOpenCloud, SERVICE_ACCOUNT } from "./fake-opencloud.ts";

const numberField = (tag: number, value: number) => {
  const out = [tag << 3];
  let rest = value;
  do {
    out.push((rest % 128) | (rest > 127 ? 128 : 0));
    rest = Math.floor(rest / 128);
  } while (rest);
  return Buffer.from(out);
};

const cs3Status = (code: number) => stringField(1, numberField(1, code));

function jwtWithExp(expSeconds: number, jti = "tok"): string {
  const header = Buffer.from(JSON.stringify({ alg: "HS256", typ: "JWT" })).toString("base64url");
  const payload = Buffer.from(JSON.stringify({ exp: expSeconds, jti })).toString("base64url");
  return `${header}.${payload}.sig`;
}

async function listenHttp(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}

async function closeHttp(server: Server): Promise<void> {
  server.closeAllConnections?.();
  if (!server.listening) return;
  await new Promise<void>(resolve => server.close(() => resolve()));
}

test("DI-01: HTTP/2 CS3 pool reuses one session across RPCs, recovers on GOAWAY/close, and closes cleanly", async t => {
  let sessionCount = 0;
  let streamCount = 0;
  let activeSessions = 0;
  const serverSessions = new Set<ServerHttp2Session>();
  let failNextWithClose = false;
  let refuseNextStream = false;

  const cs3 = createHttp2Server();
  cs3.on("session", session => {
    sessionCount += 1;
    activeSessions += 1;
    serverSessions.add(session);
    session.once("close", () => {
      activeSessions -= 1;
      serverSessions.delete(session);
    });
  });
  cs3.on("stream", (stream, headers) => {
    stream.on("error", () => {});
    streamCount += 1;
    const method = String(headers[":path"]).split("/").pop()!;
    if (refuseNextStream) {
      refuseNextStream = false;
      stream.close(h2Constants.NGHTTP2_REFUSED_STREAM);
      return;
    }
    if (failNextWithClose) {
      failNextWithClose = false;
      stream.session?.destroy();
      return;
    }
    const chunks: Buffer[] = [];
    stream.on("data", chunk => chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)));
    stream.on("end", () => {
      const result = method === "Stat" ? cs3Status(6) : cs3Status(1);
      const frame = Buffer.alloc(5);
      frame.writeUInt32BE(result.length, 1);
      stream.respond({ ":status": 200, "content-type": "application/grpc" }, { waitForTrailers: true });
      stream.on("wantTrailers", () => stream.sendTrailers({ "grpc-status": "0" }));
      stream.end(Buffer.concat([frame, result]));
    });
  });

  await new Promise<void>(resolve => cs3.listen(0, "127.0.0.1", resolve));
  const address = cs3.address();
  assert.ok(address && typeof address !== "string");
  const gatewayUrl = `http://127.0.0.1:${address.port}`;

  t.after(async () => {
    configureOpenCloudPrivatePoolForTests();
    await closeOpenCloudPrivatePool();
    for (const s of serverSessions) s.destroy();
    await new Promise<void>(resolve => cs3.close(() => resolve()));
  });

  // Multiple sequential & concurrent RPCs share a single HTTP/2 session (including trailing slash normalization).
  await rpc({ gatewayUrl }, "Stat", Buffer.alloc(0));
  await rpc({ gatewayUrl: `${gatewayUrl}/` }, "Stat", Buffer.alloc(0));
  await Promise.all([
    rpc({ gatewayUrl }, "Stat", Buffer.alloc(0)),
    rpc({ gatewayUrl }, "Stat", Buffer.alloc(0)),
    rpc({ gatewayUrl }, "Stat", Buffer.alloc(0)),
  ]);
  assert.equal(sessionCount, 1, "all 5 RPCs must multiplex over 1 pooled HTTP/2 session");
  assert.equal(streamCount, 5);

  // Server sends GOAWAY: pool evicts the draining session and transparently opens a fresh session for the next RPC.
  const firstSession = [...serverSessions][0]!;
  firstSession.goaway(0);
  await new Promise(resolve => setTimeout(resolve, 25));
  await rpc({ gatewayUrl }, "Stat", Buffer.alloc(0));
  assert.equal(sessionCount, 2, "GOAWAY triggers a clean replacement session");
  // Server-side goaway() only sends the frame without closing the server handle; close it now so activeSessions tracks subsequent sessions.
  firstSession.close();

  // Reused session abruptly closes mid-stream on an idempotent read: single safe retry succeeds on a fresh session.
  failNextWithClose = true;
  await rpc({ gatewayUrl }, "Stat", Buffer.alloc(0));
  assert.equal(sessionCount, 3, "idempotent read retries once after stale session drop");

  // The server has already received the mutation headers when it refuses this stream.
  const beforeRefusal = streamCount;
  refuseNextStream = true;
  await assert.rejects(rpc({ gatewayUrl }, "Delete", Buffer.alloc(0)), /cs3_transport/);
  assert.equal(streamCount, beforeRefusal + 1, "never replay a refused mutation");

  // Mutating RPC whose reused session dies mid-flight MUST NOT blindly retry (fail-closed).
  failNextWithClose = true;
  await assert.rejects(
    () => rpc({ gatewayUrl }, "Delete", Buffer.alloc(0)),
    (err: unknown) => err instanceof OpenCloudPrivateError && err.code === "cs3_transport",
  );
  assert.equal(sessionCount, 3, "mid-flight mutating RPC failure must not auto-retry");

  // Next RPC recovers cleanly on a fresh session, then idle TTL closes it automatically.
  configureOpenCloudPrivatePoolForTests({ idleTtlMs: 40 });
  await rpc({ gatewayUrl }, "Stat", Buffer.alloc(0));
  assert.equal(sessionCount, 4);
  await new Promise(resolve => setTimeout(resolve, 90));
  assert.equal(activeSessions, 0, "idle TTL closes unused pooled session");

  // Open a session and verify explicit shutdown close tears it down cleanly.
  configureOpenCloudPrivatePoolForTests({ idleTtlMs: 60_000 });
  await rpc({ gatewayUrl }, "Stat", Buffer.alloc(0));
  assert.equal(activeSessions, 1);
  await closeOpenCloudPrivatePool();
  await new Promise(resolve => setTimeout(resolve, 25));
  assert.equal(activeSessions, 0, "closeOpenCloudPrivatePool closes all active pooled sessions");
});

test("DI-01: graphServiceToken caches JWT with bounded TTL, singleflights bursts, and evicts on UNAUTHENTICATED/401", async t => {
  let authCalls = 0;
  let tokenVersion = 0;
  let authDelayMs = 30;
  let opaque = false;
  let activeToken = "";
  let rejectWith401 = false;
  let rejectWithGrpcUnauth = false;
  let rejectWithCs3Unauth = false;
  const serverSessions = new Set<ServerHttp2Session>();

  const cs3 = createHttp2Server();
  cs3.on("session", session => {
    serverSessions.add(session);
    session.once("close", () => serverSessions.delete(session));
  });
  cs3.on("stream", (stream, headers) => {
    const method = String(headers[":path"]).split("/").pop()!;
    const chunks: Buffer[] = [];
    stream.on("data", chunk => chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)));
    stream.on("end", () => {
      const finish = () => {
        if (method === "Authenticate") {
          authCalls += 1;
          const body = fields(Buffer.concat(chunks).subarray(5));
          const id = text(body, 3);
          const secret = text(body, 4);
          if (id !== "svc-id" || secret !== "svc-secret") {
            const denied = cs3Status(8);
            const frame = Buffer.alloc(5);
            frame.writeUInt32BE(denied.length, 1);
            stream.respond({ ":status": 200, "content-type": "application/grpc" }, { waitForTrailers: true });
            stream.on("wantTrailers", () => stream.sendTrailers({ "grpc-status": "0" }));
            stream.end(Buffer.concat([frame, denied]));
            return;
          }
          tokenVersion += 1;
          activeToken = opaque ? "opaque-token" : jwtWithExp(Math.floor(Date.now() / 1000) + 3600, `v${tokenVersion}`);
          const user = Buffer.concat([
            stringField(1, Buffer.concat([stringField(1, "realm"), stringField(2, "svc-id"), numberField(3, 3)])),
            stringField(2, "svc"),
          ]);
          const ok = Buffer.concat([cs3Status(1), stringField(3, activeToken), stringField(4, user)]);
          const frame = Buffer.alloc(5);
          frame.writeUInt32BE(ok.length, 1);
          stream.respond({ ":status": 200, "content-type": "application/grpc" }, { waitForTrailers: true });
          stream.on("wantTrailers", () => stream.sendTrailers({ "grpc-status": "0" }));
          stream.end(Buffer.concat([frame, ok]));
          return;
        }
        if (rejectWith401) {
          rejectWith401 = false;
          stream.respond({ ":status": 401 });
          stream.end();
          return;
        }
        if (rejectWithGrpcUnauth) {
          rejectWithGrpcUnauth = false;
          stream.respond({ ":status": 200, "content-type": "application/grpc" }, { waitForTrailers: true });
          stream.on("wantTrailers", () => stream.sendTrailers({ "grpc-status": "16" }));
          stream.end();
          return;
        }
        const status = rejectWithCs3Unauth ? (rejectWithCs3Unauth = false, cs3Status(9)) : cs3Status(1);
        const frame = Buffer.alloc(5);
        frame.writeUInt32BE(status.length, 1);
        stream.respond({ ":status": 200, "content-type": "application/grpc" }, { waitForTrailers: true });
        stream.on("wantTrailers", () => stream.sendTrailers({ "grpc-status": "0" }));
        stream.end(Buffer.concat([frame, status]));
      };
      if (method === "Authenticate" && authDelayMs > 0) setTimeout(finish, authDelayMs);
      else finish();
    });
  });

  await new Promise<void>(resolve => cs3.listen(0, "127.0.0.1", resolve));
  const address = cs3.address();
  assert.ok(address && typeof address !== "string");
  const config = {
    gatewayUrl: `http://127.0.0.1:${address.port}`,
    serviceAccountId: "svc-id",
    serviceAccountSecret: "svc-secret",
  };

  t.after(async () => {
    await closeOpenCloudPrivatePool();
    for (const s of serverSessions) s.destroy();
    await new Promise<void>(resolve => cs3.close(() => resolve()));
  });

  // 1. In-flight singleflight: 5 concurrent callers trigger exactly 1 Authenticate RPC.
  const burst = await Promise.all(Array.from({ length: 5 }, () => graphServiceToken(config)));
  assert.equal(authCalls, 1, "concurrent cold callers must share one in-flight Authenticate RPC");
  assert.ok(burst.every(tok => tok === activeToken));

  // 2. Subsequent call hits cache without another Authenticate RPC.
  authDelayMs = 0;
  assert.equal(await graphServiceToken(config), activeToken);
  assert.equal(authCalls, 1);

  // 3. Different secret NEVER reuses cached token.
  await assert.rejects(
    () => graphServiceToken({ ...config, serviceAccountSecret: "wrong-secret" }),
    (err: unknown) => err instanceof OpenCloudPrivateError && err.code === "cs3_auth_rejected",
  );
  assert.equal(authCalls, 2);

  // 4. CS3 CODE_UNAUTHENTICATED (9) immediately evicts cached service token.
  rejectWithCs3Unauth = true;
  await rpc(config, "Stat", Buffer.alloc(0), activeToken);
  const afterCs3Unauth = await graphServiceToken(config);
  assert.equal(authCalls, 3, "CS3 CODE_UNAUTHENTICATED must evict cached token");
  assert.notEqual(afterCs3Unauth, burst[0]);

  // 5. gRPC status 16 (UNAUTHENTICATED) immediately evicts cached service token.
  rejectWithGrpcUnauth = true;
  await assert.rejects(
    () => rpc(config, "Stat", Buffer.alloc(0), afterCs3Unauth),
    (err: unknown) => err instanceof OpenCloudPrivateError && err.code === "cs3_rejected",
  );
  const afterGrpcUnauth = await graphServiceToken(config);
  assert.equal(authCalls, 4, "gRPC UNAUTHENTICATED (16) must evict cached token");
  assert.notEqual(afterGrpcUnauth, afterCs3Unauth);

  // 6. Explicit HTTP 401 invalidation evicts matching token immediately (and ignores mismatched token).
  invalidateServiceAccountToken(config, "stale-old-token");
  assert.equal(await graphServiceToken(config), afterGrpcUnauth);
  assert.equal(authCalls, 4, "mismatched expectedToken must not evict newer token");
  invalidateServiceAccountToken(config, afterGrpcUnauth);
  const after401 = await graphServiceToken(config);
  assert.equal(authCalls, 5, "matching 401 eviction forces immediate re-auth");
  assert.notEqual(after401, afterGrpcUnauth);

  // 7. Bounded conservative TTL cap (5 min) expires even when JWT exp is 1 hour in the future.
  const realNow = Date.now();
  t.mock.method(Date, "now", () => realNow + 5 * 60_000 + 1);
  const afterTtl = await graphServiceToken(config);
  assert.equal(authCalls, 6, "cached token must expire at bounded 5-minute TTL cap");
  assert.notEqual(afterTtl, after401);

  rejectWith401 = true;
  await assert.rejects(rpc(config, "Stat", Buffer.alloc(0), afterTtl), /cs3_rejected/);
  assert.notEqual(await graphServiceToken(config), afterTtl);
  invalidateServiceAccountToken(config);
  authDelayMs = 25;
  const obsolete = assert.rejects(graphServiceToken(config), /cs3_auth_rejected/);
  invalidateServiceAccountToken(config);
  const replacement = await graphServiceToken(config);
  await obsolete;
  assert.equal(await graphServiceToken(config), replacement);
  assert.equal(authCalls, 9);
  opaque = true;
  invalidateServiceAccountToken(config);
  assert.equal(await graphServiceToken(config), "opaque-token");
  assert.equal(await graphServiceToken(config), "opaque-token");
  assert.equal(authCalls, 11, "opaque tokens cannot be reused");
});

test("DI-02: staged v2 upload streams SHA-256 verification once and skips redundant post-Move download when etag+id match", async t => {
  const cloud = await fakeOpenCloud({ storage: "storage-users-1", space: "space" });
  t.after(async () => {
    await closeOpenCloudPrivatePool();
    await cloud.close();
  });
  const storage = await companyFileStorage({
    gatewayUrl: cloud.config.gatewayUrl,
    dataOrigin: cloud.config.dataOrigin,
    serviceAccountId: SERVICE_ACCOUNT.id,
    serviceAccountSecret: SERVICE_ACCOUNT.secret,
  });
  const spaceId = "storage-users-1$space";
  const payload = Buffer.alloc(2 * 1024 * 1024, 0x5a);
  payload.write("head-marker", 0);
  payload.write("tail-marker", payload.length - 11);
  const sha = createHash("sha256").update(payload).digest("hex");

  // 1. Fresh v2 staged upload: PUT once, streaming SHA-256 verify ONCE (not twice!), Move, Stat confirms etag+id.
  const res = await storage.upload(spaceId, "Attachments/v2/channel/c1/f1", payload, sha, "Attachments/v2/.staging/f1/s1");
  assert.equal(res.state, "ready");
  assert.equal(cloud.state.puts, 1);
  assert.equal(cloud.state.moves, 1);
  assert.equal(cloud.state.downloads, 1, "post-Move etag+id match eliminates redundant second full download");

  // 2. Corrupt bytes during streaming verification fail closed (never returns ready).
  const small = Buffer.from("verify-me-exact-bytes");
  const smallSha = createHash("sha256").update(small).digest("hex");
  cloud.state.changeOnDownload.add(cloud.state.downloads + 1);
  const corrupt = await storage.upload(spaceId, "Attachments/v2/channel/c1/f2", small, smallSha, "Attachments/v2/.staging/f2/s2");
  assert.equal(corrupt.state, "unknown", "corrupted staged readback must fail closed before Move");
  assert.equal(cloud.state.moves, 1, "corrupted staged object must never be moved to final path");
  assert.equal(cloud.at("Attachments/v2/channel/c1/f2"), undefined);
});

test("DI-02: post-Move etag unavailable or mismatched falls back to streaming verification and rejects tampered bytes", async t => {
  const cloud = await fakeOpenCloud({ storage: "storage-users-1", space: "space" });
  t.after(async () => {
    await closeOpenCloudPrivatePool();
    await cloud.close();
  });
  const storage = await companyFileStorage({
    gatewayUrl: cloud.config.gatewayUrl,
    dataOrigin: cloud.config.dataOrigin,
    serviceAccountId: SERVICE_ACCOUNT.id,
    serviceAccountSecret: SERVICE_ACCOUNT.secret,
  });
  const spaceId = "storage-users-1$space";
  const data = Buffer.from("empty-etag-fallback-test");
  const sha = createHash("sha256").update(data).digest("hex");
  const staged = cloud.put("Attachments/v2/.staging/f4/s4", data);
  staged.etag = ""; // Provider omits etag: fast-path MUST refuse to trust etag and fall back to streaming verify.

  const outcome = await storage.upload(spaceId, "Attachments/v2/channel/c1/f4", data, sha, "Attachments/v2/.staging/f4/s4");
  assert.equal(outcome.state, "ready");
  assert.equal(cloud.state.moves, 1);
  assert.equal(cloud.state.downloads, 2, "missing etag must fall back to post-Move streaming SHA-256 verification");

  // Tampered bytes on post-Move fallback must fail closed (conflict), never ready.
  const stagedTampered = cloud.put("Attachments/v2/.staging/f5/s5", data);
  stagedTampered.etag = "";
  cloud.state.changeOnDownload.add(cloud.state.downloads + 2); // Staged verify succeeds; post-Move verify sees tampered bytes.
  const tampered = await storage.upload(spaceId, "Attachments/v2/channel/c1/f5", data, sha, "Attachments/v2/.staging/f5/s5");
  assert.equal(tampered.state, "conflict", "post-Move fallback must fail closed when bytes disagree");
  assert.equal(cloud.state.downloads, 4);
});

test("DI-04: BoundedStagedSpaces enforces LRU cap, evicts swept empty spaces, and preserves concurrent touches", async t => {
  const tracked = new BoundedStagedSpaces(2);
  tracked.add("s$1");
  tracked.add("s$2");
  // Touch s$1 so s$2 becomes LRU.
  tracked.add("s$1");
  tracked.add("s$3");
  assert.deepEqual([...tracked], ["s$1", "s$3"], "LRU eviction drops oldest untouched space");
  assert.equal(tracked.size, 2);

  // Concurrent touch protection: deleteIfUnchanged refuses to evict if a new upload touched the space mid-sweep.
  const snap = tracked.snapshot();
  const [, gen1] = snap.find(([id]) => id === "s$1")!;
  tracked.add("s$1");
  assert.equal(tracked.deleteIfUnchanged("s$1", gen1), false, "space touched mid-sweep must not be evicted");
  assert.equal(tracked.has("s$1"), true);

  // End-to-end with sweepStagingOnce against fakeOpenCloud:
  const cloud = await fakeOpenCloud({ storage: "storage-users-1", space: "space" });
  t.after(async () => {
    await closeOpenCloudPrivatePool();
    await cloud.close();
  });
  const now = Date.now();
  cloud.state.now = now;
  const spaces = new BoundedStagedSpaces(4);
  const spaceId = "storage-users-1$space";
  spaces.add(spaceId);
  const storageCfg = {
    gatewayUrl: cloud.config.gatewayUrl,
    dataOrigin: cloud.config.dataOrigin,
    serviceAccountId: SERVICE_ACCOUNT.id,
    serviceAccountSecret: SERVICE_ACCOUNT.secret,
  };

  // Young staging object stays; space remains tracked.
  cloud.put("Attachments/v2/.staging/f1/s1", "bytes");
  assert.equal(await sweepStagingOnce({ storage: storageCfg, spaces, now: () => now + 60_000, log: () => {} }), 0);
  assert.equal(spaces.has(spaceId), true, "space with young staging object stays tracked");

  // Once expired and swept clean, the emptied space is evicted automatically.
  const deleted = await sweepStagingOnce({ storage: storageCfg, spaces, now: () => now + 2 * 60 * 60_000, log: () => {} });
  assert.ok(deleted >= 1);
  assert.equal(spaces.has(spaceId), false, "emptied space is evicted after sweep");
  assert.equal(spaces.size, 0);
});

test("DI-04: ingress privateSessions is bounded LRU and avoids unbounded growth", async t => {
  const minted: string[] = [];
  const cloud = createServer((_req, res) => res.end("ok"));
  const origin = await listenHttp(cloud);
  const config: DriveIngressConfig = {
    issuer: "https://issuer.invalid/",
    companionClientId: "client",
    introspectionClientId: "reader",
    introspectionClientSecret: "secret",
    openCloudOrigin: origin,
    openCloudTransferOrigin: origin,
    publicOrigin: "https://drive.atumplatform.com/",
    supabaseUrl: origin,
    supabaseApiKey: "public",
    authorityToken: "ingress",
    allowInsecureTransport: true,
  };
  let activeUser = "user-a";
  const ingress = createDriveIngress(config, {
    maxPrivateSessions: 2,
    mountCheck: async () => ({ subject: "owner", userId: activeUser, spaceId: "storage$personal-a" }),
    mountUserToken: async userId => {
      minted.push(userId);
      return jwtWithExp(Math.floor(Date.now() / 1000) + 600, userId);
    },
  });
  const base = await listenHttp(ingress);
  t.after(async () => {
    await Promise.all([closeHttp(ingress), closeHttp(cloud)]);
  });

  const hit = async (user: string) => {
    activeUser = user;
    const res = await fetch(`${base}dav/spaces/storage$personal-a/f`, {
      headers: { Authorization: `Bearer atd1_${"a".repeat(64)}` },
    });
    assert.equal(res.status, 200);
    await res.text();
  };

  await hit("user-a"); // miss -> cache: [a]
  await hit("user-b"); // miss -> cache: [a, b]
  await hit("user-a"); // hit (LRU touch!) -> cache: [b, a]
  await hit("user-c"); // miss -> evicts b -> cache: [a, c]
  await hit("user-a"); // hit (still cached!)
  await hit("user-b"); // miss (was evicted!)
  assert.deepEqual(minted, ["user-a", "user-b", "user-c", "user-b"]);
});

test("DI-04: SIGTERM/SIGINT graceful shutdown drains HTTP server, stops intervals, closes CS3 pool, and exits cleanly", async t => {
  const order: string[] = [];
  let releaseInFlight!: () => void;
  let serverHandlerReady!: () => void;
  const inFlightStarted = new Promise<void>(resolve => {
    serverHandlerReady = resolve;
  });

  const server = createServer((_req, res) => {
    serverHandlerReady();
    new Promise<void>(resolve => { releaseInFlight = resolve; }).then(() => {
      order.push("response_finished");
      res.writeHead(200);
      res.end("drained");
    });
  });
  const base = await listenHttp(server);
  t.after(() => closeHttp(server));

  const fakeProcess = new EventEmitter();
  const stopController = new AbortController();
  const sleepPromise = sleepAbortable(60_000, stopController.signal).then(() => order.push("sleep_aborted"));
  let exitCode: number | undefined;
  let exitDone!: () => void;
  const exited = new Promise<void>(resolve => { exitDone = resolve; });

  const controller = installShutdownHandlers({
    servers: [server],
    target: fakeProcess,
    graceMs: 5_000,
    log: () => {},
    onStop: () => {
      order.push("onStop");
      stopController.abort();
    },
    afterClose: async () => {
      order.push("afterClose");
      await closeOpenCloudPrivatePool();
    },
    exit: code => {
      exitCode = code;
      order.push("exit");
      exitDone();
    },
  });
  t.after(() => controller.uninstall());

  // Start an in-flight HTTP request before SIGTERM arrives.
  const clientReq = fetch(base);
  await inFlightStarted;

  // Deliver SIGTERM and a duplicate SIGINT (must be idempotent).
  fakeProcess.emit("SIGTERM");
  fakeProcess.emit("SIGINT");
  assert.equal(controller.isShuttingDown(), true);

  await sleepPromise;
  // Server must still be draining the active request, so afterClose has not run yet.
  assert.deepEqual(order, ["onStop", "sleep_aborted"]);

  // Let the in-flight request finish; server drains, afterClose runs, and exit(0) fires.
  releaseInFlight();
  const reply = await clientReq;
  assert.equal(reply.status, 200);
  assert.equal(await reply.text(), "drained");
  await exited;

  assert.equal(exitCode, 0);
  assert.deepEqual(order, ["onStop", "sleep_aborted", "response_finished", "afterClose", "exit"]);
  assert.equal(server.listening, false);
});
