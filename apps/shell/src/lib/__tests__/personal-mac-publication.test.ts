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
// The offline section replaces only the admission decision, which has its own tests.
const offline = vi.hoisted(() => ({ admit: undefined as undefined | ((wireDigest?: string) => unknown) }));
vi.mock("../personal-mac-admission.ts", async original => {
  const real = await original<typeof import("../personal-mac-admission.ts")>();
  return { ...real, personalMacAdmission: (async (receiver, raw, wireDigest) => offline.admit
    ? offline.admit(wireDigest) : real.personalMacAdmission(receiver, raw, wireDigest)) as typeof real.personalMacAdmission };
});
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

describe("the registered publisher and this call's session are pinned before the mint, at the lease and before the PUT", () => {
  afterAll(() => { offline.admit = undefined; });
  const issuer = "https://auth.authority.test/", masUser = "01JDRVCMPNXQ7R8S9T0V2W3X4Z", agentUserId = "@agent:authority.test";
  const scope = (device: string) => `urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:${device}`;

  // In-memory stand-ins for the private SQL calls, the outbox RPCs, MAS and Synapse. No database or network.
  function world() {
    const owner = uuid(), agent = uuid(), requestId = uuid(), service = uuid(), outboxId = uuid(), transactionId = uuid();
    const roomId = "!dm:authority.test", now = Date.now(), payload = megolm(), wire = hash(payload);
    const publisher = { id: uuid(), device: "ATUM_HOME_PUBLISHER_" + randomBytes(16).toString("hex").toUpperCase() };
    const der = keys.publicKey.export({ type: "spki", format: "der" });
    const keyId = createHash("sha256").update(der).digest("base64url");
    const host = { profile, capability: "encrypted_owner_dm_document", environmentId: uuid(), environmentKeySha256: hash("k"), processGeneration: 1 };
    const approval = { source: "encrypted_owner_dm", ownerUserId: "@owner:authority.test", agentUserId, roomId, eventId: "$approved",
      senderDevice: "OWNER", audienceRevision: 1, inputDigest: hash("in"), deviceServiceId: service, host, accountEpoch: 1,
      connectionId: uuid(), provider: "approved_personal_unattended", isolated: true, providerBindingSha256: hash("binding"),
      selection: { provider: "atum-work", plan: "plan", model: "model" }, workPrincipal: "work", launchFingerprint: hash("launch"),
      matrixSession: "session", expiresAt: now + 300000 };
    const work = { principal: "work", fingerprint: hash("launch"), threadId: "thread", runId: "run", documentSha256: hash("doc") };
    const file = { documentId: uuid(), documentSha256: hash("doc"), outboxId, payloadSha256: hash("doc"), matrixSession: "session", transactionId };
    const fence = { ownerUserId: approval.ownerUserId, agentPrincipal: agent, homeId: uuid(), homeEpoch: 1, executorTerm: 1, leaseId: uuid(),
      leaseExpiresAtPlatform: now + 30000, operation: { kind: "invocation", id: requestId } };
    const turn = {
      authority: { placement: { ownerUserId: approval.ownerUserId, agentPrincipal: agent, homeId: fence.homeId, location: { kind: "mac", deviceServiceId: service },
        homeEpoch: 1, placementRevision: 1, selectedGeneration: 1, rollbackFloorGeneration: 1, activeMove: null, policyRevision: 1 },
        executorTerm: 1, leaseId: fence.leaseId, leaseExpiresAtPlatform: fence.leaseExpiresAtPlatform, keyId, enrollmentEpoch: 1, matrixSession: "session" },
      approval, key: { deviceServiceId: service, keyEpoch: 1, keyId, publicKey: der.toString("base64url"), status: "active", activatedAtPlatform: 1, retiredAtPlatform: null },
      nowPlatform: now, grant: { grantId: uuid(), documentId: file.documentId, workspaceId: uuid(), issuedAt: 1, expiresAt: now + 300000 },
      launch: "completed", document: "completed", publish: "not_started", work, file, wireSha256: null as string | null, publishedEvent: null,
    };
    const meta = () => ({ requestId: uuid(), commandId: uuid(), signer: "mac_executor" as const, signerKeyId: keyId, deviceServiceId: service,
      sequence: 1, issuedAt: now - 500, expiresAt: now + 15000, nonce: randomBytes(32).toString("base64url"), signature: "" });
    const request = () => ({
      envelope: signed("PersonalAdmissionV1", { meta: meta(), fence, host,
        check: { profile, requestId, inputDigest: approval.inputDigest, phase: "publish", threadId: "thread", runId: "run", documentSha256: hash("doc") } }),
      publication: signed("MatrixPublicationEnqueue", { meta: meta(), fence, expectedPlacementRevision: 1, moveSerializationRevision: 1,
        outboxId, roomId, transactionId, payloadSha256: wire }),
      payloadBase64: Buffer.from(payload).toString("base64"),
    });

    // Every effect in order. `open` counts SQL transactions, which must be closed before any MAS or Matrix call.
    const events: string[] = [], calls: Record<string, unknown[]> = {}, committed: string[] = [];
    const dispositions: string[] = [], records: unknown[][] = [], revoked: string[] = [], sent: (string | null)[] = [];
    let open = 0;
    const network = (event: string) => { assert.equal(open, 0, event + " inside a SQL transaction"); events.push(event); };
    const outbox = { state: undefined as string | undefined, eventId: null as string | null, lease: "", session: null as string | null };
    const answers = {
      publisher: true as unknown, current: true as unknown, leaseRefused: false, recorded: true,
      create: async (): Promise<unknown> => ({ data: { id: "01FRESH", attributes: { access_token: "fresh-token",
        expires_at: new Date(now + 600000).toISOString() } } }),
      introspect: async (): Promise<unknown> => ({ active: true, sub: masUser, iss: issuer, token_type: "access_token",
        exp: Math.floor(now / 1000) + 600, nbf: Math.floor(now / 1000) - 1, scope: scope(publisher.device) }),
      whoami: { user_id: agentUserId, device_id: publisher.device } as Record<string, unknown>,
      reply: async (): Promise<Response> => Response.json({ event_id: "$published" }),
    };
    const call = (name: string, values: unknown[] | undefined) => { events.push("sql:" + name); calls[name] = values ?? []; };
    const gate: Gate = {
      enabled: true, owner, homeserverUrl: homeserver, peer: { current: () => true } as never,
      resolve: () => ({ owner, requestId, approval, stopped: false, authenticated: true, work, file, receivingSendFence: true }),
      connect: async () => {
        let last = "";
        return { release: () => {}, query: async (text, values) => {
          if (text === "begin") open++;
          else if (text === "commit" || text === "rollback") { if (last) { open--; if (text === "commit") committed.push(last); last = ""; } }
          else if (text.includes("personal_mac_start_send")) { last = "read"; return { rows: [{ result: { ...turn, nowPlatform: Date.now() } }] }; }
          else if (text.includes("personal_mac_publisher(")) { call(last = "publisher", values); return { rows: [{ result: answers.publisher }] }; }
          else if (text.includes("personal_mac_publication_current(")) { call(last = "current", values); return { rows: [{ result: answers.current }] }; }
          else if (text.includes("personal_mac_publication_lease(")) {
            call(last = "lease", values);
            // As 0685: a refused admitted row is closed in SQL, a granted one releases the bytes.
            outbox.state = answers.leaseRefused ? "refused" : "sending";
            return { rows: [{ result: answers.leaseRefused ? { outcome: "refused", reason: "stale_authority" } : {
              outcome: "sending", outboxId, ownerPrincipal: owner, agentPrincipal: agent, homeEpoch: 1, placementRevision: 1, roomId,
              transactionId, payloadSha256: wire, eventType: "m.room.encrypted", payloadBase64: Buffer.from(payload).toString("base64"),
              publisherId: publisher.id, publisherDeviceId: publisher.device, leaseToken: outbox.lease } }] };
          }
          return { rows: [] };
        } };
      },
      rpc: async (name, args) => {
        const short = name.replace("agent_home_publication_", "");
        events.push("rpc:" + short);
        if (short === "enqueue") { outbox.state ??= "queued"; return { outcome: "queued" }; }
        if (short === "status") return { state: outbox.state, eventId: outbox.eventId };
        if (short === "claim_one") {
          if (outbox.state !== "queued" && outbox.state !== "admitted") return { rows: [] };
          outbox.state = "admitted";
          return { rows: [{ outboxId, ownerPrincipal: owner, agentPrincipal: agent, homeEpoch: 1, placementRevision: 1, transactionId,
            leaseToken: outbox.lease = uuid(), publisherId: publisher.id, publisherDeviceId: publisher.device, attempt: 1, state: "admitted" }] };
        }
        if (short === "publisher_binding") return { issuer, masUser, agentPrincipal: agent, publisherId: publisher.id,
          deviceId: publisher.device, sessionId: outbox.session };
        if (short === "publisher_session") { if (answers.recorded) outbox.session = args.p_session as string; return answers.recorded; }
        if (short === "publisher_session_clear") return outbox.session === args.p_session && (outbox.session = null) === null;
        if (short === "fail") { dispositions.push(args.p_disposition as string); if (args.p_disposition === "permanent") outbox.state = "refused"; return {}; }
        if (short === "complete") { outbox.state = "published"; outbox.eventId = args.p_event_id as string; return {}; }
        throw Error("unexpected " + name);
      },
      mas: {
        userStatus: async () => "active",
        introspect: async () => { network("mas:introspect"); return answers.introspect(); },
        session: async (action: string, input: { sessionId?: string }) => {
          network("mas:" + action);
          if (action === "create") return answers.create();
          revoked.push(input.sessionId!);
          return null;
        },
      } as Gate["mas"],
      fetch: async (input, init) => {
        const authorization = new Headers(init?.headers).get("authorization");
        if (String(input) === homeserver + "/_matrix/client/v3/account/whoami") {
          network("http:whoami");
          assert.deepEqual([init?.method, authorization], ["GET", "Bearer fresh-token"]);
          return Response.json(answers.whoami);
        }
        network("http:put");
        sent.push(authorization);
        return answers.reply();
      },
      record: async (_id, result, evidence) => {
        records.push([result, evidence]);
        turn.publish = result;
      },
    };
    offline.admit = wireDigest => {
      if (turn.publish !== "not_started") return { outcome: "lookup" };
      Object.assign(turn, { publish: "started", wireSha256: wireDigest });
      return { outcome: "admit" };
    };
    const effects = () => events.filter(event => !/^rpc:(enqueue|status|claim_one|publisher_binding|fail)$/u.test(event));
    return { now, owner, requestId, outboxId, transactionId, publisher, turn, outbox, answers, calls, committed, dispositions, records, revoked, sent, events, effects,
      publish: () => personalMacPublication(gate, request()) };
  }

  it("one verified session: reserve, mint, record, verify, pinned lease, final read, one PUT, revoke", async () => {
    const w = world();
    assert.deepEqual(await w.publish(), { outcome: "published", publishedEvent: "$published" });
    assert.deepEqual(w.effects(), ["sql:publisher", "mas:create", "rpc:publisher_session", "mas:introspect", "http:whoami",
      "sql:lease", "sql:current", "http:put", "rpc:complete", "mas:revoke", "rpc:publisher_session_clear"]);
    const worker = w.calls.lease![1] as string, lease = w.calls.lease![2];
    assert.match(worker, /^personal:[0-9a-f-]{36}$/u);
    assert.deepEqual(w.calls.publisher, [w.owner, w.requestId, w.publisher.id, w.publisher.device, worker, lease]);
    assert.deepEqual(w.calls.lease, [w.outboxId, worker, lease, 45, w.publisher.id, w.publisher.device, "01FRESH"]);
    assert.deepEqual(w.calls.current, [w.outboxId, worker, lease, w.publisher.id, w.publisher.device, "01FRESH"]);
    assert.deepEqual(w.committed.filter(name => name !== "read"), ["publisher", "lease", "current"]);
    assert.deepEqual([w.sent, w.revoked, w.outbox.session, w.dispositions], [["Bearer fresh-token"], ["01FRESH"], null, []]);
    assert.deepEqual(w.records, [["completed", { eventId: "$published", transactionId: w.transactionId }]]);
    // The generic lease is never used on this path.
    assert.ok(!w.events.includes("rpc:lease") && !w.events.includes("rpc:claim"));
  });

  it("an unregistered publisher is refused before any session exists", async () => {
    const w = world();
    w.answers.publisher = false;
    assert.deepEqual(await w.publish(), { outcome: "refused", reason: "stale_authority" });
    assert.deepEqual([w.effects(), w.dispositions, w.records, w.outbox.state], [["sql:publisher"], ["permanent"], [["refused", null]], "refused"]);
    // Only an exact SQL true reserves the mint.
    const loose = world();
    loose.answers.publisher = "true";
    assert.deepEqual(await loose.publish(), { outcome: "refused", reason: "stale_authority" });
    assert.deepEqual(loose.effects(), ["sql:publisher"]);
  });

  it("a retained session this call did not mint is neither revoked nor replaced", async () => {
    const w = world();
    w.outbox.session = "01RETAINED";
    assert.deepEqual(await w.publish(), { outcome: "pending" });
    assert.deepEqual([w.effects(), w.dispositions, w.records, w.outbox.session, w.outbox.state], [[], ["retry"], [], "01RETAINED", "admitted"]);
  });

  it("a mint with no usable answer closes the turn and is never repeated", async () => {
    for (const create of [async () => { throw Error("lost reply"); }, async () => ({ data: {} })]) {
      const w = world();
      w.answers.create = create;
      assert.deepEqual(await w.publish(), { outcome: "refused", reason: "no_effect" });
      assert.deepEqual(await w.publish(), { outcome: "refused", reason: "no_effect" });
      assert.deepEqual([w.effects(), w.dispositions, w.records], [["sql:publisher", "mas:create"], ["permanent"], [["refused", null]]]);
    }
  });

  it("a session that could not be recorded is revoked and the turn closes", async () => {
    const w = world();
    w.answers.recorded = false;
    assert.deepEqual(await w.publish(), { outcome: "refused", reason: "no_effect" });
    assert.deepEqual([w.effects(), w.dispositions, w.records, w.revoked],
      [["sql:publisher", "mas:create", "rpc:publisher_session", "mas:revoke"], ["permanent"], [["refused", null]], ["01FRESH"]]);
  });

  it("a session that MAS or Synapse does not name exactly is revoked without a lease", async () => {
    const other = "ATUM_MAC_" + uuid();
    const token = (change: Record<string, unknown>) => async () => ({ active: true, sub: masUser, iss: issuer, token_type: "access_token",
      exp: Math.floor(Date.now() / 1000) + 600, nbf: 1, ...change });
    for (const change of [
      (w: ReturnType<typeof world>) => { w.answers.introspect = token({ scope: scope(w.publisher.device), active: false }); },
      (w: ReturnType<typeof world>) => { w.answers.introspect = token({ scope: scope(w.publisher.device), sub: "01OTHERACTOR" }); },
      (w: ReturnType<typeof world>) => { w.answers.introspect = token({ scope: scope(w.publisher.device), iss: "https://other.test/" }); },
      (w: ReturnType<typeof world>) => { w.answers.introspect = token({ scope: scope(other) }); },
      (w: ReturnType<typeof world>) => { w.answers.introspect = token({ scope: scope(w.publisher.device) + " urn:matrix:client:device:" + other }); },
      (w: ReturnType<typeof world>) => { w.answers.introspect = token({ scope: "urn:matrix:client:device:" + w.publisher.device }); },
      (w: ReturnType<typeof world>) => { w.answers.introspect = token({ scope: scope(w.publisher.device) + " urn:mas:admin" }); },
      (w: ReturnType<typeof world>) => { w.answers.introspect = token({ scope: scope(w.publisher.device), exp: Math.floor(Date.now()/1000)+800 }); },
      (w: ReturnType<typeof world>) => { w.answers.whoami.is_guest = true; },
      (w: ReturnType<typeof world>) => { w.answers.whoami.user_id = "@owner:authority.test"; },
      (w: ReturnType<typeof world>) => { w.answers.whoami.device_id = other; },
      // MAS and Synapse agree with each other, but on a device that is not the registered publisher.
      (w: ReturnType<typeof world>) => { w.answers.whoami.device_id = other; w.answers.introspect = token({ scope: scope(other) }); },
    ]) {
      const w = world();
      change(w);
      assert.deepEqual(await w.publish(), { outcome: "refused", reason: "stale_authority" });
      assert.ok(!w.events.includes("sql:lease") && !w.events.includes("sql:current") && w.sent.length === 0);
      assert.deepEqual([w.dispositions, w.records, w.revoked, w.outbox.session], [["permanent"], [["refused", null]], ["01FRESH"], null]);
    }
  });

  it("an unreachable MAS or Synapse check leaves the row for an ordinary retry with a new session", async () => {
    const w = world();
    w.answers.introspect = async () => { throw Error("MAS unavailable"); };
    assert.deepEqual(await w.publish(), { outcome: "pending" });
    assert.deepEqual([w.effects(), w.dispositions, w.records, w.outbox.session],
      [["sql:publisher", "mas:create", "rpc:publisher_session", "mas:introspect", "mas:revoke", "rpc:publisher_session_clear"], [], [], null]);
  });

  it("a refused pinned lease or final read releases no PUT", async () => {
    const lease = world();
    lease.answers.leaseRefused = true;
    assert.deepEqual(await lease.publish(), { outcome: "refused", reason: "stale_authority" });
    assert.deepEqual([lease.sent, lease.events.includes("sql:current"), lease.records, lease.revoked], [[], false, [["refused", null]], ["01FRESH"]]);
    for (const answer of [false, null, "true"]) {
      const w = world();
      w.answers.current = answer;
      assert.deepEqual(await w.publish(), { outcome: "refused", reason: "stale_authority" });
      assert.deepEqual([w.sent, w.effects().slice(-4), w.dispositions, w.records, w.outbox.session],
        [[], ["sql:lease", "sql:current", "mas:revoke", "rpc:publisher_session_clear"], ["permanent"], [["refused", null]], null]);
    }
  });

  it("only the verified bearer may carry the PUT", async () => {
    const w = world();
    let reads = 0;
    w.answers.create = async () => ({ data: { id: "01FRESH", attributes: { expires_at: new Date(w.now + 600000).toISOString(),
      get access_token() { return reads++ ? "unverified-token" : "fresh-token"; } } } });
    assert.deepEqual(await w.publish(), { outcome: "refused", reason: "stale_authority" });
    // The mismatch is caught before the final read, so no bytes and no further SQL follow the lease.
    assert.deepEqual([w.sent, w.effects().slice(-3), w.records], [[], ["sql:lease", "mas:revoke", "rpc:publisher_session_clear"], [["refused", null]]]);
  });

  it("an unanswered PUT stays unknown and is not sent again", async () => {
    const w = world();
    w.answers.reply = async () => { throw Error("lost acknowledgement"); };
    assert.deepEqual(await w.publish(), { outcome: "refused", reason: "uncertain" });
    assert.deepEqual(await w.publish(), { outcome: "refused", reason: "uncertain" });
    assert.deepEqual([w.sent.length, w.dispositions, w.records, w.outbox.state], [1, ["uncertain"], [["unknown", null]], "sending"]);
  });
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
    const expiry = Math.floor(Date.now() / 1000) + 600;
    const mas = { created: 0, revoked: 0, onCreate: async () => {}, status: async (): Promise<"active"> => "active" };
    // What real MAS and Synapse would report for a session minted for the registered publisher.
    const publisher = async () => one("select p.device_id,a.mas_user from atum_private.agent_home_publication_publishers p " +
      "join atum.matrix_agents a on a.principal=p.agent_principal where p.agent_principal=$1", [agent]);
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
        userStatus: () => mas.status(),
        introspect: async () => ({ active: true, sub: (await publisher()).mas_user, token_type: "access_token",
          exp: expiry, nbf: 1,
          scope: "urn:matrix:client:api:* urn:matrix:client:device:" + (await publisher()).device_id }),
        session: async (action: string) => {
          if (action !== "create") { mas.revoked++; return null; }
          mas.created++;
          await mas.onCreate();
          return { data: { id: "01PUBLISHER" + mas.created, attributes: { access_token: "synthetic-publisher",
            expires_at: new Date(expiry * 1000).toISOString() } } };
        },
      } as unknown as Gate["mas"],
      fetch: async (input, init) => {
        if (String(input).endsWith("/account/whoami")) return Response.json({ user_id: v.agentUserId, device_id: (await publisher()).device_id });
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
    const connect = a.gate.connect;
    let lost = false;
    a.gate.connect = async () => {
      const client = await connect();
      let lease = false;
      return { ...client, async query(text, values) {
        const result = await client.query(text, values);
        if (text.includes("personal_mac_publication_lease(")) lease = true;
        if (lease && text === "commit") { lost = true; throw Error("lost acknowledgement"); }
        return result;
      } };
    };
    assert.deepEqual(await a.publish(), { outcome: "pending" });
    assert.equal(lost, true);
    a.gate.connect = connect;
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
    // The stale worker pauses before it has reserved a mint. Only the
    // successor may create a session, and its send must not be closed.
    a.mas.status = async () => {
      a.mas.status = async () => "active";
      await pool.query("update atum_private.agent_home_publication_outbox set lease_expires_at=clock_timestamp()-interval '1 second' where outbox_id=$1",
        [a.file.outboxId]);
      successor = a.publish();
      await Promise.race([sending, successor]);
      return "active";
    };
    const stale = await a.publish().finally(release);
    const result = await successor;
    assert.deepEqual(stale, { outcome: "pending" });
    assert.deepEqual(result, { outcome: "published", publishedEvent: "$success" });
    assert.deepEqual([(await a.row()).publish, (await a.outbox()).state], ["completed", "published"]);
    assert.deepEqual(await a.publish(), result);
    assert.deepEqual([a.sent.length, a.mas.created, a.mas.revoked], [1, 1, 1]);
  });

  it("an expired lease during session creation leaves the replacement waiting until cleanup", async () => {
    const a = await turn("$creating");
    let next: Awaited<ReturnType<typeof a.publish>> | undefined;
    a.mas.onCreate = async () => {
      a.mas.onCreate = async () => {};
      await pool.query("update atum_private.agent_home_publication_outbox set lease_expires_at=clock_timestamp()-interval '1 second' where outbox_id=$1",
        [a.file.outboxId]);
      next = await a.publish();
    };
    assert.deepEqual(await a.publish(), { outcome: "pending" });
    assert.deepEqual(next, { outcome: "pending" });
    assert.deepEqual([a.mas.created, a.mas.revoked, a.sent.length, (await a.row()).publish], [1, 1, 0, "started"]);
    await pool.query("update atum_private.agent_home_publication_outbox set next_attempt_at=clock_timestamp() where outbox_id=$1", [a.file.outboxId]);
    assert.equal((await a.publish()).outcome, "published");
    assert.deepEqual([a.mas.created, a.mas.revoked, a.sent.length], [2, 2, 1]);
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
    // Fails before the mint is reserved, so nothing is left to reconcile.
    a.mas.status = async () => { throw Error("MAS unavailable"); };
    assert.deepEqual(await a.publish(), { outcome: "pending" });
    assert.deepEqual([a.sent.length, (await a.row()).publish, (await a.outbox()).state], [0, "started", "admitted"]);
    a.mas.status = async () => "active";
    // Still inside the worker's own backoff.
    assert.deepEqual(await a.publish(), { outcome: "pending" });
    await pool.query("update atum_private.agent_home_publication_outbox set next_attempt_at=clock_timestamp() where outbox_id=$1", [a.file.outboxId]);
    const result = await a.publish();
    assert.equal(result.outcome, "published");
    assert.deepEqual([a.sent.length, (await a.row()).publish, (await a.outbox()).state], [1, "completed", "published"]);
  });

  it("a mint that MAS did not confirm closes the turn and is not repeated", async () => {
    const a = await turn("$unminted");
    a.mas.onCreate = async () => { throw Error("lost reply"); };
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "no_effect" });
    a.mas.onCreate = async () => {};
    assert.deepEqual(await a.publish(), { outcome: "refused", reason: "no_effect" });
    assert.deepEqual([a.sent.length, a.mas.created, (await a.row()).publish, (await a.outbox()).state], [0, 1, "refused", "refused"]);
    const other = await turn("$cannot-mint");
    assert.deepEqual(await other.publish(), { outcome: "pending" });
    assert.deepEqual([other.mas.created, other.sent.length, (await other.outbox()).state], [0, 0, "admitted"]);
  });

  it("never used the general claim or the receipts sweep", () => {
    assert.ok(calls.includes("agent_home_publication_claim_one"));
    assert.ok(!calls.includes("agent_home_publication_claim") && !calls.includes("agent_home_publication_receipts_sweep"));
  });
});
