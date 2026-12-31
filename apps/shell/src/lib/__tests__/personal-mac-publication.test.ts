// @vitest-environment node
import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, randomBytes, randomUUID, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { canonicalJson, PERSONAL_ADMISSION_PROFILE as profile } from "@atum/protocol";
import { afterAll, beforeAll, describe, it, vi } from "vitest";
import { agentHomePublicationWorker } from "../agent-home-publication-worker.ts";
import { agentHomeSignedBytes } from "../matrix-agent-home.ts";
import { personalMacAdmission } from "../personal-mac-admission.ts";
import { personalMacPublication } from "../personal-mac-publication.ts";
import { personalLaunchFingerprint, probePersonalWork, type PersonalWorkConnection } from "../personal-work-host.ts";

// The reused worker is server-only, as in agent-home-publication-worker.test.ts.
vi.mock("server-only", () => ({}));
type Gate = Parameters<typeof personalMacPublication>[0];

const socket = process.env.ATUM_PERSONAL_TEST_SOCKET;
const hash = (s: string | Buffer) => createHash("sha256").update(s).digest("hex");
const uuid = randomUUID;
const b64 = (n: number) => randomBytes(n).toString("base64").replace(/=+$/u, "");
const keys = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
const signed = <T extends { meta: { signature: string } }>(action: string, input: T, key = keys.privateKey): T => {
  input.meta.signature = sign("sha256", agentHomeSignedBytes(action, input as never),
    { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
  return input;
};
const megolm = () => JSON.stringify({ algorithm: "m.megolm.v1.aes-sha2", ciphertext: b64(120), session_id: b64(32),
  sender_key: b64(32), device_id: "AGENT" });
const homeserver = "https://matrix.authority.test";

it("refuses a disabled gate, the general sweep and anything but megolm before any database or network use", async () => {
  const untouched = () => { throw Error("touched"); };
  const gate = { enabled: true, owner: uuid(), peer: { current: untouched }, connect: untouched, resolve: untouched,
    rpc: untouched, mas: { session: untouched, userStatus: untouched }, homeserverUrl: homeserver, fetch: untouched,
    record: untouched } as unknown as Gate;
  const requestId = uuid(), device = uuid(), keyId = b64(32).replace(/[+/]/gu, "A");
  const meta = () => ({ requestId: uuid(), commandId: uuid(), signer: "mac_executor" as const, signerKeyId: keyId,
    deviceServiceId: device, sequence: 1, issuedAt: Date.now() - 500, expiresAt: Date.now() + 15000,
    nonce: randomBytes(32).toString("base64url"), signature: "" });
  const fence = { ownerUserId: "@owner:authority.test", agentPrincipal: uuid(), homeId: uuid(), homeEpoch: 1,
    executorTerm: 1, leaseId: uuid(), leaseExpiresAtPlatform: Date.now() + 30000, operation: { kind: "invocation", id: requestId } };
  const input = (content: string, change: Record<string, unknown> = {}, phase = "publish") => ({
    envelope: signed("PersonalAdmissionV1", { meta: meta(), fence,
      host: { profile, capability: "encrypted_owner_dm_document", environmentId: uuid(), environmentKeySha256: hash("k"), processGeneration: 1 },
      check: { profile, requestId, inputDigest: hash("in"), phase, threadId: "thread", runId: "run", documentSha256: hash("doc") } }),
    publication: signed("MatrixPublicationEnqueue", { meta: meta(), fence, expectedPlacementRevision: 1, moveSerializationRevision: 1,
      outboxId: uuid(), roomId: "!dm:authority.test", transactionId: uuid(), payloadSha256: hash(content), ...change }),
    payloadBase64: Buffer.from(content).toString("base64"),
  });
  const reason = async (value: unknown, server = gate) => {
    const result = await personalMacPublication(server, value);
    assert.equal(result.outcome, "refused");
    return result.outcome === "refused" && result.reason;
  };
  const valid = megolm();
  assert.equal(await reason(input(valid), { ...gate, enabled: false }), "unavailable");
  process.env.ATUM_AGENT_HOME_PUBLICATION_ENABLED = "true";
  try { assert.equal(await reason(input(valid)), "unavailable"); }
  finally { delete process.env.ATUM_AGENT_HOME_PUBLICATION_ENABLED; }
  // A well-formed request reaches the first trusted read, which this gate does not have.
  assert.equal(await reason(input(valid)), "unavailable");
  const cipher = JSON.parse(valid);
  for (const content of [
    { msgtype: "m.file", body: "One document\n" },
    { ...cipher, body: "One document\n" },
    { ...cipher, "m.relates_to": { "m.in_reply_to": { event_id: "$one" } } },
    { ...cipher, algorithm: "m.olm.v1.curve25519-aes-sha2" },
    { ...cipher, ciphertext: { plain: "One document\n" } },
  ]) assert.equal(await reason(input(JSON.stringify(content))), "invalid_request");
  assert.equal(await reason({ ...input(valid), eventType: "m.room.message" }), "invalid_request");
  assert.equal(await reason(input(valid, {}, "document")), "invalid_request");
  assert.equal(await reason(input(valid, { payloadSha256: hash("other") })), "invalid_request");
  assert.equal(await reason(input(valid, { fence: { ...fence, operation: { kind: "invocation", id: uuid() } } })), "invalid_request");
  assert.equal(await reason(input(valid, { fence: { ...fence, leaseId: uuid() } })), "invalid_request");
});

describe.skipIf(!socket)("one encrypted personal document through the real outbox, worker and 0683 receipts", () => {
  const { Pool } = createRequire(import.meta.url)("pg");
  const pool = new Pool({ host: socket, port: Number(process.env.PGPORT), user: "postgres", database: "postgres", max: 8 });
  afterAll(() => pool.end());
  const one = async (sql: string, args: unknown[] = []) => (await pool.query(sql, args)).rows[0];
  const workKeys = generateKeyPairSync("ed25519");
  const environment = workKeys.publicKey.export({ format: "pem", type: "spki" }).toString().trim();
  const roomId = "!dm:authority.test";
  let owner: string, agent: string, device: string;
  const authority = async () => (await one("select atum_private.personal_mac_authority($1,$2,$3) v", [owner, agent, roomId])).v;
  const peer: PersonalWorkConnection = {
    connectionId: uuid(), environmentId: "", environmentKeyPem: environment, current: () => true,
    async probe(input) {
      const host = { profile, capability: "encrypted_owner_dm_document", environmentId: this.environmentId,
        environmentKeySha256: hash(environment), processGeneration: 3 };
      const bytes = profile + ":probe\n" + canonicalJson({ ...input, host });
      return { host, signature: sign(null, createHash("sha256").update(bytes).digest(), workKeys.privateKey).toString("base64url") };
    },
  };
  const service = async <T>(run: (query: (sql: string, args?: unknown[]) => Promise<{ rows: Record<string, any>[] }>) => Promise<T>) => {
    const client = await pool.connect();
    try { await client.query("set role service_role"); return await run(client.query.bind(client)); }
    finally { client.release(true); }
  };
  // The Shell reaches these through PostgREST as service_role. Named arguments keep the same contract.
  const calls: string[] = [];
  const rpc: Gate["rpc"] = (name, args) => service(async query => {
    calls.push(name);
    const names = Object.keys(args);
    return (await query(`select atum.${name}(${names.map((key, i) => `${key} => $${i + 1}`).join(",")}) as r`,
      names.map(key => args[key]))).rows[0]!.r;
  });
  beforeAll(async () => {
    assert.match(socket!, /^\/tmp\/atum-personal\.[a-zA-Z0-9]{6}$/u);
    const setup = await pool.connect();
    try {
      await setup.query("begin");
      assert.equal((await setup.query("select current_setting('atum.cloud_native_test',true) as safe")).rows[0].safe, "true");
      await setup.query("select set_config('test.identity',$1,true),set_config('test.environment',$2,true)",
        [keys.publicKey.export({ type: "spki", format: "der" }).toString("hex"), environment]);
      await setup.query(readFileSync(new URL("../../../test/integration/personal-mac-admission.sql", import.meta.url), "utf8"));
      ({ owner, agent } = (await setup.query("select current_setting('test.owner') as owner,current_setting('test.agent') as agent")).rows[0]);
      await setup.query("commit");
    } finally { await setup.query("rollback"); setup.release(); }
    const first = await authority();
    device = first.placement.location.deviceServiceId;
    Object.assign(peer, { environmentId: first.environmentId });
  });
  let sequence = 0;
  const meta = (v: any) => ({ requestId: uuid(), commandId: uuid(), signer: "mac_executor" as const, signerKeyId: v.keyId,
    deviceServiceId: device, sequence: ++sequence, issuedAt: Date.now() - 500, expiresAt: Date.now() + 15000,
    nonce: randomBytes(32).toString("base64url"), signature: "" });

  // One bound turn taken to a completed document receipt, with its own stand-in MAS and Synapse.
  async function turn(eventId: string) {
    const probe = await probePersonalWork(peer);
    assert.ok(probe);
    const v = await authority();
    const inputDigest = hash("sealed " + eventId), providerBindingSha256 = hash("synthetic selection");
    const approval = {
      host: probe.host, source: "encrypted_owner_dm", ownerUserId: v.ownerUserId, agentUserId: v.agentUserId,
      senderDevice: "OWNER", deviceServiceId: device, roomId, eventId, audienceRevision: 1, accountEpoch: 2,
      connectionId: probe.connectionId, inputDigest, selection: v.selection, provider: "approved_personal_unattended",
      providerBindingSha256, isolated: true, workPrincipal: probe.workPrincipal,
      launchFingerprint: personalLaunchFingerprint(probe.host, probe.connectionId, inputDigest, providerBindingSha256),
      matrixSession: v.matrixSession, expiresAt: Date.now() + 300000,
    };
    const requestId: string = (await one("select atum_private.personal_mac_bind($1,$2,$3) as id", [owner, agent, approval])).id;
    const work = { threadId: "thread", runId: "run", documentSha256: hash("One document\n"),
      principal: approval.workPrincipal, fingerprint: approval.launchFingerprint };
    const row = async () => one("select publish,published_event,stopped_at from atum_private.personal_mac_turns where request_id=$1", [requestId]);
    const file = { documentId: (await one("select document_id from atum_private.personal_mac_turns where request_id=$1", [requestId])).document_id,
      documentSha256: work.documentSha256, payloadSha256: work.documentSha256, matrixSession: v.matrixSession,
      outboxId: uuid(), transactionId: uuid() };
    const proof = { owner, requestId, approval, authenticated: true, stopped: false, receivingSendFence: true,
      work: null as typeof work | null, file: null as typeof file | null };
    const fence = async () => {
      const now = await authority();
      return { ownerUserId: now.ownerUserId, agentPrincipal: agent, homeId: now.placement.homeId, homeEpoch: now.placement.homeEpoch,
        executorTerm: now.executorTerm, leaseId: now.leaseId, leaseExpiresAtPlatform: now.leaseExpiresAtPlatform,
        operation: { kind: "invocation", id: requestId } };
    };
    const envelope = async (phase: string) => signed("PersonalAdmissionV1", { meta: meta(v), fence: await fence(), host: approval.host,
      check: { profile, requestId, inputDigest, phase,
        ...(phase === "launch" ? {} : { threadId: work.threadId, runId: work.runId, documentSha256: work.documentSha256 }) } });
    const sent: { url: string; body: string; authorization: string | null }[] = [];
    const mas = { created: 0, revoked: 0, onCreate: async () => {} };
    const matrix = { reply: async (): Promise<Response> => Response.json({ event_id: "$" + b64(32).replace(/[+/]/gu, "A") }) };
    const gate: Gate = {
      enabled: true, owner, peer, resolve: () => proof,
      connect: async () => {
        const client = await pool.connect();
        await client.query("set role service_role");
        return { query: client.query.bind(client), release: () => client.release(true) };
      },
      rpc, homeserverUrl: homeserver,
      mas: {
        userStatus: async () => "active",
        session: async (action: string) => {
          if (action !== "create") { mas.revoked++; return null; }
          mas.created++;
          await mas.onCreate();
          return { data: { id: "01PUBLISHER" + mas.created, attributes: { access_token: "synthetic-publisher",
            expires_at: new Date(Date.now() + 600000).toISOString() } } };
        },
      } as unknown as Gate["mas"],
      fetch: async (input, init) => {
        sent.push({ url: String(input), body: String(init?.body), authorization: new Headers(init?.headers).get("authorization") });
        return matrix.reply();
      },
      record: async (id, result, evidence) => {
        await pool.query("select atum_private.personal_mac_record($1,'publish',$2,$3)", [id, result, evidence]);
      },
    };
    for (const [phase, receipt] of [["launch", work], ["document", file]] as const) {
      assert.deepEqual(await personalMacAdmission(gate, await envelope(phase)), { outcome: "admit" });
      await pool.query("select atum_private.personal_mac_record($1,$2,'completed',$3)", [requestId, phase, receipt]);
      if (phase === "launch") proof.work = work; else proof.file = file;
    }
    const payload = megolm();
    const request = async (change: Record<string, unknown> = {}, content = payload, key = keys.privateKey) => ({
      envelope: await envelope("publish"),
      publication: signed("MatrixPublicationEnqueue", { meta: meta(v), fence: await fence(),
        expectedPlacementRevision: v.placement.placementRevision, moveSerializationRevision: v.placement.placementRevision,
        outboxId: file.outboxId, roomId, transactionId: file.transactionId, payloadSha256: hash(content), ...change }, key),
      payloadBase64: Buffer.from(content).toString("base64"),
    });
    const publish = async (value?: unknown) => personalMacPublication(gate, value ?? await request());
    const outbox = async () => one("select state,event_id,refusal_reason,next_attempt_at-created_at as parked," +
      "(select count(*)::int from atum_private.agent_home_publication_payloads p where p.outbox_id=o.outbox_id) as payloads " +
      "from atum_private.agent_home_publication_outbox o where outbox_id=$1", [file.outboxId]);
    const url = `${homeserver}/_matrix/client/v3/rooms/${encodeURIComponent(roomId)}/send/m.room.encrypted/${file.transactionId}`;
    return { requestId, file, proof, gate, payload, request, publish, outbox, row, sent, mas, matrix, url };
  }

  it("wrong transaction, room, outbox, key or fence withheld without consuming the claim, then one send and lookup", async () => {
    const a = await turn("$single");
    const other = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
    for (const [change, reason] of [[{ transactionId: uuid() }, "conflict"], [{ roomId: "!other:authority.test" }, "conflict"],
      [{ outboxId: uuid() }, "conflict"]] as const) assert.deepEqual(await a.publish(await a.request(change)), { outcome: "refused", reason });
    assert.deepEqual(await a.publish(await a.request({}, a.payload, other.privateKey)), { outcome: "refused", reason: "stale_authority" });
    a.proof.receivingSendFence = false;
    assert.equal((await a.publish()).outcome, "refused");
    a.proof.receivingSendFence = true;
    assert.deepEqual([(await a.row()).publish, await a.outbox(), a.sent.length, a.mas.created], ["not_started", undefined, 0, 0]);

    // Two fresh commands race. Exactly one PUT leaves, carrying the exact ciphertext.
    const [winner, loser] = await Promise.all([a.publish(), a.publish()]);
    const done = [winner, loser].find(result => result.outcome === "published");
    assert.ok(done && done.outcome === "published");
    assert.equal(a.sent.length, 1);
    assert.deepEqual(a.sent[0], { url: a.url, body: a.payload, authorization: "Bearer synthetic-publisher" });
    assert.ok(!a.sent[0]!.body.includes("One document"));
    const event = done.publishedEvent;
    assert.deepEqual(await a.row(), { publish: "completed", published_event: event, stopped_at: null });
    const { parked: _parked, ...stored } = await a.outbox();
    assert.deepEqual(stored, { state: "published", event_id: event, refusal_reason: null, payloads: 0 });
    assert.deepEqual(await one("select state,transaction_id,published_event from atum.matrix_invocations where fence=$1", [a.requestId]),
      { state: "completed", transaction_id: a.file.transactionId, published_event: event });
    assert.equal(a.mas.created, a.mas.revoked);

    // The Mac lost the reply. A fresh command looks the event up. A repeated one is refused.
    const again = await a.request();
    assert.deepEqual(await a.publish(again), { outcome: "published", publishedEvent: event });
    assert.deepEqual(await a.publish(again), { outcome: "refused", reason: "unavailable" });
    assert.equal(a.sent.length, 1);
  });

  it("recovers the recorded event when the publisher lost its outbox completion", async () => {
    const a = await turn("$lost-complete");
    a.gate.rpc = async (name, args) => {
      if (name === "agent_home_publication_complete") throw Error("lost before completing");
      return rpc(name, args);
    };
    const done = await a.publish();
    assert.equal(done.outcome, "published");
    assert.deepEqual([(await a.outbox()).state, (await a.outbox()).payloads], ["published", 0]);
    assert.deepEqual(await a.publish(), done);
    assert.deepEqual(await a.publish(await a.request({}, megolm())), { outcome: "refused", reason: "conflict" });
    assert.equal(a.sent.length, 1);
  });

  it("an unanswered send is parked as unknown and never sent again", async () => {
    const a = await turn("$unknown");
    a.matrix.reply = async () => { throw Error("lost acknowledgement"); };
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "uncertain" });
    assert.equal(a.sent.length, 1);
    assert.equal((await a.row()).publish, "unknown");
    const parked = await a.outbox();
    assert.deepEqual([parked.state, parked.payloads, parked.parked.minutes ?? parked.parked.hours * 60], ["sending", 1, 60]);
    a.matrix.reply = async () => Response.json({ event_id: "$second" });
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "uncertain" });
    // Neither a targeted run of the plain worker now, nor after the hour, sends again.
    const plain = (fetch: NonNullable<Gate["fetch"]>) => agentHomePublicationWorker({ rpc, mas: a.gate.mas, homeserverUrl: homeserver, fetch,
      workerId: "test:plain", targetOutboxId: a.file.outboxId, claimLimit: 1, receiptsSweep: false })();
    assert.equal((await plain(a.gate.fetch!)).claimed, 0);
    await pool.query("update atum_private.agent_home_publication_outbox set created_at=created_at-interval '61 minutes'," +
      "next_attempt_at=clock_timestamp() where outbox_id=$1", [a.file.outboxId]);
    assert.equal((await plain(a.gate.fetch!)).claimed, 0);
    assert.equal((await a.outbox()).state, "uncertain");
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "uncertain" });
    assert.deepEqual([a.sent.length, (await a.row()).publish], [1, "unknown"]);
  });

  it("a publisher lost after its lease is declared unknown by a later lookup and never sent", async () => {
    const a = await turn("$lapsed");
    a.gate.rpc = async (name, args) => {
      const result = await rpc(name, args);
      if (name === "agent_home_publication_lease") throw Error("lost acknowledgement");
      return result;
    };
    assert.deepEqual(await a.publish(), { outcome: "pending" });
    a.gate.rpc = rpc;
    // The first lease is still live, so the row is left alone.
    assert.deepEqual(await a.publish(), { outcome: "pending" });
    assert.deepEqual([(await a.row()).publish, (await a.outbox()).state], ["started", "sending"]);
    await pool.query("update atum_private.agent_home_publication_outbox set lease_expires_at=clock_timestamp()-interval '1 second' where outbox_id=$1",
      [a.file.outboxId]);
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "uncertain" });
    const parked = await a.outbox();
    assert.deepEqual([(await a.row()).publish, parked.state, parked.payloads, parked.parked.minutes ?? parked.parked.hours * 60],
      ["unknown", "sending", 1, 60]);
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "uncertain" });
    // After the hour the gate's own lookup lets SQL close the row and drop the ciphertext.
    await pool.query("update atum_private.agent_home_publication_outbox set created_at=created_at-interval '61 minutes'," +
      "next_attempt_at=clock_timestamp() where outbox_id=$1", [a.file.outboxId]);
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "uncertain" });
    const closed = await a.outbox();
    assert.deepEqual([a.sent.length, (await a.row()).publish, closed.state, closed.payloads], [0, "unknown", "uncertain", 0]);
  });

  it("a stale claimant cannot refuse a successor's in-flight publication", async () => {
    const a = await turn("$successor");
    let entered!: () => void, release!: () => void;
    const sending = new Promise<void>(resolve => { entered = resolve; });
    const wait = new Promise<void>(resolve => { release = resolve; });
    let successor: ReturnType<typeof a.publish> | undefined;
    a.matrix.reply = async () => {
      entered();
      await wait;
      return Response.json({ event_id: "$success" });
    };
    a.mas.onCreate = async () => {
      if (a.mas.created !== 1) return;
      await pool.query("update atum_private.agent_home_publication_outbox set lease_expires_at=clock_timestamp()-interval '1 second' where outbox_id=$1",
        [a.file.outboxId]);
      successor = a.publish();
      await Promise.race([sending, successor]);
    };
    const stale = await a.publish().finally(release);
    const result = await successor;
    assert.deepEqual(stale, { outcome: "pending" });
    assert.deepEqual(result, { outcome: "published", publishedEvent: "$success" });
    assert.deepEqual([(await a.row()).publish, (await a.outbox()).state], ["completed", "published"]);
    assert.deepEqual(await a.publish(), result);
    assert.equal(a.sent.length, 1);
  });

  it("Stop after the claim and before the send withholds the PUT", async () => {
    const a = await turn("$stopped");
    a.mas.onCreate = async () => { await pool.query("select atum_private.personal_mac_record($1,'stop','stopped',null)", [a.requestId]); };
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "stale_authority" });
    const { publish, stopped_at } = await a.row();
    assert.deepEqual([a.sent.length, publish, stopped_at !== null], [0, "refused", true]);
    const { state, payloads } = await a.outbox();
    assert.deepEqual([state, payloads], ["refused", 0]);
    assert.equal((await a.publish()).outcome, "refused");
    assert.equal(a.sent.length, 0);
  });

  it("a lost live fence at send time withholds the PUT", async () => {
    const a = await turn("$fence");
    a.mas.onCreate = async () => { a.proof.receivingSendFence = false; };
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "stale_authority" });
    assert.deepEqual([a.sent.length, (await a.row()).publish, (await a.outbox()).state], [0, "refused", "refused"]);
  });

  it("a Matrix refusal closes the phase with no effect", async () => {
    const a = await turn("$rejected");
    a.matrix.reply = async () => new Response("{}", { status: 403 });
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "no_effect" });
    assert.deepEqual([a.sent.length, (await a.row()).publish, (await a.outbox()).state], [1, "failed_no_effect", "refused"]);
    a.matrix.reply = async () => Response.json({ event_id: "$late" });
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "no_effect" });
    assert.equal(a.sent.length, 1);
  });

  it("a row that never left is sent once by a later lookup", async () => {
    const a = await turn("$retry");
    a.mas.onCreate = async () => { throw Error("MAS unavailable"); };
    assert.deepEqual(await a.publish(), { outcome: "pending" });
    assert.deepEqual([a.sent.length, (await a.row()).publish, (await a.outbox()).state], [0, "started", "admitted"]);
    a.mas.onCreate = async () => {};
    // Still inside the worker's own backoff.
    assert.deepEqual(await a.publish(), { outcome: "pending" });
    await pool.query("update atum_private.agent_home_publication_outbox set next_attempt_at=clock_timestamp() where outbox_id=$1", [a.file.outboxId]);
    const result = await a.publish();
    assert.equal(result.outcome, "published");
    assert.deepEqual([a.sent.length, (await a.row()).publish, (await a.outbox()).state], [1, "completed", "published"]);
  });

  it("never used the general claim or the receipts sweep", () => {
    assert.ok(calls.includes("agent_home_publication_claim_one"));
    assert.ok(!calls.includes("agent_home_publication_claim") && !calls.includes("agent_home_publication_receipts_sweep"));
  });
});
