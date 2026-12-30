// Uploads whose transfer lease must be renewed before forwarding (the first SQL/mount check is
// older than the 4 s lease by the time the request reaches the proxy). Bytes that the client
// sends while that renewal is pending must reach OpenCloud exactly, once, and only after the
// renewal allows it: no lost prefix, no empty object, no early origin contact, no weakened denial.
// Real ingress, real Node HTTP client/servers on 127.0.0.1, real 4 s lease (no clock tricks).
import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer, request as httpRequest, type ClientRequest, type IncomingMessage, type Server } from "node:http";
import test from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { createDriveIngress, UploadLedger, type DriveIngressConfig, type IngressFacts } from "../src/ingress.ts";

const SUBJECT = "01HZZZZZZZZZZZZZZZZZZZZZZA";
const SPACE = "space-a";
const MOUNT_TOKEN = `atd1_${"a".repeat(64)}`;
const DAV = `/dav/spaces/${SPACE}/test.bin`;
const TUS = "/data/session-a";
const FACTS: IngressFacts = { known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE };
const SUSPENDED: IngressFacts = { ...FACTS, state: "suspended" };
// Deterministic binary input (every byte value occurs), split at an odd offset.
const DATA = Buffer.alloc(131101);
for (let i = 0; i < DATA.length; i++) DATA[i] = (i * 53 + (i >>> 8) * 37 + (i >>> 16) * 11) & 255;
const PREFIX = DATA.subarray(0, 8197);
const SUFFIX = DATA.subarray(PREFIX.length);
const STALE_MS = 4150;

type Route = "mount" | "ordinary" | "tus";
type Framing = "fixed" | "chunked";
type Scenario = "fresh" | "split" | "early" | "deny" | "late" | "cancel" | "revoke" | "get" | "head";

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address(); assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}
async function until(predicate: () => boolean, label: string, timeout = 3000) {
  const start = performance.now();
  while (!predicate()) {
    if (performance.now() - start > timeout) throw new Error(`timeout waiting for ${label}`);
    await sleep(5);
  }
}

