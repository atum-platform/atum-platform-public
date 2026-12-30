// An upload the ingress refuses part-way (the upstream failed, the person was revoked, or the
// request was refused before forwarding) leaves the rest of its body unread. The refusal must
// reach the client, the connection must not wedge waiting for bytes no one reads, and a pooled
// client's next request must succeed. Closing at once loses the refusal to a TCP reset while a
// fast client is still sending, so the ingress answers first and discards the rest within a
// bounded budget (1 s, 8 MiB) before closing. Real ingress, real Node clients and servers on
// 127.0.0.1 only; no fakes of Node's HTTP stack.
import assert from "node:assert/strict";
import { once } from "node:events";
import { Agent, createServer, request as httpRequest, type IncomingMessage, type Server } from "node:http";
import { connect, type Socket } from "node:net";
import test from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { createDriveIngress, UploadLedger, type DriveIngressConfig, type IngressFacts } from "../src/ingress.ts";

const SUBJECT = "01HZZZZZZZZZZZZZZZZZZZZZZA";
const SPACE = "space-a";
const MOUNT_TOKEN = `atd1_${"a".repeat(64)}`;
const FACTS: IngressFacts = { known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE };
const SUSPENDED: IngressFacts = { ...FACTS, state: "suspended" };
const PREFIX = 8197;
const MIB = 1024 * 1024;
const BUDGET_BYTES = 8 * MIB;
const BUDGET_MS = 1000;
const FOLLOWUP = Buffer.from("follow-up-ok-bytes-2026");
const dav = (file: string) => `/dav/spaces/${SPACE}/${file}`;

type Route = "ordinary" | "mount" | "tus";
type Cause = "reset" | "revoke" | "consume-reset";

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address(); assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}
async function until(predicate: () => boolean, label: string, timeout = 4000) {
  const start = performance.now();
  while (!predicate()) {
    if (performance.now() - start > timeout) throw new Error(`timeout waiting for ${label}`);
    await sleep(5);
  }
}

/** One ingress in front of a stand-in OpenCloud whose first upload fails as `cause` says. */
async function harness(t: { after(fn: () => unknown): void }, cause: Cause = "reset") {
  let sessions = 0, revoked = false;
  const origin = { aborted: 0, abortedBytes: 0, published: 0, followup: undefined as Buffer | undefined };
  const upstream = createServer((req, res) => {
    if (req.method === "POST") {
      req.resume(); req.once("end", () => { res.writeHead(201, { location: `/data/session-${++sessions}`, "tus-resumable": "1.0.0" }); res.end(); });
      return;
    }
    const parts: Buffer[] = [];
    if (req.url?.endsWith("/followup.bin")) {
      req.on("data", (part: Buffer) => parts.push(part));
      req.once("end", () => { origin.followup = Buffer.concat(parts); res.writeHead(201); res.end(); });
      return;
    }
    if (req.method === "GET" || req.method === "HEAD") { res.writeHead(200, { "content-length": "2" }); res.end(req.method === "GET" ? "ok" : undefined); return; }
    origin.aborted++;
    req.on("error", () => {});
    req.on("data", (part: Buffer) => {
      origin.abortedBytes += part.length;
      if (origin.abortedBytes < PREFIX) return;
      // Revoked: the origin stops reading, so the rest waits at the ingress for the recheck.
      if (cause === "revoke") { revoked = true; req.pause(); }
      if (cause === "reset") req.socket.destroy();
    });
    req.once("end", () => {
      if (cause === "consume-reset") { req.socket.destroy(); return; }
      // Never reached for an interrupted upload: a truncated object would be published here.
      origin.published++; res.writeHead(201); res.end();
    });
  });
  const cloud = await listen(upstream);
  const config: DriveIngressConfig = { issuer: "https://mas.test/", companionClientId: "fixture", introspectionClientId: "reader",
    introspectionClientSecret: "fixture", openCloudOrigin: cloud, publicOrigin: "https://drive.test/", openCloudTransferOrigin: cloud,
    supabaseUrl: "https://sql.test/", supabaseApiKey: "public", authorityToken: "narrow", allowInsecureTransport: true };
  const uploads = new UploadLedger(256 * MIB);
  const ingress = createDriveIngress(config, {
    uploads, log: () => {},
    introspect: async () => SUBJECT,
    subjectCheck: async () => revoked ? SUSPENDED : FACTS,
    mountCheck: async () => revoked ? null : { subject: SUBJECT, userId: "person-a", spaceId: SPACE },
    mountUserToken: async () => "private-fixture",
  });
  // main.ts's production timeouts: a wedged connection would otherwise wait ten minutes.
  ingress.requestTimeout = 600000; ingress.headersTimeout = 15000;
  const requests: IncomingMessage[] = [];
  ingress.on("request", (req: IncomingMessage) => { requests.push(req); req.on("error", () => {}); });
  const base = await listen(ingress);
  t.after(() => { for (const server of [ingress, upstream]) { server.closeAllConnections(); server.close(); } });
  const auth = (route: Route) => ({ authorization: `Bearer ${route === "mount" ? MOUNT_TOKEN : "synthetic"}` });
  /** The path and headers of an upload on `route`; a TUS upload is created first. */
  const target = async (route: Route, length?: number) => {
    if (route !== "tus") return { path: dav("abort.bin"), headers: auth(route) };
    const created = await fetch(new URL(dav(""), base), { method: "POST",
      headers: { ...auth(route), "upload-length": String(length ?? 64 * MIB), "tus-resumable": "1.0.0" } });
    assert.equal(created.status, 201); await created.arrayBuffer();
    const location = new URL(created.headers.get("location")!);
    return { path: location.pathname, headers: { ...auth(route), "upload-offset": "0", "tus-resumable": "1.0.0", "content-type": "application/offset+octet-stream" } };
  };
  return { base, origin, requests, target, auth, unrevoke: () => { revoked = false; } };
}

