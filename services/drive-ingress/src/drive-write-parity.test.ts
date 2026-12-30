// §9 Golden-Response Parity Suite:
// Replays a fixed set of existing v1.0.12 & Desktop requests across all three
// drive-write modes (`absent`, `off`, `on`) AND with the write SQL store completely
// unreachable, asserting byte-identical status, headers, and bodies on every existing
// route and zero SQL write-store lookups for any non-drive-write request.
import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer, request as httpRequest, type IncomingMessage, type Server } from "node:http";
import test, { type TestContext } from "node:test";
import { createDriveWriteEngine } from "./drive-write.ts";
import type { DriveWriteStore } from "./drive-write-types.ts";
import { createDriveIngress, UploadLedger, type DriveIngressConfig } from "./ingress.ts";

const SUB_A = "01HZZZZZZZZZZZZZZZZZZZZZZA";
const SUB_B = "01HZZZZZZZZZZZZZZZZZZZZZZB";
const STORAGE = "1284d238-aa92-42ce-bdc4-0b0000009157";
const SPACE_A = `${STORAGE}$aaaaaaaa-0000-4000-8000-00000000000a`;
const SPACE_B = `${STORAGE}$bbbbbbbb-0000-4000-8000-00000000000b`;
const ROOT_A = `${SPACE_A}!aaaaaaaa-0000-4000-8000-00000000000a`;

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const addr = server.address();
  assert.ok(addr && typeof addr !== "string");
  return `http://127.0.0.1:${addr.port}/`;
}

async function close(server: Server): Promise<void> {
  server.closeAllConnections();
  server.close();
  await once(server, "close");
}

interface GoldenSnapshot {
  name: string;
  status: number;
  headers: Record<string, string>;
  body: string;
}

const COMPARED_HEADERS = [
  "content-type",
  "content-length",
  "cache-control",
  "x-atum-drive-denial",
  "etag",
  "location",
  "tus-resumable",
  "upload-offset",
  "content-range",
  "accept-ranges",
];

function send(
  base: string,
  method: string,
  path: string,
  headers: Record<string, string>,
  body?: string,
): Promise<{ status: number; headers: IncomingMessage["headers"]; body: string }> {
  const url = new URL(base);
  const reqHeaders = { ...headers, ...(body !== undefined ? { "content-length": String(Buffer.byteLength(body)) } : {}) };
  return new Promise((resolve, reject) => {
    const req = httpRequest({ host: url.hostname, port: url.port, method, path, headers: reqHeaders }, res => {
      const chunks: Buffer[] = [];
      res.on("data", c => chunks.push(Buffer.from(c)));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, headers: res.headers, body: Buffer.concat(chunks).toString("utf8") }));
    });
    req.on("error", reject);
    req.end(body);
  });
}

function normalize(name: string, reply: { status: number; headers: IncomingMessage["headers"]; body: string }): GoldenSnapshot {
  const headers: Record<string, string> = {};
  for (const key of COMPARED_HEADERS) {
    const val = reply.headers[key];
    if (val !== undefined) headers[key] = Array.isArray(val) ? val.join(", ") : val;
  }
  return { name, status: reply.status, headers, body: reply.body };
}

