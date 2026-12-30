// Uploads in flight, per person (UploadLedger in ingress.ts), and the anonymous /atum/open answer.
// The real ingress on a real port with stand-ins for MAS and SQL (injected), and an OpenCloud
// stand-in that holds each upload until the test lets it answer, so uploads really overlap.
// CI's drive-isolation job proves the same ledger against the real OpenCloud (live-proof.mts,
// phase `uploads`).
import assert from "node:assert/strict";
import { createServer, request as httpRequest, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { once } from "node:events";
import test, { type TestContext } from "node:test";
import { createDriveIngress, UploadLedger, type DriveIngressConfig } from "../src/ingress.ts";

const SUB_A = "01HZZZZZZZZZZZZZZZZZZZZZZA";
const SUB_B = "01HZZZZZZZZZZZZZZZZZZZZZZB";
const STORAGE = "1284d238-aa92-42ce-bdc4-0b0000009157";
const SPACE = { [SUB_A]: `${STORAGE}$aaaaaaaa-0000-4000-8000-00000000000a`, [SUB_B]: `${STORAGE}$bbbbbbbb-0000-4000-8000-00000000000b` } as Record<string, string>;

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address(); assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) { server.closeAllConnections(); server.close(); await once(server, "close"); }

interface Answer { status: number; denial: string | null; headers: IncomingMessage["headers"]; body: string }
function send(base: string, method: string, path: string, headers: Record<string, string>, body?: string): Promise<Answer> {
  const url = new URL(base);
  return new Promise((resolve, reject) => {
    const request = httpRequest({ host: url.hostname, port: url.port, method, path,
      headers: { ...headers, ...(body !== undefined ? { "content-length": String(Buffer.byteLength(body)) } : {}) } }, response => {
      let text = ""; response.on("data", chunk => { text += chunk; });
      response.on("end", () => resolve({ status: response.statusCode ?? 0, denial: (response.headers["x-atum-drive-denial"] as string | undefined) ?? null,
        headers: response.headers, body: text }));
    });
    request.on("error", reject);
    request.end(body);
  });
}

/** OpenCloud: holds every PUT, POST and COPY until released; TUS sessions at /data/<n> with offsets the test sets. */
function cloud() {
  const held: Array<{ request: IncomingMessage; response: ServerResponse }> = [];
  const seen: string[] = [];
  let sessions = 0;
  const offsets = new Map<string, number>();
  const server = createServer(async (request, response) => {
    for await (const _ of request) { /* drain */ }
    seen.push(`${request.method} ${request.url}`);
    if (["PUT", "COPY"].includes(request.method!) || (request.method === "POST" && request.headers["upload-length"] !== undefined)) {
      held.push({ request, response }); return;
    }
    if (request.method === "PATCH" || request.method === "HEAD") {
      const path = new URL(request.url!, "http://x").pathname;
      response.writeHead(204, { "upload-offset": String(offsets.get(path) ?? 0), "tus-resumable": "1.0.0" }); response.end(); return;
    }
    response.writeHead(207); response.end("ok");
  });
  const release = () => {
    for (const { request, response } of held.splice(0)) {
      if (request.method === "POST") {
        sessions += 1;
        response.writeHead(201, { location: `http://127.0.0.1:9140/data/session-${sessions}`, "tus-resumable": "1.0.0" }); response.end();
      } else { response.writeHead(201); response.end(); }
    }
  };
  return { server, held, seen, release, offsets };
}