async function run(route: Route, framing: Framing, scenario: Scenario) {
  const mount = route === "mount", patch = route === "tus", fixed = framing === "fixed";
  const fresh = scenario === "fresh", download = scenario === "get" || scenario === "head";
  const servers: Server[] = [];
  let setup = patch, checks = 0, recheckPending = false, revoked = false;
  let release!: () => void; const held = new Promise<void>(resolve => { release = resolve; });
  // One authority answer per call: the first is the request's initial check, the second the
  // renewal the proxy needs before forwarding, the third the periodic mid-transfer recheck.
  const decide = async (): Promise<boolean> => {
    if (setup) return true;
    const n = ++checks;
    if (n === 1) { if (!mount && !fresh) await sleep(STALE_MS); return true; }
    if (n === 2) {
      recheckPending = true;
      if (!download) await held;
      return scenario !== "deny";
    }
    revoked = true;
    return scenario !== "revoke";
  };

  const origin = { started: 0, checksAtStart: -1, chunks: [] as Buffer[], ended: false, closed: false,
    length: undefined as string | undefined, encoding: undefined as string | undefined, privateOrigin: false, method: "" };
  const upstream = (privateOrigin: boolean) => createServer((req, res) => {
    if (setup) {
      assert.equal(req.method, "POST"); assert.equal(req.headers["upload-length"], String(DATA.length));
      req.resume(); req.once("end", () => { res.writeHead(201, { location: TUS, "upload-offset": "0", "tus-resumable": "1.0.0" }); res.end(); });
      return;
    }
    origin.started++; origin.checksAtStart = checks; origin.privateOrigin = privateOrigin; origin.method = req.method ?? "";
    origin.length = req.headers["content-length"]; origin.encoding = req.headers["transfer-encoding"];
    if (download) { res.writeHead(200, { "content-type": "application/octet-stream", "content-length": String(DATA.length) }); res.end(req.method === "HEAD" ? undefined : DATA); return; }
    req.on("data", (chunk: Buffer) => origin.chunks.push(chunk));
    req.on("error", () => {});
    req.on("close", () => { origin.closed = true; });
    req.on("end", () => {
      origin.ended = true;
      const bytes = Buffer.concat(origin.chunks).length;
      res.writeHead(patch ? 204 : 201, patch ? { "upload-offset": String(bytes) } : {}); res.end();
    });
  });
  const cloudServer = upstream(false), transferServer = upstream(true);
  const cloudOrigin = await listen(cloudServer), transferOrigin = await listen(transferServer);
  servers.push(cloudServer, transferServer);

  const config: DriveIngressConfig = { issuer: "https://mas.test/", companionClientId: "fixture", introspectionClientId: "reader",
    introspectionClientSecret: "fixture", openCloudOrigin: cloudOrigin, publicOrigin: "https://drive.test/",
    openCloudTransferOrigin: transferOrigin, supabaseUrl: "https://sql.test/", supabaseApiKey: "public", authorityToken: "narrow",
    allowInsecureTransport: true };
  const uploads = new UploadLedger(DATA.length * 2);
  const ingress = createDriveIngress(config, {
    uploads, log: () => {},
    introspect: async () => SUBJECT,
    subjectCheck: async () => (await decide()) ? FACTS : SUSPENDED,
    mountCheck: async () => (await decide()) ? { subject: SUBJECT, userId: "person-a", spaceId: SPACE } : null,
    mountUserToken: async () => { if (!fresh) await sleep(STALE_MS); return "private-fixture"; },
  });
  let incoming: IncomingMessage | undefined, ingressClosed = false;
  ingress.on("request", (req: IncomingMessage, res) => {
    if (setup) return;
    incoming = req; res.once("close", () => { ingressClosed = true; });
    req.on("error", () => {});
  });
  const base = await listen(ingress);
  servers.push(ingress);
  const auth = { authorization: `Bearer ${mount ? MOUNT_TOKEN : "synthetic"}` };
  let client: ClientRequest | undefined;
  try {
    if (patch) {
      const created = await fetch(new URL(DAV, base), { method: "POST", headers: { ...auth, "upload-length": String(DATA.length), "tus-resumable": "1.0.0" } });
      assert.equal(created.status, 201); await created.arrayBuffer();
      assert.equal(created.headers.get("location"), `https://drive.test${TUS}`);
      setup = false;
    }
    const method = download ? scenario.toUpperCase() : patch ? "PATCH" : "PUT";
    const headers: Record<string, string | number> = { ...auth };
    if (!download) {
      if (fixed) headers["content-length"] = DATA.length; else headers["transfer-encoding"] = "chunked";
      if (patch) Object.assign(headers, { "upload-offset": "0", "tus-resumable": "1.0.0", "content-type": "application/offset+octet-stream" });
    }
    const answer = new Promise<{ status: number | string; reason?: string; body: Buffer }>(resolve => {
      client = httpRequest(new URL(patch ? TUS : DAV, base), { agent: false, method, headers }, res => {
        const parts: Buffer[] = [];
        res.on("data", (part: Buffer) => parts.push(part));
        res.once("end", () => resolve({ status: res.statusCode!, reason: res.headers["x-atum-drive-denial"] as string | undefined, body: Buffer.concat(parts) }));
        res.once("error", () => resolve({ status: "response_error", body: Buffer.alloc(0) }));
      });
      client.on("error", (error: NodeJS.ErrnoException) => resolve({ status: error.code ?? "error", body: Buffer.alloc(0) }));
    });
    client!.flushHeaders();
    if (download) client!.end();
    if (fresh || scenario === "early") client!.end(DATA);
    if (!fresh && !download) {
      await until(() => recheckPending, "renewal", STALE_MS + 3000);
      assert.equal(origin.started, 0, "no origin contact before the renewal answers");
      if (scenario !== "revoke" && scenario !== "early") {
        const before = incoming!.socket.bytesRead;
        client!.write(PREFIX);
        await until(() => incoming!.socket.bytesRead >= before + PREFIX.length, "prefix at ingress");
      }
      await sleep(75);
      assert.equal(origin.started, 0, "bytes waiting for authorization are not forwarded");
      if (scenario === "cancel") { client!.destroy(); await until(() => ingressClosed, "cancel at ingress"); }
      if (scenario === "late") await sleep(4100);
      release();
      if (scenario === "revoke") {
        client!.write(PREFIX);
        await until(() => Buffer.concat(origin.chunks).length === PREFIX.length, "origin receives prefix");
        await until(() => revoked, "mid-transfer recheck", 3500);
      } else if (scenario === "split") {
        await sleep(100);
        client!.end(SUFFIX);
      }
    }
    if (scenario === "cancel") { await sleep(200); return { route, framing, scenario, origin }; }
    const result = await Promise.race([answer, sleep(6000).then(() => { throw new Error("no client answer"); })]);
    if (origin.started) await until(() => origin.closed || download, "origin closed");
    return { route, framing, scenario, origin, result, received: Buffer.concat(origin.chunks), reserved: uploads.reserved(SUBJECT) };
  } finally {
    release(); client?.destroy();
    for (const server of servers) { server.closeAllConnections(); server.close(); }
  }
}

