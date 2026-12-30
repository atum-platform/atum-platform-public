import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { createServer, type Server } from "node:http";
import test, { type TestContext } from "node:test";

import { companyBrainRoute } from "../src/company-brain-route.ts";
import { companyFileBroker } from "../src/company-file-broker.ts";
import { companyFileForwarder } from "../src/company-file-forwarder.ts";
import { fakeOpenCloud, SERVICE_ACCOUNT } from "./fake-opencloud.ts";

const file = randomUUID(), grant = randomUUID();
const route = `/atum/company-files/brain/v1/${file}/revisions/`;
const body = Buffer.from("Chào công ty 📝");
const sha256 = createHash("sha256").update(body).digest("hex");
const bearer = (token: string) => ({ authorization: "Bearer " + token });

async function listen(server: Server) {
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  return "http://127.0.0.1:" + (server.address() as { port: number }).port;
}

async function setup(t: TestContext, enabled = true) {
  const cloud = await fakeOpenCloud();
  const node = cloud.put("Shared/sub/file.md", body);
  const binding = { spaceId: "storage$personal", path: "Shared/sub/file.md", etag: node.etag,
    resource: node.id, size: body.length, sha256 };
  const state = { active: true, age: 0, used: false, offline: false };
  const calls: { name: string; args: Record<string, unknown>; headers: Headers; redirect?: RequestRedirect | undefined }[] = [];
  const request: typeof fetch = async (url, init) => {
    const name = String(url).split("/").at(-1)!;
    const args = JSON.parse(String(init?.body));
    calls.push({ name, args, headers: new Headers(init?.headers), redirect: init?.redirect });
    if (state.offline) throw Error("unavailable");
    if (name !== "company_brain_read_check") return Response.json({ message: "matrix_denied" }, { status: 403 });
    if (!state.active || state.age >= 60 || state.used || args.p_grant !== grant || args.p_file !== file || args.p_revision !== 2)
      return Response.json({ message: "brain_read_denied" }, { status: 400 });
    state.used = true;
    return Response.json(binding);
  };
  const storage = { ...cloud.config, serviceAccountId: SERVICE_ACCOUNT.id, serviceAccountSecret: SERVICE_ACCOUNT.secret };
  const ingress = { apiKey: "anon", authorityToken: "ingress" };
  const supabaseUrl = "https://sql.invalid/";
  const legacy = companyFileBroker({ supabaseUrl, storage, ingress, supabaseApiKey: "service", authorityToken: "service" }, request);
  const broker = createServer(companyBrainRoute({ supabaseUrl, storage, ingress: enabled ? ingress : undefined }, legacy, request));
  const direct = await listen(broker);
  const forwarder = createServer(companyFileForwarder(direct));
  const origin = await listen(forwarder);
  t.after(async () => {
    forwarder.close();
    broker.close();
    await cloud.close();
  });
  const read = (token: string = grant) => fetch(origin + route + "2", { headers: bearer(token) });
  return { cloud, node, binding, state, calls, read, origin, direct };
}

test("B0-1 / B0-2: two forwarded revision 2 reads get one exact body and one denial", async t => {
  const h = await setup(t);
  const results = await Promise.all([h.read(), h.read()]);
  assert.deepEqual(results.map(r => r.status).sort(), [200, 403]);
  const result = results.find(r => r.ok)!;
  assert.deepEqual(Buffer.from(await result.arrayBuffer()), body);
  assert.equal(result.headers.get("x-atum-company-file-sha256"), sha256);
  assert.equal(result.headers.get("content-length"), String(body.length));
  assert.equal(result.headers.get("content-type"), "application/octet-stream");
  assert.match(result.headers.get("cache-control")!, /no-store/);
  assert.equal(h.cloud.state.downloads, 1);
  assert.equal(h.calls.length, 2);
  for (const { name, args, headers, redirect } of h.calls) {
    assert.equal(name, "company_brain_read_check");
    assert.deepEqual(args, { p_grant: grant, p_file: file, p_revision: 2 });
    assert.equal(headers.get("authorization"), "Bearer ingress");
    assert.equal(headers.get("apikey"), "anon");
    assert.equal(headers.get("content-profile"), "atum");
    assert.equal(redirect, "error");
  }
});

