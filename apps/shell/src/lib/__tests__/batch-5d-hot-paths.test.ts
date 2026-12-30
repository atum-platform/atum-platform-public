// @vitest-environment node
import { createHash } from "node:crypto";
import { execFileSync as childExecFileSync } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));

import {
  COMPANY_BASE_MAC_CONTRACT_HEADER,
  COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE,
  CHAT_MEMORY_ENDPOINT,
} from "@atum/protocol";
import { matrixAppWorkspace } from "../matrix-app-workspace";
import { resetAppManifestIconCache } from "../app-manifest";
import { resetAppRegistryListingCache } from "../app-registry";
import { resetRosterPlaceholderCache } from "../roster-placeholders";
import { chatView, type MatrixHttp } from "../chat-view";
import { companyHostRoute } from "../company-host";
import { companyAIEventReader } from "../company-verified-event";
import { createMintRoute } from "../connection-mint";
import { bridgeHeader, bridgeVersion, type ConnectionServices } from "../connection-device-flow";
import { configuredConnectionTransports, connectionTransportConfig } from "../connection-transport";
import { sealProviderKey } from "../provider-connection-custody";
import { workOperation } from "../work-route";
import { listAgentSources, type AgentSourceRegistration } from "../agent-sources";
import { matrixCompanyBaseMac } from "../company-base-mac";
import { matrixChatMemory } from "../chat-memory-route";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "../matrix-authority";
import { hostBinding } from "../../../../../spec/company-host/fixtures";
import { catalogFixture, uuidFor } from "./app-registry-catalog-fixture";

const PRINCIPAL = "5d000000-0000-4000-8000-000000000001";
const AGENT = "5d000000-0000-4000-8000-000000000002";
const COMPANY = "5d000000-0000-4000-8000-000000000003";
const DEVICE = "5d000000-0000-4000-8000-000000000004";
const ISSUER = "https://mas.batch5d.test/";

function barrier(count: number) {
  let arrived = 0;
  let release!: () => void;
  const done = new Promise<void>(resolve => { release = resolve; });
  return {
    async arrive() {
      arrived += 1;
      if (arrived >= count) release();
      await done;
    },
    get arrived() { return arrived; },
  };
}

afterEach(() => {
  resetAppRegistryListingCache();
  resetRosterPlaceholderCache();
  resetAppManifestIconCache();
});