async function setup(t: TestContext, options: { budget?: number; now?: () => number; allowedSubjects?: ReadonlySet<string> } = {}) {
  const opencloud = cloud();
  const cloudUrl = await listen(opencloud.server);
  const logs: string[] = [];
  const uploads = new UploadLedger(options.budget ?? 1000, options.now ?? Date.now);
  const config: DriveIngressConfig = { issuer: "https://mas.test/", companionClientId: "01JDRVCMPNXQ7R8S9T0V2W3X4Y", introspectionClientId: "reader",
    introspectionClientSecret: "fixture", openCloudOrigin: cloudUrl, publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: "https://sql.test/", supabaseApiKey: "public", authorityToken: "narrow", allowInsecureTransport: true,
    ...(options.allowedSubjects ? { allowedSubjects: options.allowedSubjects } : {}) };
  let checks = 0;
  const ingress = createDriveIngress(config, {
    introspect: async token => { checks += 1; return token === "token-b" ? SUB_B : SUB_A; },
    subjectCheck: async (_issuer, subject) => ({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE[subject] }),
    uploads, log: line => logs.push(line),
  });
  const url = await listen(ingress);
  t.after(async () => { opencloud.release(); await Promise.all([close(ingress), close(opencloud.server)]); });
  const as = (who: "a" | "b") => ({ Authorization: `Bearer token-${who}` });
  const until = async (count: number) => { while (opencloud.held.length < count) await new Promise(resolve => setTimeout(resolve, 5)); };
  return { url, opencloud, uploads, logs, as, until, checks: () => checks };
}

test("parallel uploads past one quota's worth answer 429 too_many_uploads; finishing frees the room", async t => {
  const s = await setup(t);
  const put = (name: string, bytes: number) => send(s.url, "PUT", `/dav/spaces/${SPACE[SUB_A]}/${name}`, s.as("a"), "x".repeat(bytes));
  const first = put("one.bin", 400), second = put("two.bin", 400);
  await s.until(2);
  assert.equal(s.uploads.reserved(SUB_A), 800);
  // 800 + 400 passes the 1000-byte budget: refused at once, before OpenCloud.
  const third = await put("three.bin", 400);
  assert.equal(third.status, 429); assert.equal(third.denial, "too_many_uploads"); assert.equal(third.headers["retry-after"], "30");
  assert.equal(s.opencloud.seen.filter(line => line.startsWith("PUT")).length, 2);
  // Another person's budget is their own.
  const other = send(s.url, "PUT", `/dav/spaces/${SPACE[SUB_B]}/b.bin`, s.as("b"), "x".repeat(400));
  await s.until(3);
  s.opencloud.release();
  assert.deepEqual([(await first).status, (await second).status, (await other).status], [201, 201, 201]);
  assert.equal(s.uploads.reserved(SUB_A), 0);
  const again = put("three.bin", 400); await s.until(1); s.opencloud.release();
  assert.equal((await again).status, 201);
  assert.ok(s.logs.includes("drive_ingress_refused status=429 reason=too_many_uploads method=PUT route=dav"));
  assert.ok(s.logs.every(line => !line.includes(SUB_A) && !line.includes(STORAGE) && !line.includes("token")), "log lines name no ID or token");
});

test("one upload is admitted alone whatever its size (OpenCloud's quota judges it), and while only a little is in flight", async t => {
  const s = await setup(t, { budget: 6400 });
  // A 5-byte TUS upload left open (100 bytes is the 1/64 slack): a 10 000-byte PUT still starts.
  const create = send(s.url, "POST", `/dav/spaces/${SPACE[SUB_A]}/`, { ...s.as("a"), "Tus-Resumable": "1.0.0", "Upload-Length": "5" });
  await s.until(1); s.opencloud.release(); assert.equal((await create).status, 201);
  assert.equal(s.uploads.reserved(SUB_A), 5);
  const big = send(s.url, "PUT", `/dav/spaces/${SPACE[SUB_A]}/big.bin`, s.as("a"), "x".repeat(10_000));
  await s.until(1);
  // But nothing more beside it.
  const more = await send(s.url, "PUT", `/dav/spaces/${SPACE[SUB_A]}/more.bin`, s.as("a"), "x");
  assert.equal(more.status, 429);
  s.opencloud.release(); assert.equal((await big).status, 201);
  assert.equal(s.uploads.reserved(SUB_A), 5);
});