test("B0-2: revocation, path move, deletion, new id, metadata and digest changes have one denial", async t => {
  const h = await setup(t);
  const denial = await (await h.read(randomUUID())).text();
  const denied = async () => {
    h.state.used = false;
    const result = await h.read();
    assert.equal(result.status, 403);
    assert.equal(await result.text(), denial);
  };
  h.state.age = 61;
  await denied();
  h.state.age = 0;
  h.state.active = false;
  await denied();
  assert.equal(h.cloud.state.calls.length, 0);
  h.state.active = true;
  h.binding.path = "Leadership/file.md";
  await denied();
  h.binding.path = "Shared/../Leadership/file.md";
  await denied();
  h.binding.path = "Shared/sub/file.md";
  h.node.etag = "changed";
  await denied();
  h.node.etag = h.binding.etag;
  h.node.content = Buffer.from("different size");
  await denied();
  h.node.content = Buffer.alloc(body.length, 65);
  await denied();
  h.node.parent = h.cloud.put("Leadership").id;
  await denied();
  h.node.parent = h.cloud.at("Shared/sub")!.id;
  h.cloud.remove(h.binding.path);
  await denied();
  h.cloud.put(h.binding.path, body).etag = h.binding.etag;
  await denied();
  assert.equal(h.cloud.state.downloads, 1, "only the same-size digest mismatch needed a GET");
});

test("B0-3: invalid classes and methods never reach SQL, crossed UUIDs reach only the selected checks", async t => {
  const h = await setup(t);
  for (const base of [h.origin, h.direct]) {
    for (const token of ["user.session.jwt", "atd1_abc", "atd2_abc", "A".repeat(43), ""])
      assert.equal((await fetch(base + route + "2", { headers: bearer(token) })).status, 403);
    for (const name of ["cookie", "origin", "x-atum-principal"])
      assert.equal((await fetch(base + route + "2", { headers: { ...bearer(grant), [name]: "bad" } })).status, 403);
    for (const method of ["POST", "HEAD", "PUT", "DELETE"])
      assert.equal((await fetch(base + route + "2", { method, headers: bearer(grant) })).status, 403);
    for (const n of ["", "0", "01", "2/", "1000000000", "-1"])
      assert.equal((await fetch(base + route + n, { headers: bearer(grant) })).status, 403);
  }
  assert.equal(h.calls.length, 0);
  const v2Grant = randomUUID(), upload = randomUUID();
  for (const token of [v2Grant, upload]) assert.equal((await h.read(token)).status, 403);
  const v2 = h.origin + "/atum/company-files/v2/" + file;
  assert.equal((await fetch(v2 + "/revisions/1", { headers: bearer(grant) })).status, 403);
  assert.equal((await fetch(v2, { method: "PUT", headers: { ...bearer(grant), "content-type": "application/octet-stream" },
    body })).status, 403);
  assert.deepEqual(h.calls.map(c => c.name), ["company_brain_read_check", "company_brain_read_check",
    "company_drive_file_download_check_v12", "company_drive_file_ingress_check_v12"]);
  assert.deepEqual(h.calls.map(c => c.args.p_grant ?? c.args.p_upload_session), [v2Grant, upload, grant, grant]);
  assert.equal(h.cloud.state.calls.length, 0);
});

test("missing ingress cannot borrow legacy service credentials, SQL and data outages are retryable", async t => {
  const disabled = await setup(t, false);
  assert.equal((await disabled.read()).status, 503);
  assert.equal(disabled.calls.length, 0);
  assert.equal(disabled.cloud.state.calls.length, 0);
  const h = await setup(t);
  h.state.offline = true;
  assert.equal((await h.read()).status, 503);
  assert.equal(h.cloud.state.calls.length, 0);
  h.state.offline = false;
  h.cloud.state.failNextDownload = true;
  assert.equal((await h.read()).status, 503);
  assert.equal((await h.read()).status, 403, "grant consumed before the failed transfer");
});
