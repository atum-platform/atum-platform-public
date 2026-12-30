// This is deliberately an HTTP seam, not injected claim/RPC stubs: a real
// ingress process talks to separate MAS discovery+introspection, PostgREST RPC
// and OpenCloud listeners.  It proves the wire order and that denied requests
// never reach the upstream file service.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createServer, request, type Server } from "node:http";
import { once } from "node:events";
import test from "node:test";
import { createDriveIngress, type DriveIngressConfig } from "../src/ingress.ts";

const SUBJECT = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const IOS_DRIVE = "01M4SYXQ8KGGTZFVC9F484ZAA6";
// A personal space ID as OpenCloud publishes it: <storage provider>$<space>.
const SPACE = "1284d238-aa92-42ce-bdc4-0b0000009157$d00d0000-0000-4000-8000-000000000001";

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}

async function close(server: Server) { server.close(); await once(server, "close"); }

async function body(request: import("node:http").IncomingMessage): Promise<string> {
  let text = ""; for await (const chunk of request) text += chunk; return text;
}

test("deletion aborts an open Drive upload and mount download before the acknowledgement bound", async t => {
  let active = true;
  const uploadStarted = Promise.withResolvers<void>();
  const uploadClosed = Promise.withResolvers<void>();
  const downloadClosed = Promise.withResolvers<void>();
  const upstream = createServer((request, response) => {
    if (request.method === "PUT") {
      request.on("data", () => uploadStarted.resolve());
      request.on("error", () => {});
      request.on("close", () => uploadClosed.resolve());
      return;
    }
    response.on("close", () => downloadClosed.resolve());
    response.writeHead(200);
    response.write("first bytes");
  });
  const upstreamUrl = await listen(upstream);
  t.after(() => { upstream.closeAllConnections(); return close(upstream); });
  const user = { subject: SUBJECT, userId: "opencloud-test", spaceId: SPACE };
  const config: DriveIngressConfig = {
    issuer: "https://mas.example.test/", companionClientId: IOS_DRIVE,
    introspectionClientId: "reader", introspectionClientSecret: "fixture",
    openCloudOrigin: upstreamUrl, openCloudTransferOrigin: upstreamUrl, publicOrigin: "https://drive.example.test/",
    supabaseUrl: "https://database.example.test/", supabaseApiKey: "fixture", authorityToken: "fixture",
  };
  const ingress = createDriveIngress(config, {
    introspect: async () => SUBJECT,
    subjectCheck: async () => ({ known: true, kind: "human", boundAsAgent: false,
      state: active ? "active" : "deleting", mappingState: active ? "active" : "suspended", personalSpaceId: SPACE }),
    mountCheck: async () => active ? user : null,
    mountUserToken: async () => "fixture-private-token",
    log: () => {},
  });
  const base = await listen(ingress);
  t.after(() => { ingress.closeAllConnections(); return close(ingress); });
  const path = new URL(`dav/spaces/${SPACE}/file`, base);
  const upload = request(path, { method: "PUT", headers: {
    authorization: "Bearer fixture-domain-token", "content-length": "64",
  } });
  upload.on("error", () => {});
  t.after(() => upload.destroy());
  upload.write("first upload bytes");
  const mountHeaders = { authorization: `Bearer atd1_${"1".repeat(64)}` };
  const download = await fetch(path, { headers: mountHeaders });
  const reader = download.body!.getReader();
  assert.equal(download.status, 200);
  assert.equal(Buffer.from((await reader.read()).value!).toString(), "first bytes");
  await uploadStarted.promise;

  active = false; // The principal transition also revokes the mount digest.
  let timer: ReturnType<typeof setTimeout>;
  const deadline = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error("open transfers survived the acknowledgement bound")), 5000);
  });
  t.after(() => clearTimeout(timer));
  await Promise.race([deadline, Promise.all([uploadClosed.promise, downloadClosed.promise, assert.rejects(reader.read())])]);
  clearTimeout(timer!);
  assert.equal((await fetch(path, { headers: mountHeaders })).status, 401);
  assert.equal((await fetch(path, { headers: { authorization: "Bearer fixture-domain-token" } })).status, 403);
});

