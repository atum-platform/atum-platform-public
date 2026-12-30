// "Drive is full" reaches the person as OpenCloud's 507 Insufficient Storage, promptly, not as a
// hang or a reset. OpenCloud 7.2.5 checks the space's quota (and the disk's free space) when an
// upload starts, from its declared length (reva decomposedfs CheckQuota at InitiateUpload; ocdav
// answers 507 for PUT and for TUS creation, after draining the request body). The ingress must
// carry that answer through unchanged, including when an upstream answers before reading the
// body at all. An HTTP seam with a stand-in for OpenCloud's quota answers.
import assert from "node:assert/strict";
import { createServer, request as httpRequest, type Server } from "node:http";
import { once } from "node:events";
import { connect } from "node:net";
import test from "node:test";
import { createDriveIngress } from "../src/ingress.ts";

const SUBJECT = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const SPACE = "1284d238-aa92-42ce-bdc4-0b0000009157$f0110000-0000-4000-8000-000000000001";
const FULL = '<?xml version="1.0" encoding="UTF-8"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>Sabre\\DAV\\Exception\\InsufficientStorage</s:exception><s:message>quota exceeded</s:message></d:error>';

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) { server.closeAllConnections(); server.close(); await once(server, "close"); }

function upload(base: string, method: string, path: string, headers: Record<string, string>, bytes: number): Promise<{ status: number; body: string; headers: Record<string, unknown>; ms: number }> {
  const url = new URL(base); const started = Date.now();
  return new Promise((resolve, reject) => {
    const request = httpRequest({ host: url.hostname, port: url.port, method, path, headers: { ...headers, "content-length": String(bytes) } }, response => {
      let body = ""; response.setEncoding("utf8"); response.on("data", chunk => { body += chunk; });
      response.on("end", () => resolve({ status: response.statusCode ?? 0, body, headers: response.headers, ms: Date.now() - started }));
    });
    request.on("error", reject);
    const chunk = Buffer.alloc(64 * 1024, 7); let sent = 0;
    const pump = () => { while (sent < bytes) { const part = chunk.subarray(0, Math.min(chunk.length, bytes - sent)); sent += part.length; if (!request.write(part)) { request.once("drain", pump); return; } } request.end(); };
    pump();
  });
}

test("a full Drive answers 507 through the ingress, promptly, whether OpenCloud drains the upload first or not", async t => {
  const cloud = createServer((request, response) => {
    const full = () => { response.writeHead(507, { "content-type": "application/xml; charset=utf-8" }); response.end(FULL); };
    // TUS creation declares the whole file up front: refused before any byte is sent.
    if (request.method === "POST") return full();
    // ocdav's PUT drains the body, then answers.
    if (request.url?.endsWith("/drained.bin")) { request.resume(); request.on("end", full); return; }
    // Or answer at once, its explanation following in a later packet.
    if (request.url?.endsWith("/later.bin")) {
      response.writeHead(507, { "content-type": "application/xml; charset=utf-8", "content-length": String(Buffer.byteLength(FULL)) });
      response.flushHeaders(); setTimeout(() => response.end(FULL), 300); return;
    }
    // Another upstream might answer at once, without reading.
    full();
  });
  const ingress = createDriveIngress({ issuer: "https://authority.test/", companionClientId: SUBJECT, introspectionClientId: "reader",
    introspectionClientSecret: "secret", openCloudOrigin: await listen(cloud), publicOrigin: "https://drive.test/",
    openCloudTransferOrigin: "http://127.0.0.1:9140/", supabaseUrl: "https://platform.test/", authorityToken: "ingress-only", supabaseApiKey: "public-api-key" }, {
    introspect: async () => SUBJECT,
    subjectCheck: async () => ({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE }),
  });
  const base = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud)]); });
  const space = `/dav/spaces/${encodeURIComponent(SPACE)}`;
  for (const [method, path, headers, bytes] of [
    ["PUT", `${space}/drained.bin`, {}, 8 * 1024 * 1024],
    ["PUT", `${space}/early.bin`, {}, 8 * 1024 * 1024],
    ["POST", `${space}/`, { "Tus-Resumable": "1.0.0", "Upload-Length": String(5 * 1024 ** 3), "Upload-Metadata": "filename YmlnLmJpbg==" }, 0],
  ] as const) {
    const answer = await upload(base, method, path, { Authorization: "Bearer good", ...headers }, bytes);
    assert.equal(answer.status, 507, `${method} ${path}`);
    assert.match(answer.body, /InsufficientStorage/, "OpenCloud's own explanation arrives intact");
    assert.equal(answer.headers["x-atum-drive-denial"], undefined, "it is OpenCloud's answer, not an ingress refusal");
    assert.equal(answer.headers["cache-control"], "private, no-store, no-transform");
    assert.ok(answer.ms < 5000, `${method} ${path} answered in ${answer.ms} ms`);
  }

  await t.test("a second request on the same socket succeeds after an early quota refusal", async () => {
    // Hold back most of the first PUT until its response arrives. The unread
    // tail exceeds stream buffers and must be drained to parse the next PUT.
    const socket = connect(Number(new URL(base).port), "127.0.0.1");
    socket.setTimeout(4000, () => socket.destroy(new Error("stalled after early 507")));
    const tail = Buffer.alloc(1024 * 1024, 7);
    const put = (file: string, size: number) =>
      `PUT ${space}/${file} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer good\r\nContent-Length: ${size}\r\n\r\n`;
    try {
      socket.write(put("early.bin", tail.length + 1) + "x");
      let received = "", sentTail = false;
      for await (const chunk of socket) {
        received += chunk.toString();
        if (!sentTail && received.includes(FULL)) {
          sentTail = true;
          socket.write(tail);
          socket.write(put("drained.bin", 1) + "y");
        }
        if (received.split(FULL).length === 3) break;
      }
      assert.equal(received.match(/HTTP\/1\.1 507 /g)?.length, 2);
      assert.equal(received.split(FULL).length, 3);
    } finally { socket.destroy(); }
  });

  await t.test("an early refusal whose body arrives later is relayed whole, and the socket stays usable", async () => {
    const socket = connect(Number(new URL(base).port), "127.0.0.1");
    socket.setTimeout(4000, () => socket.destroy(new Error("stalled after split 507")));
    const tail = Buffer.alloc(1024 * 1024, 7);
    const put = (file: string, size: number) =>
      `PUT ${space}/${file} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer good\r\nContent-Length: ${size}\r\n\r\n`;
    try {
      socket.write(put("later.bin", tail.length + 1) + "x");
      let received = "", sentTail = false;
      for await (const chunk of socket) {
        received += chunk.toString();
        if (!sentTail && received.includes(FULL)) {
          sentTail = true;
          socket.write(tail);
          socket.write(put("later.bin", 1) + "y");
        }
        if (received.split(FULL).length === 3) break;
      }
      assert.equal(received.match(/HTTP\/1\.1 507 /g)?.length, 2);
      assert.equal(received.split(FULL).length, 3);
    } finally { socket.destroy(); }
  });
});
