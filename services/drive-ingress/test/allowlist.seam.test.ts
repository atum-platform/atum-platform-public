// The owner-only allowlist Drive runs with until its public launch. An HTTP seam, like
// ingress.seam.test.ts: real listeners stand in for MAS, the PostgREST RPC and OpenCloud, so
// the test proves where in the wire order a refused subject stops.
import assert from "node:assert/strict";
import { createServer, type IncomingMessage, type Server } from "node:http";
import { once } from "node:events";
import test from "node:test";
import { createDriveIngress, driveIngressConfig, type DriveIngressConfig } from "../src/ingress.ts";

const COMPANION = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const OWNER = "01J0WNERS0BJECT0000000000A";
const OTHER = "01J0THERS0BJECT0000000000B";

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) { server.close(); await once(server, "close"); }
async function body(request: IncomingMessage): Promise<string> { let text = ""; for await (const chunk of request) text += chunk; return text; }

const env = {
  ATUM_DRIVE_MAS_ISSUER: "https://authority.test/",
  ATUM_DRIVE_COMPANION_CLIENT_ID: COMPANION,
  ATUM_DRIVE_INTROSPECTION_CLIENT_ID: "introspection-client",
  ATUM_DRIVE_INTROSPECTION_CLIENT_SECRET: "fixture-secret",
  ATUM_MATRIX_NATIVE_CLIENT_ID: "native-client",
  ATUM_MATRIX_OPERATOR_CLIENT_ID: "operator-client",
  ATUM_MATRIX_BROWSER_CLIENT_ID: "browser-domain-client",
  ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: "browser-matrix-client",
  ATUM_DRIVE_OPENCLOUD_ORIGIN: "http://opencloud:9200/",
  ATUM_DRIVE_PUBLIC_ORIGIN: "https://drive.test/",
  ATUM_DRIVE_OPENCLOUD_TRANSFER_ORIGIN: "http://127.0.0.1:9140/",
  ATUM_DRIVE_SUPABASE_URL: "https://platform.test/",
  ATUM_DRIVE_SUPABASE_API_KEY: "public-api-key",
  ATUM_DRIVE_AUTHORITY_TOKEN: `header.${Buffer.from(JSON.stringify({ role: "atum_drive_ingress", exp: Date.now() / 1000 + 300 })).toString("base64url")}.fixture-signature`,
};

test("the allowlist fails closed: unset stops startup, only an explicit 'everyone' opens it", () => {
  assert.throws(() => driveIngressConfig(env), /missing_ATUM_DRIVE_ALLOWED_SUBJECTS/, "unset never means everyone");
  assert.equal(driveIngressConfig({ ...env, ATUM_DRIVE_ALLOWED_SUBJECTS: "everyone" }).allowedSubjects, undefined,
    "everyone: every provisioned human, the public-launch state");
  assert.deepEqual([...driveIngressConfig({ ...env, ATUM_DRIVE_ALLOWED_SUBJECTS: OWNER }).allowedSubjects!], [OWNER]);
  assert.deepEqual(new Set(driveIngressConfig({ ...env, ATUM_DRIVE_ALLOWED_SUBJECTS: `${OWNER},${OTHER}` }).allowedSubjects), new Set([OWNER, OTHER]));
  for (const value of ["", " ", `${OWNER},`, `${OWNER}, ${OTHER}`, OWNER.toLowerCase(), "Everyone", " everyone", "everyone,", `everyone,${OWNER}`, "*",
    `${OWNER},${OWNER}`, // a repeated subject is a mistake, refused as render.py refuses it
    Array.from({ length: 33 }, (_, i) => `01J0WNERS0BJECT00000000${String(i).padStart(3, "0")}`).join(",")]) {
    assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_ALLOWED_SUBJECTS: value }), /invalid_ATUM_DRIVE_ALLOWED_SUBJECTS/, JSON.stringify(value));
  }
});

test("a subject outside the allowlist is refused after introspection, before SQL or OpenCloud", async t => {
  let issuer = ""; let introspections = 0; let sqlCalls = 0; const forwarded: string[] = [];
  const mas = createServer(async (request, response) => {
    response.setHeader("content-type", "application/json");
    if (request.url === "/.well-known/openid-configuration") {
      response.end(JSON.stringify({ issuer, introspection_endpoint: `${issuer}oauth2/introspect` })); return;
    }
    introspections += 1;
    const token = new URLSearchParams(await body(request)).get("token");
    const sub = token === "owner" ? OWNER : token === "other" ? OTHER : undefined;
    response.end(JSON.stringify(sub ? { active: true, token_type: "access_token", client_id: COMPANION, scope: "openid", sub,
      exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer } : { active: false }));
  });
  issuer = await listen(mas);
  const database = createServer(async (request, response) => {
    const { p_subject: subject } = JSON.parse(await body(request));
    sqlCalls += 1;
    response.setHeader("content-type", "application/json");
    // Both are provisioned humans: only the allowlist tells them apart.
    response.end(JSON.stringify({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: `storage$${subject}` }));
  });
  const databaseUrl = await listen(database);
  const cloud = createServer((request, response) => { forwarded.push(request.url ?? ""); response.end("opencloud"); });
  const cloudUrl = await listen(cloud);
  const config: DriveIngressConfig = { issuer, companionClientId: COMPANION, introspectionClientId: "reader", introspectionClientSecret: "secret",
    openCloudOrigin: cloudUrl, publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: databaseUrl, authorityToken: "ingress-only", supabaseApiKey: "public-api-key",
    allowedSubjects: new Set([OWNER]), allowInsecureTransport: true };
  const ingress = createDriveIngress(config); const ingressUrl = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud), close(database), close(mas)]); });

  const owner = await fetch(`${ingressUrl}remote.php/dav/files/${OWNER}/`, { headers: { Authorization: "Bearer owner", Depth: "1" } });
  assert.equal(owner.status, 200, "the owner reaches OpenCloud");
  assert.equal(await owner.text(), "opencloud");
  assert.deepEqual([introspections, sqlCalls, forwarded.length], [1, 1, 1]);

  for (const path of [`remote.php/dav/files/${OTHER}/`, "dav/spaces/anything", ".well-known/webfinger?resource=acct%3Aother%40drive.test"]) {
    const refused = await fetch(ingressUrl + path, { headers: { Authorization: "Bearer other" } });
    assert.equal(refused.status, 403, path);
    assert.equal(refused.headers.get("x-atum-drive-denial"), "not_allowed", path);
    assert.equal(refused.headers.get("cache-control"), "no-store", path);
  }
  assert.equal(introspections, 4, "every refused request was still introspected afresh");
  assert.equal(sqlCalls, 1, "a refused subject never reaches the SQL authority");
  assert.equal(forwarded.length, 1, "a refused subject never reaches OpenCloud");

  const inactive = await fetch(`${ingressUrl}remote.php/dav/files/${OWNER}/`, { headers: { Authorization: "Bearer revoked" } });
  assert.equal(inactive.status, 401, "an inactive token is still a 401, not an allowlist refusal");
  const status = await fetch(`${ingressUrl}status.php`);
  assert.equal(status.status, 200, "public status needs no subject");
  assert.equal(forwarded.length, 2);
});