test("the ingress performs live discovery, fresh introspection, SQL facts, then proxies exactly allowed Drive requests", async t => {
  let issuer = ""; let masCalls = 0; let rpcCalls = 0; const upstream: Array<{ url?: string; authorization?: string }> = [];
  const mas = createServer(async (request, response) => {
    if (request.url === "/.well-known/openid-configuration") {
      response.setHeader("content-type", "application/json"); response.end(JSON.stringify({ issuer, introspection_endpoint: `${issuer}oauth2/introspect` })); return;
    }
    assert.equal(request.url, "/oauth2/introspect"); assert.equal(request.headers.authorization, `Basic ${Buffer.from("reader:reader-secret").toString("base64")}`);
    masCalls += 1; const token = new URLSearchParams(await body(request)).get("token");
    const claims = token === "good" ? { active: true, token_type: "access_token", client_id: SUBJECT, scope: "openid", sub: SUBJECT,
      exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer } :
      token === "mobile" ? { active: true, token_type: "access_token", client_id: IOS_DRIVE, scope: "openid", sub: SUBJECT,
      exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer } :
      token === "foreign" ? { active: true, token_type: "access_token", client_id: "other", scope: "openid", sub: SUBJECT,
        exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer } :
      token === "missing-client" ? { active: true, token_type: "access_token", scope: "openid", sub: SUBJECT,
        exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer } :
      token === "wide" ? { active: true, token_type: "access_token", client_id: SUBJECT, scope: "openid profile", sub: SUBJECT,
        exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer } : { active: false };
    response.setHeader("content-type", "application/json"); response.end(JSON.stringify(claims));
  });
  issuer = await listen(mas);
  const database = createServer(async (request, response) => {
    assert.equal(request.url, "/rest/v1/rpc/drive_ingress_subject_check");
    assert.equal(request.headers.authorization, "Bearer ingress-only"); assert.equal(request.headers.apikey, "public-api-key");
    assert.deepEqual(JSON.parse(await body(request)), { p_issuer: issuer, p_subject: SUBJECT }); rpcCalls += 1;
    response.setHeader("content-type", "application/json"); response.end(JSON.stringify({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE }));
  });
  const databaseUrl = await listen(database);
  const cloud = createServer(async (request, response) => {
    assert.equal(request.headers["accept-encoding"], "identity");
    if (request.method === "POST") {
      assert.equal(request.headers["tus-resumable"], "1.0.0");
      assert.equal(request.headers["upload-length"], "10");
      assert.equal(request.headers["upload-offset"], "0");
      assert.equal(request.headers["upload-metadata"], "filename dXNlci10ZXN0LnR4dA==");
      assert.equal(request.headers["oc-total-length"], "10");
      assert.equal(request.headers["oc-checksum"], "SHA1:fixture");
      assert.equal(request.headers["x-access-token"], undefined, "a caller cannot inject private Graph authentication");
      assert.equal(await body(request), "tus-bytes!");
      response.setHeader("Location", "http://127.0.0.1:9140/data/opaque-upload/opaque-transfer-token?resume=1");
    }
    upstream.push({ url: request.url, authorization: request.headers.authorization });
    response.setHeader("set-cookie", "must-not-escape=true"); response.end("opencloud");
  });
  const cloudUrl = await listen(cloud);
  const config: DriveIngressConfig = { issuer, companionClientId: SUBJECT, iosDriveClientId: IOS_DRIVE,
    introspectionClientId: "reader", introspectionClientSecret: "reader-secret",
    openCloudOrigin: cloudUrl, publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/", supabaseUrl: databaseUrl, authorityToken: "ingress-only", supabaseApiKey: "public-api-key", allowInsecureTransport: true };
  const ingress = createDriveIngress(config); const ingressUrl = await listen(ingress);
  const { iosDriveClientId: _phoneAudience, ...desktopOnlyConfig } = config;
  const desktopOnlyIngress = createDriveIngress(desktopOnlyConfig); const desktopOnlyUrl = await listen(desktopOnlyIngress);
  t.after(async () => { await Promise.all([close(ingress), close(desktopOnlyIngress), close(cloud), close(database), close(mas)]); });

  const first = await fetch(`${ingressUrl}remote.php/dav/files/${SUBJECT}/note.txt`, { headers: { Authorization: "Bearer good", Depth: "1" } });
  const second = await fetch(`${ingressUrl}remote.php/dav/files/${SUBJECT}/note.txt`, { headers: { Authorization: "Bearer good" } });
  assert.equal(first.status, 200); assert.equal(await first.text(), "opencloud"); assert.equal(second.status, 200);
  assert.equal(first.headers.get("set-cookie"), null); assert.equal(first.headers.get("cache-control"), "private, no-store, no-transform");
  assert.equal(masCalls, 2, "no positive introspection result is cached"); assert.equal(rpcCalls, 2, "the SQL state is checked for every protected request");
  assert.deepEqual(upstream, [
    { url: `/remote.php/dav/files/${SUBJECT}/note.txt`, authorization: "Bearer good" },
    { url: `/remote.php/dav/files/${SUBJECT}/note.txt`, authorization: "Bearer good" },
  ]);

  const mobile = await fetch(`${ingressUrl}remote.php/dav/files/${SUBJECT}/note.txt`, { headers: { Authorization: "Bearer mobile" } });
  assert.equal(mobile.status, 200); assert.equal(await mobile.text(), "opencloud");
  assert.equal(masCalls, 3, "the independent phone audience is freshly introspected too");
  assert.equal(rpcCalls, 3);

  const instancePath = ".well-known/webfinger?resource=acct%3Ame%40drive.example";
  const instance = await fetch(ingressUrl + instancePath, { headers: { Authorization: "Bearer good" } });
  assert.equal(instance.status, 200);
  assert.equal(masCalls, 4, "authenticated discovery receives fresh introspection");
  assert.equal(rpcCalls, 4, "authenticated discovery checks the current human mapping");
  assert.deepEqual(upstream[3], { url: "/" + instancePath, authorization: "Bearer good" });
  const revokedInstance = await fetch(ingressUrl + instancePath, { headers: { Authorization: "Bearer revoked" } });
  assert.equal(revokedInstance.status, 401);
  assert.equal(rpcCalls, 4, "an inactive discovery bearer cannot reach SQL or OpenCloud");
  const upload = await fetch(ingressUrl + `dav/spaces/${encodeURIComponent(SPACE)}`, { method: "POST", body: "tus-bytes!", headers: {
    Authorization: "Bearer good", "Tus-Resumable": "1.0.0", "Upload-Length": "10", "Upload-Offset": "0",
    "Upload-Metadata": "filename dXNlci10ZXN0LnR4dA==", "OC-Total-Length": "10", "OC-Checksum": "SHA1:fixture",
    "x-access-token": "caller-injection", "Accept-Encoding": "gzip",
  } });
  assert.equal(upload.status, 200);
  assert.equal(upload.headers.get("location"), "https://drive.test/data/opaque-upload/opaque-transfer-token?resume=1");
  assert.equal(upstream[4]?.authorization, "Bearer good");
  const previousMasCalls = masCalls;
  const refreshStatus = await fetch(ingressUrl + "status.php", { headers: { Authorization: "Bearer revoked" } });
  assert.equal(refreshStatus.status, 200, "expired-token refresh may still probe public server status");
  assert.equal(masCalls, previousMasCalls);
  assert.deepEqual(upstream[5], { url: "/status.php", authorization: undefined }, "public status strips the stale bearer");

  for (const [label, headers, status] of [
    ["foreign client", { Authorization: "Bearer foreign" }, 401],
    ["missing client", { Authorization: "Bearer missing-client" }, 401],
    ["wider scope", { Authorization: "Bearer wide" }, 401],
    ["Basic credential", { Authorization: "Basic abc" }, 401],
    ["cookie", { Authorization: "Bearer good", Cookie: "session=forged" }, 401],
  ] as const) {
    const denied = await fetch(`${ingressUrl}remote.php/dav/files/${SUBJECT}/note.txt`, { headers });
    assert.equal(denied.status, status, label); assert.equal(denied.headers.get("cache-control"), "no-store");
  }
  assert.equal(upstream.length, 6, "every rejected protected credential stops before OpenCloud");
  const missingWithoutPhoneAudience = await fetch(`${desktopOnlyUrl}remote.php/dav/files/${SUBJECT}/note.txt`, {
    headers: { Authorization: "Bearer missing-client" },
  });
  assert.equal(missingWithoutPhoneAudience.status, 401, "a missing client ID never matches the absent phone audience");
  assert.equal(missingWithoutPhoneAudience.headers.get("x-atum-drive-denial"), "wrong_client");
  assert.equal(upstream.length, 6, "the desktop-only kill switch remains fail-closed before OpenCloud");
});

// The Mac app's account client (`mac_domain`) as an explicit audience: the app hands its short-lived
// `openid` access token to the Drive engine, so a first connect needs no browser sign-in.
const MAC_APP = "01J00000000000000000000003";
const MAC_CHAT = "01J00000000000000000000001";

for (const accountAudience of ["appClientId", "phoneAccountClientId"] as const) {
const ACCOUNT = accountAudience === "appClientId" ? MAC_APP : "01M4AFFPZJKYKMRFVGWZ1GP3FJ";
test(`${accountAudience}: the account client passes only as an explicit audience, with scope exactly openid; every other client still fails`, async t => {
  let issuer = ""; const now = () => Math.floor(Date.now() / 1000);
  const claim = (client_id: string | undefined, scope: string, extra: Record<string, unknown> = {}) => ({
    active: true, token_type: "access_token", ...(client_id ? { client_id } : {}), scope, sub: SUBJECT, exp: now() + 120, nbf: now(), iss: issuer, ...extra });
  // Built per call: the issuer is only known once the stand-in MAS listens.
  const tokens = (): Record<string, object> => ({
    app: claim(ACCOUNT, "openid"),
    engine: claim(SUBJECT, "openid"),
    phone: claim(IOS_DRIVE, "openid"),
    "app-wide": claim(ACCOUNT, "openid urn:matrix:org.matrix.msc2967.client:api:*"),
    "app-narrow": claim(ACCOUNT, "profile"),
    "app-no-scope": claim(ACCOUNT, ""),
    "app-expired": claim(ACCOUNT, "openid", { exp: now() - 1 }),
    "app-refresh": claim(ACCOUNT, "openid", { token_type: "refresh_token" }),
    "mac-chat": claim(MAC_CHAT, "openid"),
    "mac-chat-wide": claim(MAC_CHAT, "openid urn:matrix:org.matrix.msc2967.client:api:*"),
    "app-lookalike": claim(ACCOUNT.slice(0, -1) + "4", "openid"),
    "no-client": claim(undefined, "openid"),
  });
  const mas = createServer(async (request, response) => {
    if (request.url === "/.well-known/openid-configuration") {
      response.setHeader("content-type", "application/json"); response.end(JSON.stringify({ issuer, introspection_endpoint: `${issuer}oauth2/introspect` })); return;
    }
    const token = new URLSearchParams(await body(request)).get("token") ?? "";
    response.setHeader("content-type", "application/json"); response.end(JSON.stringify(tokens()[token] ?? { active: false }));
  });
  issuer = await listen(mas);
  let rpcCalls = 0; const forwarded: string[] = [];
  const database = createServer(async (request, response) => {
    await body(request); rpcCalls += 1;
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE }));
  });
  const databaseUrl = await listen(database);
  const cloud = createServer((request, response) => { forwarded.push(`${request.headers.authorization}`); response.end("opencloud"); });
  const cloudUrl = await listen(cloud);
  const base: DriveIngressConfig = { issuer, companionClientId: SUBJECT, iosDriveClientId: IOS_DRIVE, [accountAudience]: ACCOUNT,
    introspectionClientId: "reader", introspectionClientSecret: "reader-secret", openCloudOrigin: cloudUrl, publicOrigin: "https://drive.test/",
    openCloudTransferOrigin: "http://127.0.0.1:9140/", supabaseUrl: databaseUrl, authorityToken: "ingress-only", supabaseApiKey: "public-api-key",
    allowInsecureTransport: true };
  const { [accountAudience]: _off, ...withoutApp } = base;
  const on = createDriveIngress(base); const onUrl = await listen(on);
  const off = createDriveIngress(withoutApp); const offUrl = await listen(off);
  t.after(async () => { await Promise.all([close(on), close(off), close(cloud), close(database), close(mas)]); });
  const path = `remote.php/dav/files/${SUBJECT}/note.txt`;
  const call = (url: string, token: string) => fetch(`${url}${path}`, { headers: { Authorization: `Bearer ${token}` } });

  // The accepted set is exactly {engine, phone, Mac app}: each is introspected afresh and reaches OpenCloud.
  for (const token of ["engine", "phone", "app"]) {
    const response = await call(onUrl, token);
    assert.equal(response.status, 200, token); assert.equal(await response.text(), "opencloud");
  }
  assert.deepEqual(forwarded, ["Bearer engine", "Bearer phone", "Bearer app"], "the bearer reaches OpenCloud unchanged, as for the engine");
  assert.equal(rpcCalls, 3, "the SQL facts (human, active, mapped) are checked for the Mac app's token too");

  // Refused before SQL and OpenCloud, with the reason that names it.
  for (const [token, denial] of [
    ["app-wide", "wrong_scope"], ["app-narrow", "wrong_scope"], ["app-no-scope", "wrong_scope"],
    ["app-expired", "expired"], ["app-refresh", "unsupported_credential"],
    ["mac-chat", "wrong_client"], ["mac-chat-wide", "wrong_client"], ["app-lookalike", "wrong_client"], ["no-client", "wrong_client"],
    ["revoked-or-unknown", "inactive"],
  ] as const) {
    const denied = await call(onUrl, token);
    assert.equal(denied.status, 401, token); assert.equal(denied.headers.get("x-atum-drive-denial"), denial, token);
    assert.equal(denied.headers.get("cache-control"), "no-store");
  }
  assert.equal(rpcCalls, 3, "a refused token never reaches the platform database");
  assert.equal(forwarded.length, 3, "a refused token never reaches OpenCloud");

  // Kill switch: with the line removed the Mac app's token is "another client" again; the engine's and the phone's still pass.
  const killed = await call(offUrl, "app");
  assert.equal(killed.status, 401); assert.equal(killed.headers.get("x-atum-drive-denial"), "wrong_client");
  assert.equal((await call(offUrl, "engine")).status, 200);
  assert.equal((await call(offUrl, "phone")).status, 200);
  assert.equal(forwarded.length, 5);
});

}

