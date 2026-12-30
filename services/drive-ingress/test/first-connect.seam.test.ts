// A person's first connect creates their own Drive account: the first authenticated request of a
// known, active human without a mapping records the canonical pending mapping (0184's
// drive_ingress_provision_begin over the real PostgREST call), waits while the private
// provisioner creates the OpenCloud account and personal space, then goes through. An HTTP seam
// like ingress.seam.test.ts: real listeners for MAS, the RPCs (modelling 0160/0184's states and
// the provisioner's work) and OpenCloud.
import assert from "node:assert/strict";
import { createServer, request as httpRequest, type IncomingMessage, type Server } from "node:http";
import { once } from "node:events";
import test from "node:test";
import { createDriveIngress, type DriveIngressConfig } from "../src/ingress.ts";

const COMPANION = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const NEWCOMER = "01HNEWC0MERS0000000000000N";
const OWNER = "01HQWNERS0000000000000000Q";
const SPACE = (subject: string) => `1284d238-aa92-42ce-bdc4-0b0000009157$${subject.toLowerCase()}`;

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) { server.closeAllConnections(); server.close(); await once(server, "close"); }
async function text(request: IncomingMessage): Promise<string> { let body = ""; for await (const chunk of request) body += chunk; return body; }

interface Person { principal: "active" | "suspended"; mapping: "absent" | "provisioning" | "active" | "suspended" | "deleted" }

/** MAS, the platform's two Drive RPCs with a provisioner behind them, and OpenCloud. */
async function realm(t: import("node:test").TestContext, options: { provisionerMs?: number; provisionAnswer?: string; provisionStatus?: number;
  allowedSubjects?: ReadonlySet<string>; waitMs?: number } = {}) {
  let issuer = "";
  const people = new Map<string, Person>([[NEWCOMER, { principal: "active", mapping: "absent" }], [OWNER, { principal: "active", mapping: "active" }]]);
  const calls = { check: 0, provision: [] as Array<{ body: unknown; authorization?: string; apikey?: string; profile?: string }>, inserts: 0 };
  const mas = createServer(async (request, response) => {
    response.setHeader("content-type", "application/json");
    if (request.url === "/.well-known/openid-configuration") {
      response.end(JSON.stringify({ issuer, introspection_endpoint: `${issuer}oauth2/introspect` })); return;
    }
    const sub = new URLSearchParams(await text(request)).get("token");
    response.end(JSON.stringify({ active: true, token_type: "access_token", client_id: COMPANION, scope: "openid", sub,
      exp: Math.floor(Date.now() / 1000) + 120, nbf: Math.floor(Date.now() / 1000), iss: issuer }));
  });
  issuer = await listen(mas);
  const database = createServer(async (request, response) => {
    const body = JSON.parse(await text(request));
    const person = people.get(body.p_subject);
    response.setHeader("content-type", "application/json");
    if (request.url === "/rest/v1/rpc/drive_ingress_provision_begin") {
      calls.provision.push({ body, authorization: request.headers.authorization, apikey: request.headers.apikey as string,
        profile: request.headers["content-profile"] as string });
      if (options.provisionStatus) { response.writeHead(options.provisionStatus); response.end("{}"); return; }
      if (options.provisionAnswer) { response.end(JSON.stringify({ state: options.provisionAnswer })); return; }
      // drive_mapping_provision_begin: one pending mapping and one outbox event, however many ask.
      if (person && person.principal === "active" && person.mapping === "absent") {
        person.mapping = "provisioning"; calls.inserts += 1;
        // The private provisioner claims the event and publishes the account a moment later.
        if (options.provisionerMs !== undefined) setTimeout(() => { person.mapping = "active"; }, options.provisionerMs);
      }
      response.end(JSON.stringify({ state: person && person.principal === "active" ? person.mapping : "refused" })); return;
    }
    calls.check += 1;
    response.end(JSON.stringify(person ? { known: true, kind: "human", state: person.principal, boundAsAgent: false,
      mappingState: person.mapping, ...(person.mapping === "active" ? { personalSpaceId: SPACE(body.p_subject) } : {}) } : { known: false, boundAsAgent: false }));
  });
  const databaseUrl = await listen(database);
  const forwarded: Array<{ path: string; authorization?: string }> = [];
  const cloud = createServer(async (request, response) => {
    await text(request); forwarded.push({ path: request.url ?? "", authorization: request.headers.authorization });
    response.writeHead(207); response.end("<multistatus/>");
  });
  const cloudUrl = await listen(cloud);
  const config: DriveIngressConfig = { issuer, companionClientId: COMPANION, introspectionClientId: "reader", introspectionClientSecret: "secret",
    openCloudOrigin: cloudUrl, publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: databaseUrl, authorityToken: "ingress-only", supabaseApiKey: "public-api-key", allowInsecureTransport: true,
    provisionWaitMs: options.waitMs ?? 5000, ...(options.allowedSubjects ? { allowedSubjects: options.allowedSubjects } : {}) };
  const ingress = createDriveIngress(config);
  const base = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud), close(database), close(mas)]); });
  const propfind = (subject: string, signal?: AbortSignal) => fetch(`${base}dav/spaces/${encodeURIComponent(SPACE(subject))}/`,
    { method: "PROPFIND", headers: { Authorization: `Bearer ${subject}`, Depth: "1" }, ...(signal ? { signal } : {}) });
  return { base, issuer, people, calls, forwarded, propfind };
}

