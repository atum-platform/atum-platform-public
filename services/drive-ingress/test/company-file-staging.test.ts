import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { createServer } from "node:http";
import test from "node:test";

import { companyFileBroker, type CompanyFileBrokerConfig } from "../src/company-file-broker.ts";
import { companyFileStorage } from "../src/company-file-storage.ts";
import { sweepStagingOnce } from "../src/company-file-sweeper.ts";
import { fakeOpenCloud, SERVICE_ACCOUNT } from "./fake-opencloud.ts";

// Behaviour of the v2 staged upload against a fake OpenCloud (real CS3 framing, real HTTP data gateway) and a fake
// platform that applies the 0279 `_v12` rules the broker depends on: a session is bound to one file and expires, settle is
// idempotent for the same resource/etag, and a download grant is bound to one file and expires.

const FILE = "72000000-0000-4000-8000-00000000f001";
const OTHER = "72000000-0000-4000-8000-00000000f002";
const SESSION = "72000000-0000-4000-8000-0000000005e1";
const OTHER_SESSION = "72000000-0000-4000-8000-0000000005e2";
const GRANT = "72000000-0000-4000-8000-0000000006a1";
const COMPANY = "72000000-0000-4000-8000-000000000004";
const TARGET = "72000000-0000-4000-8000-0000000000c1";
const SPACE_ID = "storage-users-1$space";
const BYTES = Buffer.from("company file bytes");
const SHA = createHash("sha256").update(BYTES).digest("hex");
const MINUTE = 60_000;
const finalPath = (file: string) => `Attachments/v2/channel/${TARGET}/${file}`;
const stagingPath = (file: string, session: string) => `Attachments/v2/.staging/${file}/${session}`;

interface FileRecord {
  state: "reserved" | "uploading" | "uploaded" | "ready" | "failed";
  session: string; expiresAt: number; resource: unknown; etag: string | null; revoked: boolean;
}