test("agent, suspended, deleting and unprovisioned SQL facts never reach OpenCloud; only the exact unauthenticated allowlist bypasses MAS", async t => {
  let issuer = ""; let forwarded = 0;
  const mas = createServer((request, response) => {
    if (request.url === "/.well-known/openid-configuration") {
      response.setHeader("content-type", "application/json"); response.end(JSON.stringify({ issuer, introspection_endpoint: `${issuer}oauth2/introspect` })); return;
    }
    response.setHeader("content-type", "application/json"); response.end(JSON.stringify({ active: true, token_type: "access_token", client_id: SUBJECT,
      scope: "openid", sub: SUBJECT, exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer }));
  }); issuer = await listen(mas);
  const facts = [
    { known: true, kind: "human", state: "active", boundAsAgent: true, mappingState: "active" },
    { known: true, kind: "human", state: "suspended", boundAsAgent: false, mappingState: "suspended" },
    { known: true, kind: "human", state: "deleting", boundAsAgent: false, mappingState: "active" },
    { known: false, boundAsAgent: false },
  ];
  let index = 0;
  const database = createServer(async (_request, response) => { await body(_request); response.setHeader("content-type", "application/json"); response.end(JSON.stringify(facts[index++ % facts.length])); });
  const databaseUrl = await listen(database);
  const cloud = createServer((_request, response) => { forwarded += 1; response.end("allowed"); }); const cloudUrl = await listen(cloud);
  const ingress = createDriveIngress({ issuer, companionClientId: SUBJECT, introspectionClientId: "reader", introspectionClientSecret: "secret",
    openCloudOrigin: cloudUrl, publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/", supabaseUrl: databaseUrl, authorityToken: "ingress-only", supabaseApiKey: "public-api-key", allowInsecureTransport: true }); const ingressUrl = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud), close(database), close(mas)]); });

  for (const path of ["remote.php/dav", ".well-known/webfinger?resource=acct%3Ame%40drive.example"]) {
   for (const expected of ["not_human", "suspended", "suspended", "not_provisioned"]) {
    const response = await fetch(ingressUrl + path, { headers: { Authorization: "Bearer valid" } });
    assert.equal(response.status, 403); assert.equal(response.headers.get("x-atum-drive-denial"), expected);
   }
  }
  assert.equal(forwarded, 0);
  const status = await fetch(`${ingressUrl}status.php`); assert.equal(status.status, 200);
  const webfinger = await fetch(`${ingressUrl}.well-known/webfinger`); assert.equal(webfinger.status, 200);
  const basicStatus = await fetch(`${ingressUrl}status.php`, { headers: { Authorization: "Basic bypass" } }); assert.equal(basicStatus.status, 401);
  const root = await fetch(ingressUrl); assert.equal(root.status, 401);
  assert.equal(forwarded, 2, "only status and WebFinger bypass the bearer check");
});

test("upload locations use the configured public origin and reject unexpected destinations", async t => {
  let location = "http://127.0.0.1:9140/data/upload/opaque-transfer-token";
  const cloud = createServer((_request, response) => { response.setHeader("Location", location); response.writeHead(201); response.end(); });
  const cloudUrl = await listen(cloud);
  const ingress = createDriveIngress({ issuer: "https://authority.test/", companionClientId: SUBJECT,
    introspectionClientId: "reader", introspectionClientSecret: "secret", openCloudOrigin: cloudUrl,
    publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: "https://platform.test/", authorityToken: "ingress-only", supabaseApiKey: "public-api-key" }, {
    introspect: async () => SUBJECT,
    subjectCheck: async () => ({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE }),
  });
  const ingressUrl = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud)]); });
  const call = () => fetch(ingressUrl + `dav/spaces/${encodeURIComponent(SPACE)}`, { method: "POST", body: "", headers: {
    Authorization: "Bearer valid", Host: "caller-chosen.invalid", "X-Forwarded-Host": "caller-chosen.invalid",
  } });
  const good = await call();
  assert.equal(good.status, 201);
  assert.equal(good.headers.get("location"), "https://drive.test/data/upload/opaque-transfer-token");
  for (const invalid of ["https://external.test/data/upload/token", "http://127.0.0.1:9140/admin/token",
    "http://username:password@127.0.0.1:9140/data/upload/token", "http://127.0.0.1:9140/data/upload/token#fragment"]) {
    location = invalid;
    const denied = await call();
    assert.equal(denied.status, 503, invalid);
    assert.equal(denied.headers.get("location"), null);
  }
});