interface Answer { status?: number; headers?: IncomingMessage["headers"]; error?: string; reused: boolean; answeredAt?: number }
/** A Node client that writes `size` bytes as fast as the socket takes them (fixed or chunked). */
function send(base: string, method: string, path: string, headers: Record<string, string>, size: number, chunked: boolean, agent: Agent | false, holdTailUntilResponse = false): Promise<Answer> {
  return new Promise(resolve => {
    const answer: Answer = { reused: false };
    let tailHeld = holdTailUntilResponse && size > 64 * 1024;
    let resumeTail: (() => void) | undefined;
    const releaseTail = () => { tailHeld = false; const fn = resumeTail; resumeTail = undefined; fn?.(); };
    const client = httpRequest(new URL(path, base), { method, agent, headers: chunked ? headers : { ...headers, "content-length": String(size) } }, res => {
      answer.status = res.statusCode; answer.headers = res.headers; answer.answeredAt = performance.now();
      releaseTail();
      res.resume(); res.once("end", () => resolve(answer));
    });
    client.once("socket", () => { answer.reused = client.reusedSocket; });
    // A write error after the whole answer arrived is the expected close; before it, a failure.
    client.on("error", (error: NodeJS.ErrnoException) => { answer.error = error.code ?? error.message; resolve(answer); });
    const chunk = Buffer.alloc(64 * 1024, 7); let sent = 0;
    const limit = () => (tailHeld ? size - chunk.length : size);
    const pump = () => {
      while (sent < limit() && !client.destroyed) {
        const part = chunk.subarray(0, Math.min(chunk.length, limit() - sent)); sent += part.length;
        if (!client.write(part)) { client.once("drain", pump); return; }
      }
      if (tailHeld && !client.destroyed) { resumeTail = pump; return; }
      client.end();
    };
    pump();
  });
}