test("a new person's first request creates their account, waits for it, then reaches their own space", async t => {
  const { issuer, calls, forwarded, propfind, people } = await realm(t, { provisionerMs: 300 });
  const started = Date.now();
  const first = await propfind(NEWCOMER);
  assert.equal(first.status, 207, "the first connect goes through once the account exists");
  assert.ok(Date.now() - started >= 250, "it waited for the provisioner");
  assert.equal(people.get(NEWCOMER)!.mapping, "active");
  assert.equal(calls.inserts, 1);
  assert.deepEqual(calls.provision.map(call => call.body), [{ p_issuer: issuer, p_subject: NEWCOMER }], "one call, for the introspected subject");
  // The ingress's own narrow credential, never another; the RPC in the atum schema.
  assert.deepEqual([calls.provision[0]!.authorization, calls.provision[0]!.apikey, calls.provision[0]!.profile], ["Bearer ingress-only", "public-api-key", "atum"]);
  assert.ok(calls.check >= 2 && calls.check <= 8, `bounded polling (${calls.check} fact reads)`);
  assert.deepEqual(forwarded, [{ path: `/dav/spaces/${encodeURIComponent(SPACE(NEWCOMER))}/`, authorization: `Bearer ${NEWCOMER}` }]);
  // From now on it is an ordinary mapped person: no more provisioning.
  assert.equal((await propfind(NEWCOMER)).status, 207);
  assert.equal(calls.provision.length, 1);
});

test("concurrent first requests create exactly one account and all go through", async t => {
  const { calls, propfind } = await realm(t, { provisionerMs: 200 });
  const answers = await Promise.all(Array.from({ length: 6 }, () => propfind(NEWCOMER)));
  assert.deepEqual(answers.map(answer => answer.status), Array(6).fill(207));
  assert.equal(calls.inserts, 1, "one mapping, one provisioning event");
  assert.ok(calls.provision.length <= 6);
});

test("while the provisioner hasn't finished, the request ends in 503 provisioning with Retry-After, never in OpenCloud", async t => {
  const { forwarded, propfind, people } = await realm(t, { waitMs: 600 });
  const started = Date.now();
  const answer = await propfind(NEWCOMER);
  assert.equal(answer.status, 503);
  assert.equal(answer.headers.get("x-atum-drive-denial"), "provisioning");
  assert.equal(answer.headers.get("retry-after"), "10");
  assert.equal(answer.headers.get("cache-control"), "no-store");
  assert.ok(Date.now() - started < 3000, "bounded by the configured wait");
  assert.equal(people.get(NEWCOMER)!.mapping, "provisioning", "the pending mapping stays for the provisioner");
  assert.deepEqual(forwarded, []);
});

test("an authority answer other than a pending or active account refuses; a missing function is an outage", async t => {
  for (const [options, status, denial] of [
    [{ provisionAnswer: "refused" }, 403, "not_provisioned"],
    [{ provisionAnswer: "suspended" }, 403, "suspended"],
    [{ provisionAnswer: "deleted" }, 403, "suspended"],
    [{ provisionStatus: 404 }, 503, "provider_unavailable"],
    [{ provisionStatus: 400 }, 503, "provider_unavailable"],
  ] as const) {
    await t.test(JSON.stringify(options), async t => {
      const { forwarded, propfind } = await realm(t, options);
      const answer = await propfind(NEWCOMER);
      assert.deepEqual([answer.status, answer.headers.get("x-atum-drive-denial")], [status, denial]);
      assert.deepEqual(forwarded, []);
      // A mapped person is unaffected by first-connect trouble.
      assert.equal((await propfind(OWNER)).status, 207);
    });
  }
});

test("only a known, active human without a mapping is provisioned: suspended or outside the allowlist, nothing is created", async t => {
  const suspended = await realm(t, { provisionerMs: 0 });
  suspended.people.set(NEWCOMER, { principal: "suspended", mapping: "absent" });
  const answer = await suspended.propfind(NEWCOMER);
  assert.deepEqual([answer.status, answer.headers.get("x-atum-drive-denial")], [403, "suspended"]);
  assert.equal(suspended.calls.provision.length, 0);

  const allowlisted = await realm(t, { provisionerMs: 0, allowedSubjects: new Set([OWNER]) });
  const refused = await allowlisted.propfind(NEWCOMER);
  assert.deepEqual([refused.status, refused.headers.get("x-atum-drive-denial")], [403, "not_allowed"]);
  assert.equal(allowlisted.calls.provision.length, 0);
  assert.equal(allowlisted.calls.check, 0, "the allowlist answers before any SQL");
});

test("a client that leaves while its account is being created stops the polling", async t => {
  const { calls, propfind } = await realm(t, { waitMs: 10000 });
  const control = new AbortController();
  const pending = propfind(NEWCOMER, control.signal).catch(() => "aborted");
  await new Promise(resolve => setTimeout(resolve, 400));
  control.abort();
  assert.equal(await pending, "aborted");
  const after = calls.check;
  await new Promise(resolve => setTimeout(resolve, 2500));
  assert.ok(calls.check <= after + 1, `no polling after the client left (${after} -> ${calls.check})`);
});

test("raw first request: the account is created even when the first call is the engine's authenticated WebFinger", async t => {
  const { base, calls } = await realm(t, { provisionerMs: 100 });
  const status = await new Promise<number>((resolve, reject) => {
    const url = new URL(base);
    httpRequest({ host: url.hostname, port: url.port, path: "/.well-known/webfinger?resource=acct%3Ame%40drive.test",
      headers: { Authorization: `Bearer ${NEWCOMER}` } }, response => { response.resume(); response.on("end", () => resolve(response.statusCode ?? 0)); })
      .on("error", reject).end();
  });
  assert.equal(status, 207);
  assert.equal(calls.inserts, 1);
});
