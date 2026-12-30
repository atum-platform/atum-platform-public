// Person-to-person isolation through the Drive ingress: with A's token nothing in B's space can
// be listed, read, written, moved, copied or deleted, by any route, encoding or WebDAV method;
// public links stay refused; deactivated, suspended, unknown and agent subjects are refused.
//
// An HTTP seam like ingress.seam.test.ts: the real ingress on a real port, real listeners for MAS
// (discovery and introspection) and the PostgREST RPCs, and requests sent with raw paths
// (node:http, which does not normalize them the way fetch does). OpenCloud is replaced by a
// deliberately permissive stand-in that serves anything to anyone and records every request
// that reaches it. So this proves the ingress alone keeps A out of B's space, whatever
// OpenCloud's own permissions do; those are a second layer (S2, against the real OpenCloud,
// answered 404 for a cross-account read: deploy/drive/evidence/2026-10-02-s2-negative-partial.json).
// The cases themselves live in isolation-cases.ts: CI's drive-isolation job runs the same ones
// against production's stack with the real OpenCloud (deploy/drive/ci/live-proof.ts).
import assert from "node:assert/strict";
import { createServer, request as httpRequest, type IncomingMessage, type Server } from "node:http";
import { once } from "node:events";
import test from "node:test";
import { createDriveIngress, type DriveIngressConfig } from "../src/ingress.ts";
import { bMarkers, crossSpaceAttacks, destinationAttacks, ownRequests, pathTrickAttacks, publicLinkRequests, refusedSubjectPaths,
  routeAttacks, type Attack, type CaseRequest, type IsolationWorld } from "./isolation-cases.ts";

const COMPANION = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const SUB_A = "01HZZZZZZZZZZZZZZZZZZZZZZA";
const SUB_B = "01HZZZZZZZZZZZZZZZZZZZZZZB";
const SUSPENDED = "01HZZZZZZZZZZZZZZZZZZZZZZS";
const UNKNOWN = "01HZZZZZZZZZZZZZZZZZZZZZZX";
const AGENT = "01HZZZZZZZZZZZZZZZZZZZZZZG";
const STORAGE = "1284d238-aa92-42ce-bdc4-0b0000009157";
const SPACE_A = `${STORAGE}$aaaaaaaa-0000-4000-8000-00000000000a`;
const SPACE_B = `${STORAGE}$bbbbbbbb-0000-4000-8000-00000000000b`;
const FILE_A = `${SPACE_A}!a1a1a1a1-0000-4000-8000-0000000000a1`;
const FILE_B = `${SPACE_B}!b1b1b1b1-0000-4000-8000-0000000000b1`;
const TOKENS: Record<string, string> = { "token-a": SUB_A, "token-b": SUB_B, "token-suspended": SUSPENDED,
  "token-unknown": UNKNOWN, "token-agent": AGENT };

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) { server.closeAllConnections(); server.close(); await once(server, "close"); }
async function text(request: IncomingMessage): Promise<string> { let body = ""; for await (const chunk of request) body += chunk; return body; }

interface Answer { status: number; denial: string | null; retryAfter: string | null }
/** One request with the path exactly as given: no client-side normalization or encoding. */
function raw(base: string, method: string, path: string, headers: Record<string, string> = {}, body?: string): Promise<Answer> {
  const url = new URL(base);
  return new Promise((resolve, reject) => {
    const request = httpRequest({ host: url.hostname, port: url.port, method, path, headers: { ...headers, ...(body ? { "content-length": String(Buffer.byteLength(body)) } : {}) } }, response => {
      response.resume();
      response.on("end", () => resolve({ status: response.statusCode ?? 0, denial: (response.headers["x-atum-drive-denial"] as string | undefined) ?? null,
        retryAfter: (response.headers["retry-after"] as string | undefined) ?? null }));
    });
    request.on("error", reject);
    request.end(body);
  });
}

interface Upstream { method: string; path: string; authorization: string; destination: string }

async function stack(t: import("node:test").TestContext) {
  let issuer = "";
  const provisionCalls: string[] = [];
  const mas = createServer(async (request, response) => {
    response.setHeader("content-type", "application/json");
    if (request.url === "/.well-known/openid-configuration") {
      response.end(JSON.stringify({ issuer, introspection_endpoint: `${issuer}oauth2/introspect` })); return;
    }
    const sub = TOKENS[new URLSearchParams(await text(request)).get("token") ?? ""];
    // A deactivated or revoked MAS account's tokens are inactive at introspection.
    response.end(JSON.stringify(sub ? { active: true, token_type: "access_token", client_id: COMPANION, scope: "openid", sub,
      exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer } : { active: false }));
  });
  issuer = await listen(mas);
  // 0160's drive_ingress_subject_check and 0184's drive_ingress_provision_begin, as their SQL answers.
  const database = createServer(async (request, response) => {
    const { p_subject: subject } = JSON.parse(await text(request));
    response.setHeader("content-type", "application/json");
    if (request.url === "/rest/v1/rpc/drive_ingress_provision_begin") {
      provisionCalls.push(subject); response.end(JSON.stringify({ state: "refused" })); return;
    }
    const facts: Record<string, object> = {
      [SUB_A]: { known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE_A },
      [SUB_B]: { known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE_B },
      [SUSPENDED]: { known: true, kind: "human", state: "suspended", boundAsAgent: false, mappingState: "suspended", personalSpaceId: `${STORAGE}$5555` },
      [AGENT]: { known: true, kind: "human", state: "active", boundAsAgent: true, mappingState: "absent" },
    };
    response.end(JSON.stringify(facts[subject] ?? { known: false, boundAsAgent: false }));
  });
  const databaseUrl = await listen(database);
  const upstream: Upstream[] = [];
  const cloud = createServer(async (request, response) => {
    await text(request);
    upstream.push({ method: request.method ?? "", path: request.url ?? "", authorization: String(request.headers.authorization ?? ""),
      destination: String(request.headers.destination ?? "") });
    response.writeHead(request.method === "PROPFIND" ? 207 : 200); response.end("served");
  });
  const cloudUrl = await listen(cloud);
  const config: DriveIngressConfig = { issuer, companionClientId: COMPANION, introspectionClientId: "reader", introspectionClientSecret: "secret",
    openCloudOrigin: cloudUrl, publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: databaseUrl, authorityToken: "ingress-only", supabaseApiKey: "public-api-key", allowInsecureTransport: true };
  const ingress = createDriveIngress(config);
  const base = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud), close(database), close(mas)]); });
  return { base, upstream, provisionCalls };
}