async function followupExact(h: Awaited<ReturnType<typeof harness>>, agent: Agent) {
  const answer = await new Promise<Answer>(resolve => {
    const result: Answer = { reused: false };
    const client = httpRequest(new URL(dav("followup.bin"), h.base), { method: "PUT", agent,
      headers: { authorization: "Bearer synthetic", "content-length": String(FOLLOWUP.length) } }, res => {
      result.status = res.statusCode; res.resume(); res.once("end", () => resolve(result));
    });
    client.once("socket", () => { result.reused = client.reusedSocket; });
    client.on("error", (error: NodeJS.ErrnoException) => { result.error = error.code; resolve(result); });
    client.end(FOLLOWUP);
  });
  assert.equal(answer.status, 201, `follow-up answered ${answer.status ?? answer.error}`);
  assert.ok(h.origin.followup?.equals(FOLLOWUP), "follow-up bytes arrive exactly");
  return answer;
}

/** A raw client that writes the whole body at once, ignoring the answer until it is all sent. */
async function flood(h: Awaited<ReturnType<typeof harness>>, method: string, path: string, headers: Record<string, string>, size: number, chunked: boolean, waitMs = BUDGET_MS + 2000, holdTailUntilResponse = false) {
  const socket = connect(Number(new URL(h.base).port), "127.0.0.1");
  await once(socket, "connect");
  const lines = Object.entries({ host: "drive.test", ...headers, ...(chunked ? { "transfer-encoding": "chunked" } : { "content-length": String(size) }) })
    .map(([name, value]) => `${name}: ${value}\r\n`).join("");
  let received = "", error: string | undefined, ended = false;
  let resolveAnswered: (() => void) | undefined;
  const answered = new Promise<void>(resolve => { resolveAnswered = resolve; });
  socket.on("data", (part: Buffer) => {
    received += part.toString("latin1");
    if (received.includes("\r\n\r\n")) resolveAnswered?.();
  });
  socket.on("error", (e: NodeJS.ErrnoException) => { error = e.code; });
  socket.once("end", () => { ended = true; });
  const closed = once(socket, "close").catch(() => {});
  socket.write(`${method} ${path} HTTP/1.1\r\n${lines}\r\n`);
  const chunk = Buffer.alloc(256 * 1024, 7);
  // On Linux, loopback TCP + undici buffers can absorb an entire 8 MiB upload before the
  // 2 s lease recheck fires, making request.readableEnded true and leaving the socket keep-alive.
  // Hold only the final 256 KiB chunk until the 503 headers arrive so revoke always interrupts mid-transfer.
  const preHoldLimit = holdTailUntilResponse && size > chunk.length ? size - chunk.length : size;
  const writeRange = async (from: number, to: number) => {
    for (let sent = from; sent < to && !socket.destroyed; sent += chunk.length) {
      const part = chunk.subarray(0, Math.min(chunk.length, to - sent));
      const ok = socket.write(chunked ? Buffer.concat([Buffer.from(`${part.length.toString(16)}\r\n`), part, Buffer.from("\r\n")]) : part);
      if (!ok) await Promise.race([once(socket, "drain"), closed]).catch(() => {});
    }
  };
  await writeRange(0, preHoldLimit);
  if (preHoldLimit < size && !socket.destroyed) {
    await Promise.race([answered, closed, sleep(waitMs)]);
    await writeRange(preHoldLimit, size);
  }
  if (chunked && !socket.destroyed) socket.write("0\r\n\r\n");
  await Promise.race([closed, sleep(waitMs)]);
  socket.destroy();
  return { received, error, ended };
}

/** The ingress side of the last request and its socket. */
function lastRefused(h: Awaited<ReturnType<typeof harness>>) {
  const request = h.requests.at(-1)!;
  return { request, socket: request.socket };
}