async function harness() {
  const time = { now: Date.now() };
  const cloud = await fakeOpenCloud({ storage: "storage-users-1", space: "space" });
  cloud.state.now = time.now;
  const advance = (ms: number) => { time.now += ms; cloud.state.now = time.now; };
  const files = new Map<string, FileRecord>();
  const grants = new Map<string, { file: string; expiresAt: number }>();
  const platform = { calls: [] as string[], loseNextSettleAck: false };
  const reserve = (file: string, session: string) =>
    files.set(file, { state: "reserved", session, expiresAt: time.now + 15 * MINUTE, resource: null, etag: null, revoked: false });
  reserve(FILE, SESSION);

  const reply = (value: unknown, status = 200) => new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } });
  const refuse = (message: string, status = 403) => reply({ message }, status);
  const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
    const name = new URL(String(input)).pathname.split("/").at(-1)!;
    const body = JSON.parse(String(init?.body));
    platform.calls.push(name);
    if (name === "company_drive_file_download_check_v12") {
      const grant = grants.get(body.p_grant), file = files.get(body.p_file);
      if (!grant || grant.file !== body.p_file || grant.expiresAt <= time.now || !file || file.state !== "ready") return refuse("matrix_denied");
      return reply({ schemaVersion: 2, fileId: body.p_file, spaceId: SPACE_ID,
        rootResource: { storage: "storage-users-1", space: "space", opaque: "space" }, resource: file.resource, etag: file.etag,
        name: "brief.txt", contentType: "text/plain", size: BYTES.length, sha256: SHA });
    }
    const file = files.get(body.p_file);
    // check and settle both find the file only by (file, session) and only before the session expires.
    if (!file || file.session !== body.p_upload_session || file.expiresAt <= time.now) return refuse("matrix_denied");
    if (file.revoked) return refuse("audience_revoked");
    if (name === "company_drive_file_ingress_check_v12") {
      if (!["reserved", "uploading", "uploaded"].includes(file.state)) return refuse("matrix_denied");
      if (file.state === "reserved") file.state = "uploading";
      return reply({ schemaVersion: 2, fileId: body.p_file, uploadSessionId: file.session, companyId: COMPANY,
        audienceKind: "channel", audienceTarget: TARGET, spaceId: SPACE_ID,
        rootResource: { storage: "storage-users-1", space: "space", opaque: "space" }, targetPath: finalPath(body.p_file),
        name: "brief.txt", contentType: "text/plain", size: BYTES.length, sha256: SHA });
    }
    assert.equal(name, "company_drive_file_ingress_settle_v12");
    let answer: boolean;
    if (file.state === "uploaded" || file.state === "ready") {
      answer = JSON.stringify(file.resource) === JSON.stringify(body.p_resource) && file.etag === body.p_etag;
    } else if (file.state === "uploading") {
      file.state = "uploaded"; file.resource = body.p_resource; file.etag = body.p_etag; answer = true;
    } else return refuse("matrix_denied");
    if (platform.loseNextSettleAck) { platform.loseNextSettleAck = false; throw new TypeError("settle acknowledgement lost"); }
    return reply(answer);
  }) as typeof fetch;

  const storage = { gatewayUrl: cloud.config.gatewayUrl, dataOrigin: cloud.config.dataOrigin,
    serviceAccountId: SERVICE_ACCOUNT.id, serviceAccountSecret: SERVICE_ACCOUNT.secret };
  const stagedSpaces = new Set<string>();
  const config: CompanyFileBrokerConfig = { supabaseUrl: "https://platform.test/", supabaseApiKey: "anon", authorityToken: "unused",
    storage, ingress: { apiKey: "anon", authorityToken: "ingress-role-jwt" }, stagedSpaces };
  const server = createServer(companyFileBroker(config, request));
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const origin = `http://127.0.0.1:${(server.address() as { port: number }).port}`;
  const upload = (file: string, session: string) => fetch(`${origin}/atum/company-files/v2/${file}`, {
    method: "PUT", headers: { authorization: `Bearer ${session}`, "content-type": "application/octet-stream" }, body: BYTES });
  const download = (file: string, grant: string) => fetch(`${origin}/atum/company-files/v2/${file}/revisions/1`,
    { headers: { authorization: `Bearer ${grant}` } });
  const sweep = () => sweepStagingOnce({ storage, spaces: stagedSpaces, now: () => time.now, log: () => {} });
  const close = async () => {
    await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
    await cloud.close();
  };
  return { cloud, files, grants, platform, reserve, upload, download, sweep, advance, time, stagedSpaces, close };
}

const content = (node: { content: Buffer } | undefined) => node?.content.toString("utf8");

test("a provider PUT that committed with a lost reply is reconciled by the retry without a second PUT", async () => {
  const h = await harness();
  try {
    h.cloud.state.loseNextPut = true;
    const first = await h.upload(FILE, SESSION);
    assert.equal(first.status, 503, "an uncertain write is not settled");
    assert.equal(h.cloud.state.puts, 1);
    assert.equal(h.cloud.at(finalPath(FILE)), undefined, "the final path never holds an unverified object");
    assert.equal(content(h.cloud.at(stagingPath(FILE, SESSION))), BYTES.toString("utf8"), "the committed bytes sit in staging");
    assert.deepEqual(h.platform.calls, ["company_drive_file_ingress_check_v12"], "nothing was settled");
    assert.equal(h.files.get(FILE)!.state, "uploading");

    const retry = await h.upload(FILE, SESSION);
    assert.equal(retry.status, 200);
    assert.deepEqual(await retry.json(), { schemaVersion: 2, state: "uploaded" });
    assert.equal(h.cloud.state.puts, 1, "the retry verified the staged object instead of writing again");
    assert.equal(h.cloud.state.moves, 1);
    assert.equal(content(h.cloud.at(finalPath(FILE))), BYTES.toString("utf8"));
    assert.equal(h.cloud.at(stagingPath(FILE, SESSION)), undefined, "staging copy is gone once the final object is verified");
    assert.equal(h.files.get(FILE)!.state, "uploaded");
  } finally { await h.close(); }
});