const A = { Authorization: "Bearer token-a" };
const WORLD: IsolationWorld = { origin: "https://drive.test/", subA: SUB_A, subB: SUB_B, spaceA: SPACE_A, spaceB: SPACE_B, fileA: FILE_A, fileB: FILE_B };

/** A's request, exactly as the case gives it, with A's bearer. */
async function attack(base: string, request: CaseRequest): Promise<Answer> {
  return raw(base, request.method, request.path, { ...A, ...request.headers }, request.body);
}

function expectRefused(attackCase: Attack, answer: Answer) {
  const label = `${attackCase.method} ${attackCase.path} ${JSON.stringify(attackCase.headers)}`;
  assert.ok(attackCase.statuses.includes(answer.status), `${label}: ${answer.status}`);
  assert.ok(attackCase.denials.includes(answer.denial ?? ""), `${label}: ${answer.denial}`);
}

test("A's token reaches nothing of B's: every DAV family, spelling and method is refused before OpenCloud", async t => {
  const { base, upstream } = await stack(t);
  const cases = crossSpaceAttacks(WORLD);
  for (const attackCase of cases) expectRefused(attackCase, await attack(base, attackCase));
  assert.ok(cases.length > 300, `exercised ${cases.length} requests`);
  assert.deepEqual(upstream, [], "not one of them reached OpenCloud");
});

test("path tricks that OpenCloud's router would resolve into B's space never pass", async t => {
  const { base, upstream } = await stack(t);
  for (const attackCase of pathTrickAttacks(WORLD)) expectRefused(attackCase, await attack(base, attackCase));
  assert.deepEqual(upstream, []);
});

test("COPY and MOVE never put anything into B's space, and nothing of B's can be taken", async t => {
  const { base, upstream } = await stack(t);
  for (const attackCase of destinationAttacks(WORLD)) expectRefused(attackCase, await attack(base, attackCase));
  assert.deepEqual(upstream, []);
});

test("Graph, OCS and every other OpenCloud route: only the caller's own, read-only views pass", async t => {
  const { base, upstream } = await stack(t);
  for (const attackCase of routeAttacks(WORLD)) expectRefused(attackCase, await attack(base, attackCase));
  assert.deepEqual(upstream, []);
});

test("not over-broad: A's own resources and the self-scoped routes reach OpenCloud, with A's token", async t => {
  const { base, upstream } = await stack(t);
  const own = ownRequests(WORLD);
  for (const request of own) {
    const answer = await attack(base, request);
    assert.ok([200, 207].includes(answer.status), `${request.method} ${request.path}: ${answer.status} ${answer.denial}`);
  }
  assert.equal(upstream.length, own.length);
  assert.ok(upstream.every(call => call.authorization === "Bearer token-a"), "A's own bearer, nobody else's");
  for (const call of upstream) {
    for (const marker of bMarkers(WORLD)) {
      assert.ok(!call.path.includes(marker) && !call.destination.includes(marker), `${call.method} ${call.path} names B`);
    }
  }
  // B, the same way, reaches only B's.
  const b = await raw(base, "PROPFIND", `/dav/spaces/${SPACE_B}/`, { Authorization: "Bearer token-b", Depth: "1" });
  assert.equal(b.status, 207);
  const intoA = await raw(base, "GET", `/dav/spaces/${SPACE_A}/folder/file.txt`, { Authorization: "Bearer token-b" });
  assert.deepEqual([intoA.status, intoA.denial], [403, "not_owner"]);
});

test("public links stay refused, and deactivated, suspended, unknown and agent subjects are refused without provisioning", async t => {
  const { base, upstream, provisionCalls } = await stack(t);
  for (const authorization of [undefined, "Bearer token-a", "Bearer token-b"]) {
    for (const { method, path } of publicLinkRequests(WORLD)) {
      const answer = await raw(base, method, path, authorization ? { Authorization: authorization } : {});
      assert.deepEqual([answer.status, answer.denial], [403, "public_links_disabled"], `${method} ${path} ${authorization ?? "anonymous"}`);
    }
  }
  for (const [token, status, denial] of [
    ["token-deactivated", 401, "inactive"], ["token-suspended", 403, "suspended"],
    ["token-unknown", 403, "not_provisioned"], ["token-agent", 403, "not_human"],
  ] as const) {
    for (const path of refusedSubjectPaths(WORLD, UNKNOWN, `${STORAGE}$5555`)) {
      const answer = await raw(base, "PROPFIND", path, { Authorization: `Bearer ${token}`, Depth: "1" });
      assert.deepEqual([answer.status, answer.denial], [status, denial], `${token} ${path}`);
    }
  }
  assert.deepEqual(provisionCalls, [], "only a known, active human without a mapping is ever provisioned");
  assert.deepEqual(upstream, []);
});