function createFakeOpenCloud() {
  let tusSeq = 0;
  return createServer(async (req, res) => {
    const chunks: Buffer[] = [];
    for await (const c of req) chunks.push(Buffer.from(c));
    const url = req.url ?? "/";
    if (req.method === "GET" && url === "/graph/v1.0/me/drives") {
      const json = JSON.stringify({ value: [{ id: SPACE_A, driveType: "personal", name: "Personal" }] });
      res.writeHead(200, { "content-type": "application/json", "content-length": String(Buffer.byteLength(json)) });
      res.end(json);
      return;
    }
    if (req.method === "GET" && url === `/graph/v1.0/drives/${SPACE_A}/items/${ROOT_A}/children`) {
      const json = JSON.stringify({
        value: [
          { id: `${SPACE_A}!11111111-1111-4111-8111-111111111111`, name: "Welcome.pdf", eTag: `"v1-etag"`, size: 11 },
        ],
      });
      res.writeHead(200, { "content-type": "application/json", "content-length": String(Buffer.byteLength(json)) });
      res.end(json);
      return;
    }
    if (req.method === "GET" && url === `/dav/spaces/${SPACE_A}/Welcome.pdf`) {
      const bytes = "HELLO-DRIVE";
      if (req.headers.range === "bytes=0-4") {
        res.writeHead(206, {
          "content-type": "application/pdf",
          etag: `"v1-etag"`,
          "accept-ranges": "bytes",
          "content-range": "bytes 0-4/11",
          "content-length": "5",
        });
        res.end(bytes.slice(0, 5));
        return;
      }
      res.writeHead(200, {
        "content-type": "application/pdf",
        etag: `"v1-etag"`,
        "accept-ranges": "bytes",
        "content-length": String(bytes.length),
      });
      res.end(bytes);
      return;
    }
    if (req.method === "PUT" && url === `/dav/spaces/${SPACE_A}/desktop-put.txt`) {
      res.writeHead(201, { etag: `"put-etag-1"` });
      res.end();
      return;
    }
    if (req.method === "POST" && url === `/dav/spaces/${SPACE_A}/` && req.headers["upload-length"] !== undefined) {
      tusSeq += 1;
      res.writeHead(201, {
        location: `http://127.0.0.1:9140/data/tus-golden-${tusSeq}`,
        "tus-resumable": "1.0.0",
      });
      res.end();
      return;
    }
    if (req.method === "PATCH" && url.startsWith("/data/tus-golden-")) {
      const off = Number(req.headers["upload-offset"] ?? "0");
      const len = Buffer.concat(chunks).byteLength;
      res.writeHead(204, { "tus-resumable": "1.0.0", "upload-offset": String(off + len) });
      res.end();
      return;
    }
    if (req.method === "GET" && url === `/dav/spaces/${SPACE_B}/b-note.txt`) {
      res.writeHead(200, { "content-type": "text/plain", etag: `"b-etag"`, "content-length": "6" });
      res.end("B-ONLY");
      return;
    }
    res.writeHead(404);
    res.end();
  });
}

function makeUnreachableStore(counter: { calls: number }): DriveWriteStore {
  const fail = async (): Promise<never> => {
    counter.calls += 1;
    throw new Error("sql_write_store_unreachable");
  };
  return {
    open: fail,
    claim: fail,
    invalidateUnclaimed: fail,
    advance: fail,
    settle: fail,
    read: fail,
    reap: fail,
    liveReservations: fail,
  };
}

function makeHealthyEmptyStore(counter: { calls: number }): DriveWriteStore {
  return {
    async open() { counter.calls += 1; throw new Error("unexpected"); },
    async claim() { counter.calls += 1; throw new Error("unexpected"); },
    async invalidateUnclaimed() { counter.calls += 1; throw new Error("unexpected"); },
    async advance() { counter.calls += 1; throw new Error("unexpected"); },
    async settle() { counter.calls += 1; throw new Error("unexpected"); },
    async read() { counter.calls += 1; return null; },
    async reap() { return { released: [] }; },
    async liveReservations() { return []; },
  };
}

type ParityMode = "absent" | "off" | "on" | "on_store_unreachable";