test("a lost settle acknowledgement settles idempotently on retry with no second PUT or move", async () => {
  const h = await harness();
  try {
    h.platform.loseNextSettleAck = true;
    const first = await h.upload(FILE, SESSION);
    assert.equal(first.status, 503);
    assert.equal(h.files.get(FILE)!.state, "uploaded", "the platform applied the settle whose answer was lost");
    assert.equal(h.cloud.state.puts, 1);
    assert.equal(h.cloud.state.moves, 1);

    const retry = await h.upload(FILE, SESSION);
    assert.equal(retry.status, 200);
    assert.equal(h.cloud.state.puts, 1, "an object already at the final path is verified, not rewritten");
    assert.equal(h.cloud.state.moves, 1);
    assert.equal(h.platform.calls.filter(call => call.endsWith("settle_v12")).length, 2);
    assert.equal(h.files.get(FILE)!.state, "uploaded");
    assert.equal(h.cloud.at(stagingPath(FILE, SESSION)), undefined);
  } finally { await h.close(); }
});

test("a different object already at the final path is a conflict and is never replaced or settled", async () => {
  const h = await harness();
  try {
    h.cloud.put(finalPath(FILE), "other file bytes!");
    const response = await h.upload(FILE, SESSION);
    assert.equal(response.status, 409);
    assert.equal(content(h.cloud.at(finalPath(FILE))), "other file bytes!");
    assert.equal(h.platform.calls.filter(call => call.endsWith("settle_v12")).length, 0);
    assert.equal(h.cloud.state.moves, 0);
  } finally { await h.close(); }
});

test("an expired session is refused and the sweeper removes only what it left in staging, after the session TTL", async () => {
  const h = await harness();
  try {
    h.cloud.state.loseNextPut = true;
    assert.equal((await h.upload(FILE, SESSION)).status, 503);
    // Unrelated objects the sweeper must never touch: a settled final object, and another upload's fresh staging file.
    h.cloud.put(finalPath(OTHER), BYTES);
    h.advance(20 * MINUTE);
    h.cloud.put(stagingPath(OTHER, OTHER_SESSION), BYTES);

    const late = await h.upload(FILE, SESSION);
    assert.equal(late.status, 403, "the session expired after 15 minutes");
    assert.ok(h.cloud.at(stagingPath(FILE, SESSION)), "the abandoned bytes are still in staging");

    assert.equal(await h.sweep(), 0, "nothing in staging is an hour old yet");
    assert.ok(h.cloud.at(stagingPath(FILE, SESSION)));

    h.advance(45 * MINUTE);
    h.cloud.put(stagingPath(OTHER, OTHER_SESSION), BYTES);
    assert.ok((await h.sweep()) >= 1);
    await h.sweep();
    assert.equal(h.cloud.at(stagingPath(FILE, SESSION)), undefined, "the abandoned staging object is deleted");
    assert.equal(h.cloud.at(`Attachments/v2/.staging/${FILE}`), undefined, "its emptied per-file folder goes too");
    assert.ok(h.cloud.at(stagingPath(OTHER, OTHER_SESSION)), "a staging object younger than an hour is kept");
    assert.equal(content(h.cloud.at(finalPath(OTHER))), BYTES.toString("utf8"), "final objects are never swept");
    assert.equal(h.files.get(FILE)!.state, "uploading", "the sweeper never writes platform state");
  } finally { await h.close(); }
});