describe("Batch 5D Deliverable 1: matrix-app-workspace cold-start concurrency & 0680 batch RPC", () => {
  it("runs rosterPolicy + readRosterPlaceholders concurrently, uses 0680 batch RPC, and falls back only on wrapper-scoped 42883/PGRST202", async () => {
    const f = catalogFixture({ mode: "enforce" });
    f.add("river", { rosterOrder: 1 });
    f.add("delta", { rosterOrder: 2 });

    const syncGate = barrier(2);
    f.state.rpc.check_rate_limit = () => ({ data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null });
    type RpcMock = (args: Record<string, unknown>) => { data: unknown; error: unknown };
    f.state.rpc.roster_policy_effective = (async () => {
      await syncGate.arrive();
      return { data: { audience: "public", entries: [] }, error: null };
    }) as unknown as RpcMock;
    f.state.rpc.app_catalog_placeholders_read = (async () => {
      await syncGate.arrive();
      return { data: [], error: null };
    }) as unknown as RpcMock;
    f.state.rpc.matrix_app_connection_states_batch = args => ({
      data: Object.fromEntries(((args.target_app_ids as string[]) ?? []).map(id => [id, {
        state: "never_linked", readiness: "not_linked", connection_required: true, available: true,
      }])),
      error: null,
    });
    f.state.rpc.matrix_app_connection_state = () => ({
      data: { state: "never_linked", readiness: "not_linked", connection_required: true, available: true }, error: null,
    });

    const owner = { principal: PRINCIPAL, issuer: ISSUER, subject: "owner" } as never;
    const workspace = matrixAppWorkspace(() => f.service, () => ({
      NODE_ENV: "test",
      ...f.environment,
      ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
      ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://atum.example",
    }));

    const catalog = await workspace(owner, "apps", undefined, new Request("https://atum.example/api/matrix/v1/apps"), "desktop") as {
      apps: Array<{ app: string }>;
    };
    expect(syncGate.arrived).toBe(2);
    expect(catalog.apps.map(a => a.app)).toEqual(["river", "delta"]);
    expect(f.rpcNames().filter(n => n === "matrix_app_connection_states_batch")).toHaveLength(1);
    expect(f.rpcNames().filter(n => n === "matrix_app_connection_state")).toHaveLength(0);

    // Wrapper-scoped PGRST202 falls back cleanly to per-app matrix_app_connection_state.
    f.calls.length = 0;
    f.state.rpc.matrix_app_connection_states_batch = () => ({
      data: null,
      error: { code: "PGRST202", message: "Could not find the function atum.matrix_app_connection_states_batch" },
    });
    const fallbackCatalog = await workspace(owner, "apps", undefined, new Request("https://atum.example/api/matrix/v1/apps"), "desktop") as {
      apps: Array<{ app: string }>;
    };
    expect(fallbackCatalog.apps.map(a => a.app)).toEqual(["river", "delta"]);
    expect(f.rpcNames().filter(n => n === "matrix_app_connection_state")).toHaveLength(2);

    // Inner 42883 (different function name) MUST NOT fall back -> fails closed 503.
    f.calls.length = 0;
    f.state.rpc.matrix_app_connection_states_batch = () => ({
      data: null,
      error: { code: "42883", message: "function atum_private.app_connection_state_owned(uuid, uuid, uuid) does not exist" },
    });
    await expect(
      workspace(owner, "apps", undefined, new Request("https://atum.example/api/matrix/v1/apps"), "desktop"),
    ).rejects.toMatchObject({ status: 503 });
    expect(f.rpcNames().filter(n => n === "matrix_app_connection_state")).toHaveLength(0);
  });
});

describe("Batch 5D Deliverable 2: chat-view concurrent searchVariants & deduped posCache", () => {
  it("runs Vietnamese searchVariants concurrently and deduplicates in-flight /context calls in posCache", async () => {
    const searchGate = barrier(2);
    const contextCalls: string[] = [];
    const http: MatrixHttp = async (method, path, options = {}) => {
      const decoded = decodeURIComponent(path);
      if (method === "GET" && decoded === "/_matrix/client/v3/sync") {
        return {
          status: 200,
          json: {
            next_batch: "s500",
            rooms: {
              join: {
                "!r1:test": {
                  state: { events: [{ type: "m.room.name", state_key: "", content: { name: "Room 1" } }] },
                  timeline: {
                    events: [{
                      type: "m.room.message",
                      event_id: "$edit1",
                      sender: "@alice:test",
                      origin_server_ts: 1_792_000_000_000,
                      content: {
                        msgtype: "m.text",
                        body: "* updated",
                        "m.relates_to": { rel_type: "m.replace", event_id: "$orig1" },
                        "m.new_content": { msgtype: "m.text", body: "đồng ý" },
                      },
                    }],
                  },
                  summary: { "m.joined_member_count": 2 },
                },
              },
            },
          },
        };
      }
      if (method === "POST" && decoded === "/_matrix/client/v3/search") {
        await searchGate.arrive();
        const term = (options.body as any)?.search_categories?.room_events?.search_term;
        return {
          status: 200,
          json: {
            search_categories: {
              room_events: {
                highlights: [term],
                results: [
                  {
                    result: {
                      type: "m.room.message",
                      room_id: "!r1:test",
                      event_id: "$hit1",
                      sender: "@alice:test",
                      origin_server_ts: 1_792_000_000_100,
                      content: { msgtype: "m.text", body: `Matched ${term}` },
                    },
                  },
                ],
              },
            },
          },
        };
      }
      const ctxMatch = /^\/_matrix\/client\/v3\/rooms\/(.+)\/context\/(.+)$/.exec(decoded);
      if (method === "GET" && ctxMatch) {
        contextCalls.push(ctxMatch[2]!);
        const pos = ctxMatch[2] === "$orig1" ? 50 : 250;
        return {
          status: 200,
          json: {
            start: `s${pos}`,
            event: { room_id: ctxMatch[1], event_id: ctxMatch[2] },
          },
        };
      }
      throw new Error(`unexpected ${method} ${decoded}`);
    };

    const memoryPolicy = {
      revision: 1,
      rooms: new Map([
        ["!r1:test", { roomId: "!r1:test", state: "included" as const, generation: 1, resumePosition: 100 }],
      ]),
    };

    // Vietnamese non-ASCII query runs both case variants concurrently through searchGate.
    const searchRes = await chatView(
      { http, ownerUserId: "@owner:test", memoryPolicy },
      { op: "search", query: "đồng" },
    );
    expect(searchGate.arrived).toBe(2);
    expect("hits" in searchRes && searchRes.hits).toHaveLength(1);
    expect(contextCalls).toEqual(["$hit1"]);

    // List checks edit target boundary ($orig1 pos=50 <= 100 drops preview cleanly).
    contextCalls.length = 0;
    const listRes = await chatView(
      { http, ownerUserId: "@owner:test", memoryPolicy },
      { op: "list" },
    );
    expect("rooms" in listRes && listRes.rooms[0]?.last).toBeNull();
    expect(contextCalls).toEqual(["$edit1", "$orig1"]);
  });
});