test("a fast 8 MiB upload interrupted mid-transfer reads its 503, the rest is discarded, and the connection closes cleanly", { timeout: 60000, concurrency: true }, async t => {
  for (const route of ["ordinary", "mount", "tus"] as const) for (const chunked of [false, true]) for (const cause of ["reset", "revoke"] as const)
    void t.test(`${route} ${chunked ? "chunked" : "fixed"} ${cause}`, async t => {
      const h = await harness(t, cause);
      const { path, headers } = await h.target(route, 8 * MIB);
      const started = performance.now();
      const answer = await flood(h, route === "tus" ? "PATCH" : "PUT", path, headers, 8 * MIB, chunked, cause === "revoke" ? BUDGET_MS + 6000 : BUDGET_MS + 2000, cause === "revoke");
      const { request, socket } = lastRefused(h);
      // The paused, formerly piped body was resumed and read to its end, so the close is a
      // clean FIN after the answer, not a reset that could swallow it, and well inside the budget.
      assert.equal(answer.error, undefined, "no reset");
      assert.ok(answer.ended, "clean close");
      assert.match(answer.received, /^HTTP\/1\.1 503 /);
      assert.match(answer.received, /\r\nx-atum-drive-denial: provider_unavailable\r\n/i);
      assert.match(answer.received, /\r\nconnection: close\r\n/i);
      assert.match(answer.received, /\r\ncontent-length: 0\r\n/i);
      assert.equal(answer.received.match(/HTTP\/1\.1 /g)?.length, 1, "one answer only");
      assert.ok(request.readableEnded, "the unread rest was read and discarded");
      assert.ok(socket.destroyed);
      assert.equal(request.listenerCount("data"), 0, "the discard listener is removed");
      if (cause === "reset") assert.ok(performance.now() - started < BUDGET_MS, "closed at the body's end, not by the timer");
      assert.equal(h.origin.published, 0, "no truncated object is published");
    });
});

test("after an interrupted upload, a pooled single-socket client's next request succeeds", { timeout: 60000, concurrency: true }, async t => {
  for (const route of ["ordinary", "mount", "tus"] as const) for (const chunked of [false, true]) for (const cause of ["reset", "revoke"] as const)
    void t.test(`${route} ${chunked ? "chunked" : "fixed"} ${cause}`, async t => {
      const h = await harness(t, cause);
      const agent = new Agent({ keepAlive: true, maxSockets: 1 }); t.after(() => agent.destroy());
      const { path, headers } = await h.target(route, 8 * MIB);
      const first = await send(h.base, route === "tus" ? "PATCH" : "PUT", path, headers, 8 * MIB, chunked, agent, cause === "revoke");
      assert.equal(first.error, undefined, "no EPIPE or reset before the refusal is read");
      assert.equal(first.status, 503);
      assert.equal(first.headers?.["x-atum-drive-denial"], "provider_unavailable");
      assert.equal(first.headers?.connection, "close");
      const { request, socket } = lastRefused(h);
      await until(() => socket.destroyed, "ingress closed the refused connection", BUDGET_MS + 200);
      assert.equal(request.listenerCount("data"), 0);
      assert.equal(h.origin.published, 0);
      h.unrevoke();
      const next = await followupExact(h, agent);
      assert.equal(next.reused, false, "the refused connection is not reused");
    });
});

test("a fetch() 8 MiB upload interrupted by the upstream reads its 503, and the next fetch() succeeds", { timeout: 30000 }, async t => {
  const h = await harness(t, "reset");
  for (let i = 0; i < 5; i++) {
    const answer = await fetch(new URL(dav("abort.bin"), h.base), { method: "PUT", headers: { authorization: "Bearer synthetic" }, body: new Uint8Array(8 * MIB) });
    assert.equal(answer.status, 503);
    assert.equal(answer.headers.get("connection"), "close");
    assert.equal((await answer.arrayBuffer()).byteLength, 0);
    const next = await fetch(new URL(dav("followup.bin"), h.base), { method: "PUT", headers: { authorization: "Bearer synthetic" }, body: FOLLOWUP });
    assert.equal(next.status, 201); await next.arrayBuffer();
    assert.ok(h.origin.followup?.equals(FOLLOWUP));
  }
  assert.equal(h.origin.published, 0);
});