test("a TUS upload holds its Upload-Length from creation until it finishes; unknown and idle transfers answer 404", async t => {
  let now = 1_000_000;
  const s = await setup(t, { now: () => now });
  const create = (length: number) => send(s.url, "POST", `/dav/spaces/${SPACE[SUB_A]}/`, { ...s.as("a"), "Tus-Resumable": "1.0.0", "Upload-Length": String(length) });
  const pending = create(600); await s.until(1); s.opencloud.release();
  const created = await pending;
  assert.equal(created.status, 201); assert.equal(created.headers.location, "https://drive.test/data/session-1");
  assert.equal(s.uploads.reserved(SUB_A), 600);
  // Another TUS upload that would pass the budget is refused at its creation.
  const refused = await create(600);
  assert.equal(refused.status, 429); assert.equal(refused.denial, "too_many_uploads");
  // Partway: still held. B can't touch A's transfer; an unknown transfer never reaches OpenCloud.
  s.opencloud.offsets.set("/data/session-1", 300);
  const patch = (who: "a" | "b", path: string) => send(s.url, "PATCH", path, { ...s.as(who), "Tus-Resumable": "1.0.0", "Upload-Offset": "0",
    "Content-Type": "application/offset+octet-stream" }, "x".repeat(300));
  assert.equal((await patch("a", "/data/session-1")).status, 204);
  assert.equal(s.uploads.reserved(SUB_A), 600);
  const before = s.opencloud.seen.length;
  for (const [who, path] of [["b", "/data/session-1"], ["a", "/data/session-99"], ["a", "/data/eyJhbGciOiJQUzI1NiJ9.transfer.signature"]] as const) {
    const answer = await patch(who, path);
    assert.equal(answer.status, 404, `${who} ${path}`); assert.equal(answer.denial, "upload_not_found");
  }
  assert.equal((await send(s.url, "HEAD", "/data/session-99", s.as("a"))).status, 404);
  assert.equal(s.opencloud.seen.length, before, "unknown transfers stop at the ingress");
  // Finished (OpenCloud's Upload-Offset reaches the Upload-Length): the room is free again.
  s.opencloud.offsets.set("/data/session-1", 600);
  assert.equal((await patch("a", "/data/session-1")).status, 204);
  assert.equal(s.uploads.reserved(SUB_A), 0);
  assert.equal((await patch("a", "/data/session-1")).status, 404, "a finished transfer is no longer the ingress's to carry");
  // An upload left idle for over an hour is let go, and can't be finished later.
  const idle = create(600); await s.until(1); s.opencloud.release(); await idle;
  assert.equal(s.uploads.reserved(SUB_A), 600);
  now += 3_600_001;
  assert.equal(s.uploads.reserved(SUB_A), 0);
  assert.equal((await patch("a", "/data/session-2")).status, 404);
});

test("one server-side COPY at a time per person", async t => {
  const s = await setup(t);
  const copy = (name: string) => send(s.url, "COPY", `/dav/spaces/${SPACE[SUB_A]}/source.bin`, { ...s.as("a"),
    Destination: `https://drive.test/dav/spaces/${SPACE[SUB_A]}/${name}` });
  const first = copy("one.bin"); await s.until(1);
  const second = await copy("two.bin");
  assert.equal(second.status, 429); assert.equal(second.denial, "too_many_uploads");
  s.opencloud.release(); assert.equal((await first).status, 201);
  const third = copy("three.bin"); await s.until(1); s.opencloud.release();
  assert.equal((await third).status, 201);
});

test("/atum/open says whether Drive is open to every account, anonymously, and nothing else", async t => {
  for (const [allowedSubjects, open] of [[undefined, true], [new Set([SUB_A]), false]] as const) {
    const s = await setup(t, allowedSubjects ? { allowedSubjects } : {});
    const answer = await send(s.url, "GET", "/atum/open", {});
    assert.equal(answer.status, 200); assert.deepEqual(JSON.parse(answer.body), { open });
    assert.equal(answer.headers["cache-control"], "no-store"); assert.equal(answer.headers["content-type"], "application/json");
    // A credential changes nothing and is never read; nothing reaches MAS, SQL or OpenCloud.
    assert.deepEqual(JSON.parse((await send(s.url, "GET", "/atum/open", s.as("a"))).body), { open });
    assert.equal((await send(s.url, "HEAD", "/atum/open", {})).status, 200);
    const post = await send(s.url, "POST", "/atum/open", {}, "{}");
    assert.equal(post.status, 403); assert.equal(post.denial, "route_not_allowed");
    assert.equal(s.checks(), 0); assert.deepEqual(s.opencloud.seen, []);
  }
});
