import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import test from "node:test";

import { companyFileForwarder } from "../src/company-file-forwarder.ts";

const FILE = "71000000-0000-4000-8000-00000000f002";
const TOKEN = "A".repeat(43);
const SESSION = "71000000-0000-4000-8000-0000000005e5";

const DENIED_V2 = {
  schemaVersion: 2, status: 403, headers: { cacheControl: "no-store" },
  body: { errcode: "matrix_denied", reason: "denied" },
};

async function listen(server: Server): Promise<string> {
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert.ok(address && typeof address === "object");
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) {
  await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
}

test("public ingress forwards only exact company-file grants and bytes to the loopback broker", async () => {
  const calls: Array<{ method?: string; path?: string; authorization?: string; body: string }> = [];
  const privateServer = createServer(async (request, response) => {
    const body = await new Response(request as any).text();
    calls.push({ method: request.method, path: request.url,
      authorization: request.headers.authorization, body });
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "text/plain", "content-length": "5",
        "x-atum-company-file-sha256": "a".repeat(64) });
      response.end("hello");
    } else {
      response.writeHead(200, { "content-type": "application/json" });
      response.end('{"state":"ready"}');
    }
  });
  const privateOrigin = await listen(privateServer);
  const publicServer = createServer(companyFileForwarder(privateOrigin));
  const publicOrigin = await listen(publicServer);
  try {
    const upload = await fetch(new URL(`atum/company-files/${FILE}`, publicOrigin), {
      method: "PUT", headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/octet-stream" }, body: "hello",
    });
    assert.equal(upload.status, 200);
    assert.equal(upload.headers.get("cache-control"), "private, no-store");
    const download = await fetch(new URL(`atum/company-files/${FILE}/revisions/1`, publicOrigin), {
      headers: { authorization: `Bearer ${TOKEN}` },
    });
    assert.equal(download.status, 200);
    assert.equal(await download.text(), "hello");
    assert.equal(download.headers.get("x-atum-company-file-sha256"), "a".repeat(64));
    assert.deepEqual(calls, [
      { method: "PUT", path: `/atum/company-files/${FILE}`, authorization: `Bearer ${TOKEN}`, body: "hello" },
      { method: "GET", path: `/atum/company-files/${FILE}/revisions/1`, authorization: `Bearer ${TOKEN}`, body: "" },
    ]);
  } finally { await close(publicServer); await close(privateServer); }
});

test("forwarder refuses malformed paths and credentials before private custody", async () => {
  let privateCalls = 0;
  const request = (async () => { privateCalls += 1; return new Response(); }) as typeof fetch;
  const server = createServer(companyFileForwarder("http://127.0.0.1:21891/", request));
  const origin = await listen(server);
  try {
    for (const [path, init] of [
      [`atum/company-files/${FILE}`, { method: "PUT", headers: { authorization: "Bearer bad", "content-type": "application/octet-stream" }, body: "x" }],
      [`atum/company-files/${FILE}/revisions/2`, { headers: { authorization: `Bearer ${TOKEN}` } }],
      [`atum/company-files/${FILE}/revisions/1`, { headers: { authorization: `Bearer ${TOKEN}`, cookie: "forged=1" } }],
    ] as Array<[string, RequestInit]>) {
      const response = await fetch(new URL(path, origin), init);
      assert.equal(response.status, 403);
      assert.equal(response.headers.get("cache-control"), "private, no-store");
      assert.deepEqual(await response.json(), {
        schemaVersion: 1, status: 403, headers: { cacheControl: "no-store" },
        body: { errcode: "matrix_denied", reason: "denied" },
      });
    }
    assert.equal(privateCalls, 0);
  } finally { await close(server); }
});

test("forwarder denies a missing v2 bearer before private custody", async () => {
  let privateCalls = 0;
  const request = (async () => { privateCalls += 1; return new Response(); }) as typeof fetch;
  const server = createServer(companyFileForwarder("http://127.0.0.1:21891/", request));
  const origin = await listen(server);
  try {
    const response = await fetch(new URL(`atum/company-files/v2/${FILE}/revisions/1`, origin));
    assert.equal(response.status, 403);
    assert.equal(response.headers.get("cache-control"), "private, no-store");
    assert.deepEqual(await response.json(), DENIED_V2);
    assert.equal(privateCalls, 0);
  } finally { await close(server); }
});