test("a refusal before forwarding answers at once and discards the unread body within budget", { timeout: 30000, concurrency: true }, async t => {
  for (const chunked of [false, true]) void t.test(chunked ? "chunked" : "fixed", async t => {
    const h = await harness(t);
    const agent = new Agent({ keepAlive: true, maxSockets: 1 }); t.after(() => agent.destroy());
    // Someone else's space: refused before a byte is read or forwarded.
    const first = await send(h.base, "PUT", "/dav/spaces/space-b/x.bin", h.auth("ordinary"), 4 * MIB, chunked, agent);
    assert.equal(first.error, undefined);
    assert.deepEqual([first.status, first.headers?.["x-atum-drive-denial"], first.headers?.connection], [403, "not_owner", "close"]);
    assert.equal(h.origin.aborted, 0, "nothing reaches the origin");
    const { request, socket } = lastRefused(h);
    await until(() => socket.destroyed, "ingress closed the refused connection", BUDGET_MS + 200);
    assert.equal(request.listenerCount("data"), 0);
    await followupExact(h, agent);
  });
});

test("an upload whose body was fully read, and a bodyless request, keep their connection", { timeout: 30000, concurrency: true }, async t => {
  void t.test("upstream fails after reading the whole body", async t => {
    const h = await harness(t, "consume-reset");
    const agent = new Agent({ keepAlive: true, maxSockets: 1 }); t.after(() => agent.destroy());
    const first = await send(h.base, "PUT", dav("abort.bin"), h.auth("ordinary"), 64 * 1024, false, agent);
    assert.equal(first.status, 503);
    assert.notEqual(first.headers?.connection, "close");
    const next = await followupExact(h, agent);
    assert.equal(next.reused, true, "the same connection carries the next request");
  });
  void t.test("bodyless refusal and bodyless success", async t => {
    const h = await harness(t);
    const agent = new Agent({ keepAlive: true, maxSockets: 1 }); t.after(() => agent.destroy());
    const get = (path: string) => new Promise<Answer>(resolve => {
      const result: Answer = { reused: false };
      const client = httpRequest(new URL(path, h.base), { agent, headers: h.auth("ordinary") }, res => {
        result.status = res.statusCode; result.headers = res.headers; res.resume(); res.once("end", () => resolve(result));
      });
      client.once("socket", () => { result.reused = client.reusedSocket; });
      client.end();
    });
    const refused = await get("/dav/spaces/space-b/x.bin");
    assert.deepEqual([refused.status, refused.headers?.connection], [403, "keep-alive"]);
    const ok = await get(dav("x.bin"));
    assert.deepEqual([ok.status, ok.reused], [200, true]);
    const zero = await send(h.base, "PUT", "/dav/spaces/space-b/x.bin", h.auth("ordinary"), 0, false, agent);
    assert.deepEqual([zero.status, zero.headers?.connection, zero.reused], [403, "keep-alive", true]);
  });
});

/** A raw client that sends headers and a prefix, then trickles one byte every 50 ms and never finishes. */
async function trickle(h: Awaited<ReturnType<typeof harness>>, chunked: boolean) {
  const socket = connect(Number(new URL(h.base).port), "127.0.0.1");
  await once(socket, "connect");
  const framing = chunked ? "Transfer-Encoding: chunked" : `Content-Length: ${64 * MIB}`;
  socket.write(`PUT ${dav("abort.bin")} HTTP/1.1\r\nHost: drive.test\r\nAuthorization: Bearer synthetic\r\n${framing}\r\n\r\n`);
  const prefix = Buffer.alloc(PREFIX + 100, 7);
  socket.write(chunked ? Buffer.concat([Buffer.from(`${prefix.length.toString(16)}\r\n`), prefix, Buffer.from("\r\n")]) : prefix);
  let received = "", answeredAt = 0, closedAt = 0;
  socket.on("data", (part: Buffer) => { received += part.toString(); if (!answeredAt && received.includes("\r\n\r\n")) answeredAt = performance.now(); });
  socket.on("error", () => {});
  socket.once("end", () => { closedAt = performance.now(); });
  socket.once("close", () => { closedAt ||= performance.now(); });
  const drip = setInterval(() => { if (!socket.destroyed) socket.write(chunked ? "1\r\nx\r\n" : "x"); }, 50);
  return { socket, stop: () => { clearInterval(drip); socket.destroy(); }, state: () => ({ received, answeredAt, closedAt }) };
}

