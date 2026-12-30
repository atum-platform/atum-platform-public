// OpenCloud's anonymous public links stay off in production: no route that resolves a link
// token or mints a link gets through the ingress, for anyone, with or without a credential.
// An HTTP seam like ingress.seam.test.ts: real listeners stand in for MAS, the PostgREST RPC
// and OpenCloud, so the test proves a refused route reaches none of them.
import assert from "node:assert/strict";
import { createServer, type IncomingMessage, type Server } from "node:http";
import { once } from "node:events";
import test from "node:test";
import { createDriveIngress, type DriveIngressConfig } from "../src/ingress.ts";

const COMPANION = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const OWNER = "01J0WNERS0BJECT0000000000A";

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) { server.close(); await once(server, "close"); }
async function body(request: IncomingMessage): Promise<string> { let text = ""; for await (const chunk of request) text += chunk; return text; }

test("public-link routes are refused for every caller before MAS, SQL or OpenCloud; ordinary owner traffic still passes", async t => {
  let issuer = ""; let introspections = 0; let sqlCalls = 0; const forwarded: string[] = [];
  const mas = createServer(async (request, response) => {
    response.setHeader("content-type", "application/json");
    if (request.url === "/.well-known/openid-configuration") {
      response.end(JSON.stringify({ issuer, introspection_endpoint: `${issuer}oauth2/introspect` })); return;
    }
    introspections += 1;
    const token = new URLSearchParams(await body(request)).get("token");
    response.end(JSON.stringify(token === "owner" ? { active: true, token_type: "access_token", client_id: COMPANION, scope: "openid", sub: OWNER,
      exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer } : { active: false }));
  });
  issuer = await listen(mas);
  const database = createServer(async (request, response) => {
    await body(request); sqlCalls += 1;
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: `storage$${OWNER}` }));
  });
  const databaseUrl = await listen(database);
  const cloud = createServer(async (request, response) => { await body(request); forwarded.push(`${request.method} ${request.url}`); response.end("opencloud"); });
  const cloudUrl = await listen(cloud);
  const config: DriveIngressConfig = { issuer, companionClientId: COMPANION, introspectionClientId: "reader", introspectionClientSecret: "secret",
    openCloudOrigin: cloudUrl, publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: databaseUrl, authorityToken: "ingress-only", supabaseApiKey: "public-api-key",
    allowedSubjects: new Set([OWNER]), allowInsecureTransport: true };
  const ingress = createDriveIngress(config); const ingressUrl = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud), close(database), close(mas)]); });

  const refused: Array<[string, string]> = [
    ["GET", "s/AbCdEfGhIjKlMnOp"],
    ["GET", "S/AbCdEfGhIjKlMnOp"],
    ["GET", "%73/AbCdEfGhIjKlMnOp"],
    ["PROPFIND", "remote.php/dav//public-files/AbCdEfGhIjKlMnOp"], // a doubled slash
    ["PROPFIND", "dav/public-files/AbCdEfGhIjKlMnOp/"],
    ["PUT", "dav/public-files/AbCdEfGhIjKlMnOp/upload.txt"],
    ["PROPFIND", "remote.php/dav/public-files/AbCdEfGhIjKlMnOp"],
    ["PROPFIND", "remote.php/dav/public%2Dfiles/AbCdEfGhIjKlMnOp"],
    ["PROPFIND", "public.php/webdav/"],
    ["POST", "graph/v1beta1/drives/d/items/i/createLink"],
    ["POST", "graph/v1beta1/drives/d/root/createLink"],
    ["POST", "ocs/v2.php/apps/files_sharing/api/v1/shares"],
    ["PUT", "ocs/v1.php/apps/files_sharing/api/v1/shares/7"],
  ];
  for (const [method, path] of refused) {
    for (const authorization of [undefined, "Bearer owner", "Basic cHVibGljOg=="]) {
      const response = await fetch(ingressUrl + path, { method, headers: authorization ? { Authorization: authorization } : {}, body: method === "PUT" ? "x" : undefined });
      assert.equal(response.status, 403, `${method} ${path} ${authorization ?? "anonymous"}`);
      assert.equal(response.headers.get("x-atum-drive-denial"), "public_links_disabled", `${method} ${path}`);
      assert.equal(response.headers.get("cache-control"), "no-store");
    }
  }
  assert.deepEqual([introspections, sqlCalls, forwarded.length], [0, 0, 0], "a public-link route reaches nothing behind the ingress");

  // Not over-broad: the owner's own files, and reading the share list, still reach OpenCloud.
  for (const [method, path] of [["PROPFIND", `remote.php/dav/files/${OWNER}/`], ["GET", "ocs/v2.php/apps/files_sharing/api/v1/shares"],
    ["PROPFIND", `remote.php/dav/files/${OWNER}/s/notes.txt`]]) {
    const response = await fetch(ingressUrl + path, { method, headers: { Authorization: "Bearer owner" } });
    assert.equal(response.status, 200, `${method} ${path}`);
  }
  assert.equal(forwarded.length, 3);
  assert.equal(introspections, 3);
});