describe("Batch 5D Deliverable 3: company-host & company-verified-event concurrency", () => {
  it("runs enrollments(false)+enrollments(true) concurrently, calls binding() once, and rechecks live readers after source verification in turn mode", async () => {
    const enrollGate = barrier(2);
    const hostDigest = createHash("sha256").update("host-secret").digest("hex");
    const enrolled = {
      computer: hostBinding.computer,
      incarnation: hostBinding.incarnation,
      digest: hostDigest,
      owners: [hostBinding.owner],
    };
    let bindingCalls = 0;
    let roomStateCalls = 0;

    const bindingRoute = companyHostRoute({
      companyS2RuntimeEnabled: () => true,
      enrollments: async () => {
        await enrollGate.arrive();
        return [enrolled];
      },
      rpc: async (name) => {
        if (name === "company_host_binding") {
          bindingCalls += 1;
          return hostBinding;
        }
        throw new Error(`unexpected rpc ${name}`);
      },
      verifyEvidence: async () => ({}),
    }, "binding");

    const bindRes = await bindingRoute(new Request("https://shell.test/binding", {
      method: "POST",
      headers: {
        [bridgeHeader]: bridgeVersion,
        "x-atum-company-host": "1",
        "content-type": "application/json",
        authorization: "Bearer host-secret",
        "x-atum-runtime-credential": "runtime-secret",
        "x-atum-computer": hostBinding.computer,
        "x-atum-incarnation": hostBinding.incarnation,
      },
      body: "{}",
    }));
    expect(bindRes.status).toBe(200);
    expect(enrollGate.arrived).toBe(2);
    expect(bindingCalls).toBe(1);

    // The earlier snapshot must never stand in for the final live reader check.
    const nowMs = 1_700_000_000_000;
    const channelRoom = "!ch5d:test";
    const channelId = "5d000000-0000-4000-8000-000000000099";
    const reusedSnapshot = {
      state: [
        {
          type: "m.room.create",
          state_key: "",
          sender: "@mgr:test",
          content: {
            type: "io.atum.company_channel.v1",
            room_version: "11",
            "io.atum.company_channel": { companyId: hostBinding.companyId, channelId },
          },
        },
        { type: "m.room.history_visibility", state_key: "", sender: "@mgr:test", content: { history_visibility: "shared" } },
        { type: "m.room.member", state_key: "@member:test", sender: "@member:test", content: { membership: "join" } },
        { type: "m.room.member", state_key: "@agent:test", sender: "@agent:test", content: { membership: "join" } },
        { type: "m.room.member", state_key: "@mgr:test", sender: "@mgr:test", content: { membership: "join" } },
      ],
    };
    const turnRoute = companyHostRoute({
      companyS2RuntimeEnabled: () => true,
      now: () => nowMs,
      enrollments: async () => [enrolled],
      rpc: async (name) => {
        if (name === "company_host_binding") return hostBinding;
        if (name === "company_turn_readers") {
          return {
            schemaVersion: 1,
            audience: "company",
            room: channelRoom,
            channelId,
            agentUserId: "@agent:test",
            historyVisibility: "shared",
            managerUserId: "@mgr:test",
            memberUserIds: ["@member:test"],
            serviceUserIds: [],
          };
        }
        if (name === "company_turn") return { state: "reserved", thread: "$root1" };
        throw new Error(`unexpected rpc ${name}`);
      },
      verifyEvidence: async () => ({}),
      verifySource: async () => {
        const src: Record<string, unknown> = {
          room: channelRoom,
          event: "$ev1",
          channelId,
          memberPrincipal: PRINCIPAL,
          admissionGeneration: 2,
          channelGeneration: 4,
          threadRootEventId: "$root1",
          originServerTs: nowMs - 1_000,
          senderUserId: "@member:test",
        };
        Object.defineProperty(src, Symbol.for("atum.company-host.verified-source-room-state.v1"), {
          value: reusedSnapshot,
          enumerable: false,
        });
        return src;
      },
      roomState: async () => {
        roomStateCalls += 1;
        return roomStateCalls === 1 ? reusedSnapshot : null;
      },
    }, "turn");

    const reserve = () => turnRoute(new Request("https://shell.test/turn", {
      method: "POST",
      headers: {
        [bridgeHeader]: bridgeVersion,
        "x-atum-company-host": "1",
        "content-type": "application/json",
        authorization: "Bearer host-secret",
        "x-atum-runtime-credential": "runtime-secret",
        "x-atum-computer": hostBinding.computer,
        "x-atum-incarnation": hostBinding.incarnation,
      },
      body: JSON.stringify({
        room: channelRoom,
        event: "$ev1",
        phase: "reserve",
        request: { capabilityDigest: "a".repeat(64) },
      }),
    }));
    expect((await reserve()).status).toBe(200);
    expect((await reserve()).status).toBe(403);
    expect(roomStateCalls).toBe(2);
  });

  it("parallelizes roomState+roomEvent and both verifiedParent lookups in company-verified-event", async () => {
    const initialGate = barrier(2);
    const parentGate = barrier(2);
    const room = "!ch5d:test";
    const channelId = "5d000000-0000-4000-8000-000000000088";
    const baseState = {
      state: [
        {
          type: "m.room.create",
          state_key: "",
          sender: "@mgr:test",
          content: {
            type: "io.atum.company_channel.v1",
            room_version: "11",
            "io.atum.company_channel": { companyId: COMPANY, channelId },
          },
        },
        { type: "m.room.history_visibility", state_key: "", sender: "@mgr:test", content: { history_visibility: "shared" } },
        { type: "m.room.member", state_key: "@member:test", sender: "@member:test", content: { membership: "join" } },
        { type: "m.room.member", state_key: "@agent:test", sender: "@agent:test", content: { membership: "join" } },
      ],
    };

    const read = companyAIEventReader({
      synapse: {
        roomState: async () => {
          await initialGate.arrive();
          return baseState;
        },
        roomEvent: async (_roomId, eventId) => {
          if (eventId === "$ev1") {
            await initialGate.arrive();
            return {
              start: "t1-1",
              end: "t2-2",
              state: baseState.state,
              event: {
                event_id: "$ev1",
                room_id: room,
                sender: "@member:test",
                type: "m.room.message",
                origin_server_ts: 1_761_600_000_000,
                content: {
                  msgtype: "m.text",
                  body: "hello",
                  "m.mentions": { user_ids: ["@agent:test"] },
                  "m.relates_to": {
                    rel_type: "m.thread",
                    event_id: "$root1",
                    "m.in_reply_to": { event_id: "$reply1" },
                  },
                },
              },
            };
          }
          await parentGate.arrive();
          return {
            start: "t1-1",
            end: "t1-2",
            state: baseState.state,
            event: {
              event_id: eventId,
              room_id: room,
              sender: "@member:test",
              type: "m.room.message",
              origin_server_ts: 1_761_599_000_000,
              content: { msgtype: "m.text", body: "parent" },
            },
          };
        },
      },
      rpc: async () => ({
        schemaVersion: 1,
        companyId: COMPANY,
        channelId,
        roomId: room,
        senderPrincipal: PRINCIPAL,
        senderMemberRef: "A".repeat(43),
        senderUserId: "@member:test",
        agentPrincipal: AGENT,
        agentUserId: "@agent:test",
        requesterMembershipEpoch: 1,
        channelAdmissionGeneration: 1,
        authorityGeneration: 1,
        channelGeneration: 1,
      }),
    });

    const verified = await read({
      executorId: DEVICE,
      roomId: room,
      eventId: "$ev1",
      controller: AGENT,
      credentialDigest: "d".repeat(64),
    }) as Record<string, unknown>;
    expect(initialGate.arrived).toBe(2);
    expect(parentGate.arrived).toBe(2);
    expect(verified.threadRootEventId).toBe("$root1");
    expect(verified.inReplyToEventId).toBe("$reply1");
  });
});