test("a trickling or stalled body is answered at once and cut off at the time budget", { timeout: 30000, concurrency: true }, async t => {
  for (const chunked of [false, true]) void t.test(chunked ? "chunked" : "fixed", async t => {
    const h = await harness(t, "reset");
    const client = await trickle(h, chunked); t.after(client.stop);
    await until(() => client.state().answeredAt > 0, "503 headers");
    const { received, answeredAt } = client.state();
    assert.match(received, /^HTTP\/1\.1 503 /);
    assert.match(received, /\r\nconnection: close\r\n/i);
    assert.match(received, /\r\ncontent-length: 0\r\n/i);
    await until(() => client.state().closedAt > 0, "server closes", BUDGET_MS + 1500);
    const held = client.state().closedAt - answeredAt;
    assert.ok(held >= BUDGET_MS - 100 && held < BUDGET_MS + 500, `closed ${Math.round(held)} ms after answering`);
    const { request, socket } = lastRefused(h);
    assert.ok(socket.destroyed, "no server socket left");
    assert.equal(request.listenerCount("data"), 0);
    assert.equal(h.origin.published, 0);
  });
});

test("a client that leaves during the discard is torn down at once", { timeout: 30000, concurrency: true }, async t => {
  for (const chunked of [false, true]) void t.test(chunked ? "chunked" : "fixed", async t => {
    const h = await harness(t, "reset");
    const client = await trickle(h, chunked); t.after(client.stop);
    await until(() => client.state().answeredAt > 0, "503 headers");
    const { request: refused, socket } = lastRefused(h);
    assert.equal(refused.listenerCount("data"), 1, "discarding");
    const left = performance.now();
    client.stop();
    await until(() => socket.destroyed, "server socket closed", 300);
    assert.ok(performance.now() - left < 300);
    assert.equal(refused.listenerCount("data"), 0, "the discard listener is removed");
    assert.equal(h.origin.published, 0);
  });
});

test("a body larger than the discard budget is cut off near the budget, and the pooled next request succeeds", { timeout: 30000, concurrency: true }, async t => {
  for (const chunked of [false, true]) void t.test(chunked ? "chunked" : "fixed", async t => {
    const h = await harness(t, "reset");
    const started = performance.now();
    const answer = await flood(h, "PUT", dav("abort.bin"), h.auth("ordinary"), 64 * MIB, chunked);
    const { request, socket } = lastRefused(h);
    // The ingress stops after DISCARD_BYTES and closes with bytes still unread. On loopback the
    // answer was already read; a client still sending may see the reset (documented limit).
    assert.ok(socket.destroyed);
    assert.ok(!request.readableEnded);
    assert.ok(socket.bytesRead >= BUDGET_BYTES, `discarded up to the budget (${socket.bytesRead})`);
    assert.ok(socket.bytesRead < BUDGET_BYTES + 4 * MIB, `ingress read ${socket.bytesRead} bytes`);
    assert.ok(performance.now() - started < BUDGET_MS + 1000);
    assert.match(answer.received, /^HTTP\/1\.1 503 /, `client saw ${answer.error ?? "nothing"}`);
    assert.equal(request.listenerCount("data"), 0);
    const agent = new Agent({ keepAlive: true, maxSockets: 1 }); t.after(() => agent.destroy());
    const first = await send(h.base, "PUT", dav("abort.bin"), h.auth("ordinary"), 64 * MIB, chunked, agent);
    assert.equal(first.status, 503, `answered ${first.status ?? first.error}`);
    await followupExact(h, agent);
  });
});