async function runGoldenSuite(t: TestContext, mode: ParityMode): Promise<{ snapshots: GoldenSnapshot[]; storeCalls: number; capStatus: number; capRollout: string | null }> {
  const cloud = createFakeOpenCloud();
  const cloudUrl = await listen(cloud);
  const uploads = new UploadLedger(100 * 1024 * 1024);
  const config: DriveIngressConfig = {
    issuer: "https://mas.test/",
    companionClientId: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
    introspectionClientId: "reader",
    introspectionClientSecret: "fixture",
    openCloudOrigin: cloudUrl,
    publicOrigin: "https://drive.test/",
    openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: "https://sql.test/",
    supabaseApiKey: "public",
    authorityToken: "narrow",
    allowInsecureTransport: true,
  };

  const storeCounter = { calls: 0 };
  const driveWrite =
    mode === "absent"
      ? undefined
      : createDriveWriteEngine({
          config,
          store: mode === "on_store_unreachable" ? makeUnreachableStore(storeCounter) : makeHealthyEmptyStore(storeCounter),
          uploads,
          enabled: mode === "on" || mode === "on_store_unreachable",
          grants: new Set(["upload", "document", "spreadsheet", "folder"]),
          deferSnapshotLoad: mode === "on_store_unreachable",
        });

  const ingress = createDriveIngress(config, {
    introspect: async token => (token === "token-b" ? SUB_B : SUB_A),
    subjectCheck: async (_issuer, subject) => ({
      known: true,
      kind: "human",
      state: "active",
      boundAsAgent: false,
      mappingState: "active",
      personalSpaceId: subject === SUB_B ? SPACE_B : SPACE_A,
    }),
    uploads,
    ...(driveWrite ? { driveWrite } : {}),
    log: () => {},
  });
  const url = await listen(ingress);
  t.after(async () => {
    await Promise.all([close(ingress), close(cloud)]);
  });

  const authA = { Authorization: "Bearer token-a" };
  const authB = { Authorization: "Bearer token-b" };
  const snapshots: GoldenSnapshot[] = [];

  // 1. Unknown /data handle (PATCH & HEAD) -> 404 upload_not_found, zero SQL calls
  snapshots.push(
    normalize(
      "unknown_data_patch",
      await send(url, "PATCH", "/data/unknown-handle-xyz", { ...authA, "Tus-Resumable": "1.0.0", "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream" }, "abc"),
    ),
  );
  snapshots.push(normalize("unknown_data_head", await send(url, "HEAD", "/data/unknown-handle-xyz", authA)));

  // 2. Ordinary Desktop PUT
  snapshots.push(normalize("desktop_put", await send(url, "PUT", `/dav/spaces/${SPACE_A}/desktop-put.txt`, authA, "desktop-bytes")));

  // 3. Ordinary Desktop TUS create + PATCH
  const tusCreate = await send(url, "POST", `/dav/spaces/${SPACE_A}/`, { ...authA, "Tus-Resumable": "1.0.0", "Upload-Length": "5" });
  snapshots.push(normalize("desktop_tus_create", tusCreate));
  const tusPath = new URL(String(tusCreate.headers.location)).pathname;
  snapshots.push(
    normalize(
      "desktop_tus_patch",
      await send(url, "PATCH", tusPath, { ...authA, "Tus-Resumable": "1.0.0", "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream" }, "12345"),
    ),
  );

  // 4. v1.0.12 Graph drives & children listing
  snapshots.push(normalize("v1012_drives", await send(url, "GET", "/graph/v1.0/me/drives", authA)));
  snapshots.push(normalize("v1012_children", await send(url, "GET", `/graph/v1.0/drives/${SPACE_A}/items/${ROOT_A}/children`, authA)));

  // 5. v1.0.12 full & ranged WebDAV download
  snapshots.push(normalize("v1012_download_full", await send(url, "GET", `/dav/spaces/${SPACE_A}/Welcome.pdf`, authA)));
  snapshots.push(normalize("v1012_download_range", await send(url, "GET", `/dav/spaces/${SPACE_A}/Welcome.pdf`, { ...authA, Range: "bytes=0-4" })));

  // 6. Switched accounts (B reads own space; B refused on A's space)
  snapshots.push(normalize("account_b_own_read", await send(url, "GET", `/dav/spaces/${SPACE_B}/b-note.txt`, authB)));
  snapshots.push(normalize("account_b_cross_space_denied", await send(url, "GET", `/dav/spaces/${SPACE_A}/Welcome.pdf`, authB)));

  // Record store calls BEFORE probing the new capability route: MUST be strictly 0!
  const storeCalls = storeCounter.calls;

  // Probe capability route to verify mode semantics
  const cap = await send(url, "GET", "/atum/drive-write/v1/capability", authA);
  const capRollout = cap.status === 200 ? (JSON.parse(cap.body).rollout as string) : null;

  return { snapshots, storeCalls, capStatus: cap.status, capRollout };
}

test("§9 Golden-Response Parity Suite: absent, off, on, and on+store-unreachable modes are byte-identical for all existing v1.0.12 & Desktop requests", async t => {
  const absent = await runGoldenSuite(t, "absent");
  const off = await runGoldenSuite(t, "off");
  const on = await runGoldenSuite(t, "on");
  const onDown = await runGoldenSuite(t, "on_store_unreachable");

  assert.deepEqual(off.snapshots, absent.snapshots, "mode `off` must be byte-identical to `absent`");
  assert.deepEqual(on.snapshots, absent.snapshots, "mode `on` must be byte-identical to `absent`");
  assert.deepEqual(onDown.snapshots, absent.snapshots, "mode `on` with unreachable SQL write store must be byte-identical to `absent`");

  assert.equal(off.storeCalls, 0, "existing routes must make zero SQL write-store calls in off mode");
  assert.equal(on.storeCalls, 0, "existing routes must make zero SQL write-store calls in on mode");
  assert.equal(onDown.storeCalls, 0, "existing routes must make zero SQL write-store calls even when write store is down");

  // Confirm mode differentiation on `/atum/drive-write/v1/capability`
  assert.equal(absent.capStatus, 403, "absent mode returns 403 route_not_allowed");
  assert.equal(off.capStatus, 200);
  assert.equal(off.capRollout, "off");
  assert.equal(on.capStatus, 200);
  assert.equal(on.capRollout, "on");
});