describe("Batch 5D Deliverable 4: connection-mint 7->3 authorizeRuntime & mTLS keep-alive socket reuse", () => {
  it("calls authorizeRuntime exactly 3 times for cached Codex mint (and 4 with borrowOpenCode) when oauth.authorizeComputer === authorizeRuntime", async () => {
    const custody = { sealingKey: Buffer.alloc(32, 9), keyVersion: 1 };
    const jwt = `h.${Buffer.from(JSON.stringify({ iat: 1, exp: 4_000_000_000 })).toString("base64url")}.s`;
    const authority = {
      owner: PRINCIPAL,
      agent: AGENT,
      audience: "owner",
      generation: 4,
      computer: DEVICE,
      incarnation: COMPANY,
    };

    let authCalls = 0;
    const authorizeRuntime = async () => {
      authCalls += 1;
      return true;
    };
    const sealed = sealProviderKey(
      JSON.stringify({
        access_token: jwt,
        refresh_token: "ref",
        expires_at_ms: 4_000_000_000_000,
        lifetime_seconds: 3600,
      }),
      custody,
      "openai_codex",
      PRINCIPAL,
    );

    const services: ConnectionServices = {
      resumeAccount: async () => true,
      authorizeOwner: async () => true,
      oauth: {
        custody,
        authorizeComputer: authorizeRuntime,
        tokenEndpoint: async () => { throw new Error("unexpected refresh"); },
        rpc: async () => ({ state: "cached", sealed, connectionId: AGENT, revision: 2 }),
      },
      authenticateOwner: async () => PRINCIPAL,
      authenticateSupervisor: async () => authority,
      authorizeRuntime,
      receipts: { execute: async (_k, _f, work) => work() },
      deviceInterval: async () => true,
      devicePost: async () => Response.json({}),
      drainAccount: async () => true,
      status: async () => ({ state: "disconnected" }),
      resolveStop: async () => { throw new Error("unused"); },
      stop: async () => Response.json({}),
      claimMint: async () => true,
    };

    const req = () => new Request("https://shell.test/mint", {
      method: "POST",
      headers: { [bridgeHeader]: bridgeVersion, "idempotency-key": COMPANY },
    });

    const res = await createMintRoute(services)(req());
    expect(res.status).toBe(200);
    expect(authCalls).toBe(3);

    // With borrowOpenCode (real post-seam I/O), exactly 4 calls (including post-OpenCode fence).
    authCalls = 0;
    services.borrowOpenCode = async () => ({ api_key: "oc_key", revision: 1 });
    const resWithOpenCode = await createMintRoute(services)(req());
    expect(resWithOpenCode.status).toBe(200);
    expect(authCalls).toBe(4);
  });

  it("reuses a single mTLS keep-alive socket across multiple requests via dedicated https.Agent", async () => {
    const dir = mkdtempSync(join(tmpdir(), "batch-5d-mtls-"));
    const cert = join(dir, "cert.pem");
    const key = join(dir, "key.pem");
    const credential = join(dir, "credential");
    let server: ReturnType<typeof createServer> | undefined;
    try {
      childExecFileSync(
        "openssl",
        ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-days", "1",
          "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"],
        { stdio: "ignore" },
      );
      writeFileSync(credential, "synthetic_shell_credential_1234567890", { mode: 0o600 });
      let tlsConnections = 0;
      server = createServer(
        { cert: readFileSync(cert), key: readFileSync(key), ca: readFileSync(cert), requestCert: true, rejectUnauthorized: true },
        async (_req, res) => {
          res.setHeader("X-Atum-Contract-Version", bridgeVersion);
          res.setHeader("content-type", "application/json");
          res.end(JSON.stringify({ contract_version: bridgeVersion, data: { ok: true } }));
        },
      );
      server.on("secureConnection", () => { tlsConnections += 1; });
      server.listen(0, "localhost");
      await once(server, "listening");
      const port = (server.address() as { port: number }).port;
      const url = `https://localhost:${port}`;
      const transport = configuredConnectionTransports(connectionTransportConfig({
        ATUM_HOST_BRIDGE_URL: url,
        ATUM_G14_URL: url,
        ATUM_SHELL_MTLS_CERT_FILE: cert,
        ATUM_SHELL_MTLS_KEY_FILE: key,
        ATUM_HOST_BRIDGE_CA_FILE: cert,
        ATUM_SHELL_BRIDGE_CREDENTIAL_FILE: credential,
      }));
      try {
        await transport.control("drain", { owner: PRINCIPAL, requestId: AGENT });
        await transport.control("drain", { owner: PRINCIPAL, requestId: AGENT });
        await transport.control("resume", { owner: PRINCIPAL, requestId: AGENT });
        expect(tlsConnections).toBe(1);
      } finally {
        transport.destroy();
      }
    } finally {
      if (server) await new Promise<void>(resolve => server!.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("Batch 5D Deliverable 5: work-route & agent-sources concurrency", () => {
  it("runs Company Work entitlement and host proof concurrently while preserving capability_off precedence over bad_host_proof", async () => {
    const syncGate = barrier(2);
    const rpc: Rpc = async (name) => {
      if (name === "roster_policy_effective") {
        await syncGate.arrive();
        return { audience: "public", entries: [] };
      }
      if (name === "work_phone_device_identity") {
        await syncGate.arrive();
        return null;
      }
      throw new Error(`unexpected rpc ${name}`);
    };

    const body = {
      operation: "company_work_host_sync",
      linkEpoch: 1,
      lastAppliedSeq: 0,
      hostProof: {
        proof: {
          op: "company_work_host_sync",
          deviceServiceId: DEVICE,
          enrollmentEpoch: 1,
          designation: { id: COMPANY, epoch: 1 },
          linkEpoch: 1,
          bodySha256: createHash("sha256").update(JSON.stringify({ lastAppliedSeq: 0, linkEpoch: 1 })).digest("hex"),
          nonce: "n".repeat(32),
          iat: 1_700_000_000,
        },
        signature: "A".repeat(86),
      },
    };

    await expect(
      workOperation(rpc, PRINCIPAL, body, null, false, false, false, false, {
        nowMs: () => 1_700_000_000_000,
        companyWorkEnabled: () => true,
        companyWorkTargetAudience: () => "internal",
      }),
    ).rejects.toMatchObject({ code: "capability_off" });
    expect(syncGate.arrived).toBe(2);
  });

  it("parallelizes verifyAppRoom in listAgentSources while preserving deterministic order", async () => {
    const roomGate = barrier(2);
    const app1 = uuidFor(501, 1);
    const app2 = uuidFor(501, 2);
    const template = {
      id: "chat",
      kind: "matrix.bot-room",
      optOutGate: "team_spaces" as const,
      revision: 1,
      readCapabilities: [{ operationRef: "matrix.read_scoped_room", backgroundSafe: true }],
      scan: { operationRef: "matrix.read_scoped_room", cursorSemantics: "opaque-v1" as const },
      provenanceTags: ["app-declared"],
      policyTags: ["owner-only"],
    };
    const regs: AgentSourceRegistration[] = [
      { appId: app1, specialist: { id: "alpha" }, agentSources: [template] },
      { appId: app2, specialist: { id: "beta" }, agentSources: [template] },
    ];
    const owner: DomainIdentity = { issuer: ISSUER, subject: "OWNER", principal: PRINCIPAL };
    const snapshot = {
      profile: "atum.agent-source-authorities/1",
      ownerPrincipal: PRINCIPAL,
      agentPrincipal: AGENT,
      gateRevision: 1,
      gates: { google: true, folders: true, messages: true, browser: true, location: true, team_spaces: true },
      authorities: [
        { resolver: "google_owner", availability: "available", connectionRef: `google:${PRINCIPAL}`, scopeRef: `google:${PRINCIPAL}`, authorityRevision: 1 },
        { resolver: "matrix_owner", availability: "available", connectionRef: `matrix:${PRINCIPAL}`, scopeRef: `matrix-owner:${PRINCIPAL}`, authorityRevision: 1 },
        { resolver: "conversation", availability: "available", connectionRef: `matrix:${PRINCIPAL}`, scopeRef: "matrix-room:" + "a".repeat(64), authorityRevision: 1 },
        { resolver: "agent_home", availability: "available", connectionRef: `home:${AGENT}`, scopeRef: `home:${AGENT}`, authorityRevision: 1 },
        { resolver: "mac_home", availability: "available", deviceServiceId: DEVICE, connectionRef: `device:${DEVICE}`, scopeRef: `home:${AGENT}`, authorityRevision: 1 },
        { resolver: "matrix_owner_room", integrationRef: "beta", appId: app2, roomId: "!beta:test", botUserId: "@beta:test", availability: "available", connectionRef: `matrix:${PRINCIPAL}`, scopeRef: "matrix-room:" + "b".repeat(64), authorityRevision: 2 },
        { resolver: "matrix_owner_room", integrationRef: "alpha", appId: app1, roomId: "!alpha:test", botUserId: "@alpha:test", availability: "available", connectionRef: `matrix:${PRINCIPAL}`, scopeRef: "matrix-room:" + "c".repeat(64), authorityRevision: 2 },
      ],
    };

    const projected = await listAgentSources({
      rpc: async () => snapshot,
      registrations: () => regs,
      verifyAppRoom: async (_owner, roomId) => {
        await roomGate.arrive();
        return roomId === "!alpha:test";
      },
    }, owner, AGENT);

    expect(roomGate.arrived).toBe(2);
    const appSources = projected.access.sources.filter(s => s.descriptor.id.startsWith("app:"));
    expect(appSources.map(s => [s.descriptor.id, s.availability])).toEqual([
      [`app:${app1}:chat`, "available"],
      [`app:${app2}:chat`, "not_authorized"],
    ]);
  });
});

describe("Batch 5D Deliverable 7: 0680 fallback coverage for company-base-mac and chat-memory-route", () => {
  it("company-base-mac falls back on PGRST202/42883 wrapper miss and fails closed on inner 42883", async () => {
    const makeMas = () => ({
      introspect: async () => ({
        active: true,
        token_type: "access_token",
        scope: "openid",
        client_id: "desktop-client",
        sub: "sub-5d",
        exp: Math.floor(Date.now() / 1000) + 600,
        nbf: Math.floor(Date.now() / 1000) - 60,
        iss: ISSUER,
      }),
    });
    const statusPayload = {
      ok: true,
      actorRole: "owner",
      status: {
        companyId: COMPANY, state: "unset", epoch: 0, ready: false, expired: false, heartbeatFresh: false,
        deviceServiceId: null, enrollmentEpoch: null, enrollmentId: null, environmentId: null,
        environmentKeySha256: null, endpoint: null, custodianPrincipal: null, expiresAt: null,
        lastHeartbeatAt: null, clearReason: null, updatedBy: null, updatedAt: null,
      },
    };

    const calls: string[] = [];
    const fallbackRpc: Rpc = async (name) => {
      calls.push(name);
      if (name === "company_base_mac_admitted") {
        throw Object.assign(new MatrixAuthorityError(503), { code: "PGRST202", missingRpc: "company_base_mac_admitted" });
      }
      if (name === "matrix_resolve_principal") return { principal: PRINCIPAL };
      if (name === "company_base_mac_status") return statusPayload;
      throw new Error(`unexpected ${name}`);
    };
    const handler = matrixCompanyBaseMac(
      { issuer: ISSUER, nativeClientId: "desktop-client" },
      makeMas(),
      fallbackRpc,
      { enabled: () => true },
    );
    const req = () => new Request(`https://atum.test/api/matrix/v1/companies/${COMPANY}/base-mac`, {
      method: "GET",
      headers: {
        authorization: "Bearer tok",
        [COMPANY_BASE_MAC_CONTRACT_HEADER]: COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE,
      },
    });
    expect((await handler(req(), COMPANY)).status).toBe(200);
    expect(calls).toEqual(["company_base_mac_admitted", "matrix_resolve_principal", "company_base_mac_status"]);

    const innerCalls: string[] = [];
    const innerHandler = matrixCompanyBaseMac(
      { issuer: ISSUER, nativeClientId: "desktop-client" },
      makeMas(),
      async (name) => {
        innerCalls.push(name);
        throw Object.assign(new Error("function atum.company_base_mac_status(uuid, uuid, integer) does not exist"), { code: "42883" });
      },
      { enabled: () => true },
    );
    expect((await innerHandler(req(), COMPANY)).status).toBe(503);
    expect(innerCalls).toEqual(["company_base_mac_admitted"]);
  });

  it("chat-memory-route list GET falls back on PGRST202/42883 wrapper miss and fails closed on inner 42883", async () => {
    const mas = {
      introspect: async () => ({
        active: true,
        token_type: "access_token",
        scope: "openid",
        client_id: "desktop-client",
        sub: "sub-5d",
        exp: Math.floor(Date.now() / 1000) + 600,
        nbf: Math.floor(Date.now() / 1000) - 60,
        iss: ISSUER,
      }),
      session: async () => { throw new Error("unused"); },
      userMatrixId: async () => "@owner:test",
    };

    const calls: string[] = [];
    const fallbackHandler = matrixChatMemory({
      config: { issuer: ISSUER, nativeClientId: "desktop-client" },
      mas,
      enabled: () => true,
      homeserverUrl: () => "https://chat.test",
      rpc: async (name) => {
        calls.push(name);
        if (name === "chat_memory_list_admitted") {
          throw Object.assign(new MatrixAuthorityError(503), { code: "PGRST202", missingRpc: "chat_memory_list_admitted" });
        }
        if (name === "matrix_resolve_principal") return { principal: PRINCIPAL };
        if (name === "chat_memory_list") return { v: 1, revision: 0, rooms: [], collectorRooms: [] };
        throw new Error(`unexpected ${name}`);
      },
    });

    const req = () => new Request(`https://atum.test${CHAT_MEMORY_ENDPOINT}`, {
      method: "GET",
      headers: { authorization: "Bearer tok" },
    });
    const res = await fallbackHandler(req());
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ v: 1, revision: 0, rooms: [] });
    expect(calls).toEqual(["chat_memory_list_admitted", "matrix_resolve_principal", "chat_memory_list"]);

    const innerCalls: string[] = [];
    const innerHandler = matrixChatMemory({
      config: { issuer: ISSUER, nativeClientId: "desktop-client" },
      mas,
      enabled: () => true,
      homeserverUrl: () => "https://chat.test",
      rpc: async (name) => {
        innerCalls.push(name);
        throw Object.assign(new Error("function atum.chat_memory_list(uuid) does not exist"), { code: "42883" });
      },
    });
    expect((await innerHandler(req())).status).toBe(503);
    expect(innerCalls).toEqual(["chat_memory_list_admitted"]);
  });
});