test("a session revoked mid-upload is refused on retry and its staging object is swept", async () => {
  const h = await harness();
  try {
    h.cloud.state.loseNextPut = true;
    assert.equal((await h.upload(FILE, SESSION)).status, 503);
    h.files.get(FILE)!.revoked = true;
    const retry = await h.upload(FILE, SESSION);
    assert.equal(retry.status, 403);
    assert.equal(((await retry.json()) as any).body.reason, "audience_revoked");
    assert.equal(h.cloud.state.puts, 1, "a revoked session writes nothing more");
    assert.equal(h.cloud.state.moves, 0);
    assert.equal(h.cloud.at(finalPath(FILE)), undefined, "nothing reached the final path");

    h.advance(61 * MINUTE);
    await h.sweep();
    await h.sweep();
    assert.equal(h.cloud.at(stagingPath(FILE, SESSION)), undefined);
  } finally { await h.close(); }
});

test("the sweeper spares an item it cannot date and never lists spaces it was not told about", async () => {
  const h = await harness();
  try {
    const undated = h.cloud.put(stagingPath(FILE, SESSION), BYTES);
    undated.mtime = 0;
    h.advance(10 * 60 * MINUTE);
    assert.equal(await h.sweep(), 0, "no registered space: nothing is touched");
    h.stagedSpaces.add(SPACE_ID);
    assert.equal(await h.sweep(), 0, "an unreported modification time is never treated as old");
    assert.ok(h.cloud.at(stagingPath(FILE, SESSION)));
  } finally { await h.close(); }
});

test("a bearer is bound to its own file: another file's session or grant never writes or reads", async () => {
  const h = await harness();
  try {
    h.reserve(OTHER, OTHER_SESSION);
    const crossed = await h.upload(OTHER, SESSION);
    assert.equal(crossed.status, 403, "file A's session on file B's URL");
    assert.equal(h.cloud.state.calls.length, 0, "storage was never contacted");
    assert.equal(h.cloud.state.puts, 0);

    assert.equal((await h.upload(FILE, SESSION)).status, 200);
    h.files.get(FILE)!.state = "ready";
    h.reserve(OTHER, OTHER_SESSION);
    h.files.get(OTHER)!.state = "ready";
    h.grants.set(GRANT, { file: FILE, expiresAt: h.time.now + 120_000 });

    const good = await h.download(FILE, GRANT);
    assert.equal(good.status, 200);
    assert.deepEqual(Buffer.from(await good.arrayBuffer()), BYTES);
    assert.equal((await h.download(OTHER, GRANT)).status, 403, "file A's grant on file B's URL");
    assert.equal((await h.download(FILE, SESSION)).status, 403, "an upload session is not a download grant");

    h.advance(121_000);
    const expired = await h.download(FILE, GRANT);
    assert.equal(expired.status, 403, "the grant expired after 120 seconds");
    assert.deepEqual(await expired.json(), { schemaVersion: 2, status: 403, headers: { cacheControl: "no-store" },
      body: { errcode: "matrix_denied", reason: "denied" } });
  } finally { await h.close(); }
});

test("the legacy direct write (no staging path) still creates once and reconciles an existing identical object", async () => {
  const h = await harness();
  try {
    const storage = await companyFileStorage({ gatewayUrl: h.cloud.config.gatewayUrl, dataOrigin: h.cloud.config.dataOrigin,
      serviceAccountId: SERVICE_ACCOUNT.id, serviceAccountSecret: SERVICE_ACCOUNT.secret });
    const path = `Attachments/${COMPANY}/${FILE}`;
    const first = await storage.upload(SPACE_ID, path, BYTES, SHA);
    assert.equal(first.state, "ready");
    const again = await storage.upload(SPACE_ID, path, BYTES, SHA);
    assert.deepEqual(again, first);
    assert.equal(h.cloud.state.puts, 1);
    assert.equal(h.cloud.state.moves, 0, "the legacy route never stages");
    assert.equal((await storage.upload(SPACE_ID, path, Buffer.from("different bytes!!"), createHash("sha256").update("different bytes!!").digest("hex"))).state, "conflict");
  } finally { await h.close(); }
});