test("the combined bearer reaches Drive with unchanged bytes and each refusal stops before SQL", async t => {
  const fixture = JSON.parse(readFileSync(
    new URL("../../../spec/native-auth-http/v1/combined-grant-facts.json", import.meta.url), "utf8"));
  const now = Math.floor(Date.now() / 1000);
  const active = { active: true, client_id: fixture.clientId, sub: SUBJECT, token_type: "access_token",
    scope: fixture.scopes.join(" "), exp: now + 120, nbf: now - 10 };
  const refusals = {
    ...Object.fromEntries(Object.entries(fixture.scopeRefusals).map(([label, scope]) => [label, { scope }])),
    "wrong client": { client_id: IOS_DRIVE },
    "legacy Matrix client": { client_id: "01M4AFFPZ5299GNAEJFKC5HAF8" },
    "expired": { exp: now - 1 },
    "revoked": { active: false },
    "refresh credential": { token_type: "refresh_token" },
    "wrong issuer": { iss: "https://elsewhere.test/" },
  };
  let issuer = "";
  let claims = active;
  const mas = createServer((request, response) => {
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify(request.method === "POST" ? claims
      : { issuer, introspection_endpoint: issuer + "introspect" }));
  });
  issuer = await listen(mas);
  const forwarded: string[] = [];
  const cloud = createServer((request, response) => {
    forwarded.push(request.headers.authorization ?? "");
    response.end("opencloud");
  });
  const openCloudOrigin = await listen(cloud);
  const config: DriveIngressConfig = { issuer, companionClientId: SUBJECT, iosDriveClientId: IOS_DRIVE,
    introspectionClientId: "reader", introspectionClientSecret: "reader-secret", openCloudOrigin,
    publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: "https://platform.test/", authorityToken: "fixture", supabaseApiKey: "fixture", allowInsecureTransport: true };
  let eligible = 0;
  const subjectCheck = async (seenIssuer: string, subject: string) => {
    assert.equal(seenIssuer, issuer);
    assert.equal(subject, SUBJECT);
    eligible++;
    return { known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE };
  };
  const macCombined = "01M9ASSG4DC6M2K0MTMGDT8JPC";
  const browserCombined = "01M9ASSG4EGJ1WAB2RJX6KEJS1";
  const enabled = createDriveIngress({
    ...config,
    iosCombinedClientId: fixture.clientId,
    macCombinedClientId: macCombined,
    browserCombinedClientId: browserCombined,
  }, { subjectCheck });
  const disabled = createDriveIngress(config, { subjectCheck });
  const enabledUrl = await listen(enabled);
  const disabledUrl = await listen(disabled);
  t.after(async () => { await Promise.all([close(enabled), close(disabled), close(mas), close(cloud)]); });
  const call = (url: string) => fetch(url + `remote.php/dav/files/${SUBJECT}/note.txt`,
    { headers: { authorization: "Bearer combined-fixture" } });
  for (const cid of [fixture.clientId, macCombined, browserCombined]) {
    claims = { ...active, client_id: cid };
    assert.equal(await (await call(enabledUrl)).text(), "opencloud", cid);
    assert.equal((await call(disabledUrl)).status, 401, cid);
  }
  for (const [name, changes] of Object.entries(refusals)) {
    claims = { ...active, ...changes };
    assert.equal((await call(enabledUrl)).status, 401, name);
  }
  assert.equal(eligible, 3);
  assert.deepEqual(forwarded, ["Bearer combined-fixture", "Bearer combined-fixture", "Bearer combined-fixture"]);
});