function expectExact(outcome: Awaited<ReturnType<typeof run>>) {
  const { route, framing, origin } = outcome;
  const label = `${route}/${framing}/${outcome.scenario}`;
  assert.ok(outcome.result, label);
  assert.equal(outcome.result.status, route === "tus" ? 204 : 201, label);
  assert.equal(origin.started, 1, label);
  assert.equal(origin.privateOrigin, route === "mount", label);
  assert.ok(origin.ended, label);
  assert.equal(outcome.received!.length, DATA.length, `${label}: byte count`);
  assert.ok(outcome.received!.equals(DATA), `${label}: exact bytes`);
  if (framing === "fixed") assert.equal(origin.length, String(DATA.length), `${label}: Content-Length preserved`);
  else assert.equal(origin.length, undefined, label);
  // A finished PUT releases its reservation; a TUS upload at its declared length ends its session.
  assert.equal(outcome.reserved, 0, label);
}

const ROUTES: Route[] = ["mount", "ordinary", "tus"];
const FRAMINGS: Framing[] = ["fixed", "chunked"];

test("a renewed lease forwards the whole body, including bytes sent while authorization was pending", { timeout: 30000, concurrency: true }, async t => {
  for (const route of ROUTES) for (const framing of FRAMINGS) for (const scenario of ["fresh", "split", "early"] as const)
    void t.test(`${route} ${framing} ${scenario}`, async () => {
      const outcome = await run(route, framing, scenario);
      expectExact(outcome);
      // Authorized first: a fresh grant needs one check, a stale one its renewal as well.
      assert.equal(outcome.origin.checksAtStart, scenario === "fresh" ? 1 : 2);
    });
});

test("delayed authorization still refuses, cancels and revokes without forwarding unauthorized bytes", { timeout: 30000, concurrency: true }, async t => {
  for (const route of ROUTES) {
    void t.test(`${route} renewal denied`, async () => {
      const outcome = await run(route, "chunked", "deny");
      assert.deepEqual([outcome.result!.status, outcome.result!.reason], [403, "suspended"]);
      assert.equal(outcome.origin.started, 0);
    });
    void t.test(`${route} grant answered after its own lease`, async () => {
      const outcome = await run(route, "chunked", "late");
      // A slow authority is unavailable, not a suspension; either way nothing is forwarded.
      assert.deepEqual([outcome.result!.status, outcome.result!.reason], [503, "provider_unavailable"]);
      assert.equal(outcome.origin.started, 0);
    });
    void t.test(`${route} client cancels while authorization is pending`, async () => {
      const outcome = await run(route, "fixed", "cancel");
      assert.equal(outcome.origin.started, 0);
    });
    void t.test(`${route} revoked mid-transfer`, async () => {
      const outcome = await run(route, "chunked", "revoke");
      assert.equal(outcome.result!.status, 503);
      assert.equal(outcome.origin.started, 1);
      assert.ok(!outcome.origin.ended, "the upstream body is aborted, never completed");
      assert.ok(outcome.received!.equals(PREFIX), "only bytes sent before revocation arrive");
    });
  }
});

test("GET and HEAD keep working after a renewed lease", { timeout: 30000, concurrency: true }, async t => {
  for (const route of ["mount", "ordinary"] as const) for (const scenario of ["get", "head"] as const)
    void t.test(`${route} ${scenario}`, async () => {
      const outcome = await run(route, "chunked", scenario);
      assert.equal(outcome.result!.status, 200);
      assert.equal(outcome.origin.method, scenario.toUpperCase());
      assert.equal(outcome.origin.checksAtStart, 2);
      if (scenario === "get") assert.ok(outcome.result!.body.equals(DATA));
      else assert.equal(outcome.result!.body.length, 0);
    });
});