test("forwarder denies a malformed v2 bearer before private custody", async () => {
  let privateCalls = 0;
  const request = (async () => { privateCalls += 1; return new Response(); }) as typeof fetch;
  const server = createServer(companyFileForwarder("http://127.0.0.1:21891/", request));
  const origin = await listen(server);
  try {
    const response = await fetch(new URL(`atum/company-files/v2/${FILE}/revisions/1`, origin), {
      headers: { authorization: "Bearer malformed" },
    });
    assert.equal(response.status, 403);
    assert.deepEqual(await response.json(), DENIED_V2);
    assert.equal(privateCalls, 0);
  } finally { await close(server); }
});

test("forwarder closes bad v2 routes and methods before private custody", async () => {
  let privateCalls = 0;
  const request = (async () => { privateCalls += 1; return new Response(); }) as typeof fetch;
  const server = createServer(companyFileForwarder("http://127.0.0.1:21891/", request));
  const origin = await listen(server);
  try {
    for (const [path, init] of [
      [`atum/company-files/v2/not-a-file/revisions/1`, { headers: { authorization: `Bearer ${SESSION}` } }],
      [`atum/company-files/v2/${FILE}/revisions/1`, { method: "PUT", headers: { authorization: `Bearer ${SESSION}` } }],
    ] as Array<[string, RequestInit]>) {
      const response = await fetch(new URL(path, origin), init);
      assert.equal(response.status, 403);
      assert.deepEqual(await response.json(), DENIED_V2);
    }
    assert.equal(privateCalls, 0);
  } finally { await close(server); }
});

test("forwarder broker connection failure returns the frozen v2 unavailable envelope", async () => {
  const request = (async () => { throw Error("connect ECONNREFUSED 127.0.0.1:21891"); }) as typeof fetch;
  const server = createServer(companyFileForwarder("http://127.0.0.1:21891/", request));
  const origin = await listen(server);
  try {
    const response = await fetch(new URL(`atum/company-files/v2/${FILE}/revisions/1`, origin), {
      headers: { authorization: `Bearer ${SESSION}` },
    });
    assert.equal(response.status, 503);
    assert.equal(response.headers.get("cache-control"), "private, no-store");
    assert.deepEqual(await response.json(), {
      schemaVersion: 2, status: 503, headers: { cacheControl: "no-store" },
      body: { errcode: "matrix_unavailable", reason: "provider_unavailable" },
    });
  } finally { await close(server); }
});

test("forwarder origin is fixed loopback HTTP only", () => {
  for (const origin of ["https://127.0.0.1:21891/", "http://localhost:21891/", "http://127.0.0.1/", "http://127.0.0.1:21891/path"])
    assert.throws(() => companyFileForwarder(origin), /company_file_forwarder_invalid/);
});

test("forwarder carries the v2 upload-session and download-grant bearers and answers v2 unavailable", async () => {
  const seen: string[] = [];
  const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
    seen.push(`${new URL(String(input)).pathname} ${new Headers(init?.headers).get("authorization")}`);
    return new Response("{}", { status: 200, headers: { "content-type": "application/json" } });
  }) as typeof fetch;
  const server = createServer(companyFileForwarder("http://127.0.0.1:21891/", request));
  const origin = await listen(server);
  try {
    assert.equal((await fetch(new URL(`atum/company-files/v2/${FILE}`, origin), {
      method: "PUT", headers: { authorization: `Bearer ${SESSION}`, "content-type": "application/octet-stream" }, body: "x",
    })).status, 200);
    assert.equal((await fetch(new URL(`atum/company-files/v2/${FILE}/revisions/1`, origin), {
      headers: { authorization: `Bearer ${SESSION}` } })).status, 200);
    assert.deepEqual(seen, [`/atum/company-files/v2/${FILE} Bearer ${SESSION}`, `/atum/company-files/v2/${FILE}/revisions/1 Bearer ${SESSION}`]);
    // A v2 route never carries a legacy token, and a legacy route never carries a UUID bearer.
    for (const [path, authorization] of [[`atum/company-files/v2/${FILE}/revisions/1`, `Bearer ${TOKEN}`],
      [`atum/company-files/${FILE}/revisions/1`, `Bearer ${SESSION}`]] as const) {
      const refused = await fetch(new URL(path, origin), { headers: { authorization } });
      assert.equal(refused.status, 403);
      assert.equal(((await refused.json()) as any).schemaVersion, path.includes("/v2/") ? 2 : 1);
    }
    assert.equal(seen.length, 2);
  } finally { await close(server); }
});
