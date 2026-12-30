import { createHmac } from "node:crypto";
import { describe, expect, it, vi } from "vitest";
import {
  MatrixAuthorityError,
  masAuthority,
  matrixDomainHandler,
  matrixRpcError,
  type MasAuthority,
} from "../matrix-authority";
import {
  DEFAULT_ACCESS_AUDIENCE_MODE,
  DEFAULT_CONTACT_MONTHLY_MICRO_USD,
  DEFAULT_CONTACTS_MONTHLY_BUDGET_MICRO_USD,
  DEFAULT_CONTACTS_REACH,
  isStrangerParticipantAllowed,
  matrixPublicAgentStart,
  matrixStrangersOwner,
  parseStrangerParticipants,
} from "../matrix-strangers";

const ownerA = { principal: "00000000-0000-4000-8000-000000000001", issuer: "https://mas.test/", subject: "01OWNERA" };
const visitor = { principal: "00000000-0000-4000-8000-000000000099", issuer: "https://mas.test/", subject: "01VISITOR" };
const agentA = "00000000-0000-4000-8000-000000000011";
const sessionId = "00000000-0000-4000-8000-000000000077";
const agentAMxid = "@agent-0123456789abcdef0123:atumplatform.com";
const ownerAMxid = "@alice:atumplatform.com";
const visitorMxid = "@stranger:atumplatform.com";
const roomId = "!stranger0610:atumplatform.com";
const ownerRoomId = "!owner0610:atumplatform.com";

function jsonRequest(body: unknown, path = "/access-policy", method = "PUT", headers: Record<string, string> = {}) {
  return new Request(`https://api.test${path}`, {
    method,
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
}

const defaultBrokerSecret = "a".repeat(64);
const gaParticipants = () => parseStrangerParticipants(undefined, { allowAll: true });

function makeMasHarness(
  synapseHandler: (url: string, init?: RequestInit) => Promise<Response>,
  extraOptions: { strangerBrokerSecret?: string } = { strangerBrokerSecret: defaultBrokerSecret },
) {
  const revoked: string[] = [];
  let seq = 0;
  const auth = masAuthority(
    {
      issuer: "https://mas.test/",
      nativeClientId: "native",
      introspectionClientId: "reader",
      introspectionClientSecret: "secret",
      operatorClientId: "operator",
      operatorClientSecret: "op-secret",
      adminBaseUrl: "https://synapse.test/",
    },
    {
      synapseFetch: (input, init) => synapseHandler(String(input), init),
      ...extraOptions,
    },
  );
  auth.session = vi.fn(async (action: string, binding: any) => {
    if (action === "create") {
      seq += 1;
      return { data: { id: `sess-${seq}-${binding.masUser}`, attributes: { access_token: `tok-${seq}` } } };
    }
    if (action === "revoke") {
      revoked.push(binding.sessionId);
      return {};
    }
    throw new Error(`unexpected session action: ${action}`);
  });
  return { auth, revoked };
}

describe("matrixStrangersOwner shell handlers", () => {
  it("fails closed with 503 when ATUM_MATRIX_STRANGER_BOT_ENABLED is false", async () => {
    const rpc = vi.fn();
    const handle = matrixStrangersOwner(rpc, { open: () => true, enabled: () => false });
    const getPolicy = await handle(ownerA, new Request("https://api.test/access-policy"), agentA, "access-policy");
    const getStrangers = await handle(ownerA, new Request("https://api.test/strangers"), agentA, "strangers");
    expect(getPolicy.status).toBe(503);
    expect(getStrangers.status).toBe(503);
    expect(rpc).not.toHaveBeenCalled();
  });

  it("reads and writes access-policy with CAS expectedRevision and rejects invalid states", async () => {
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      if (name === "agent_public_access_read") {
        return {
          audienceMode: "only_me",
          publicDiscoverable: false,
          publicBio: null,
          publicGreeting: null,
          strangerMonthlyMicroUsd: 0,
          strangerDailyTurns: 5,
          strangerMaxMonthlyVisitors: 50,
          payerMode: "owner_capped",
          fundingReady: false,
          revision: 0,
        };
      }
      if (name === "agent_public_access_write") {
        if (args.p_expected_revision === 99) {
          throw matrixRpcError({ code: "PT409", message: "matrix_conflict" });
        }
        return {
          audienceMode: "anyone_front_desk",
          publicDiscoverable: true,
          publicBio: "Front desk bio",
          publicGreeting: "Welcome!",
          strangerMonthlyMicroUsd: 5_000_000,
          strangerDailyTurns: 10,
          strangerMaxMonthlyVisitors: 100,
          payerMode: "owner_capped",
          fundingReady: true,
          revision: 1,
        };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const handle = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: gaParticipants });

    const getRes = await handle(ownerA, new Request("https://api.test/access-policy"), agentA, "access-policy");
    expect(getRes.status).toBe(200);
    expect(getRes.headers.get("Cache-Control")).toBe("no-store");
    expect(await getRes.json()).toMatchObject({ audienceMode: "only_me", fundingReady: false, revision: 0 });

    const putRes = await handle(
      ownerA,
      jsonRequest({
        expectedRevision: 0,
        audienceMode: "anyone_front_desk",
        publicDiscoverable: true,
        publicBio: "Front desk bio",
        publicGreeting: "Welcome!",
        strangerMonthlyMicroUsd: 5_000_000,
        strangerDailyTurns: 10,
        strangerMaxMonthlyVisitors: 100,
      }),
      agentA,
      "access-policy",
    );
    expect(putRes.status).toBe(200);
    expect(await putRes.json()).toMatchObject({ audienceMode: "anyone_front_desk", revision: 1 });

    // Stale CAS revision -> 409.
    const staleRes = await handle(
      ownerA,
      jsonRequest({ expectedRevision: 99, audienceMode: "only_me" }),
      agentA,
      "access-policy",
    );
    expect(staleRes.status).toBe(409);

    // Rejects invalid inputs before touching rpc.
    const badCases = [
      { audienceMode: "only_me" }, // missing expectedRevision
      { expectedRevision: 0, audienceMode: "only_me", publicDiscoverable: true },
      { expectedRevision: 0, audienceMode: "anyone_front_desk", strangerMonthlyMicroUsd: 0 },
      { expectedRevision: 0, audienceMode: "anyone_requests", strangerDailyTurns: 51 },
      { expectedRevision: 0, audienceMode: "anyone_requests", publicBio: "x".repeat(4001) },
      { expectedRevision: 0, audienceMode: "anyone_requests", owner: "spoof" },
    ];
    for (const bad of badCases) {
      const res = await handle(ownerA, jsonRequest(bad), agentA, "access-policy");
      expect(res.status).toBe(400);
    }
  });

  it("propagates DB errors as 503 on strangers list instead of empty list", async () => {
    const rpc = vi.fn(async () => {
      throw new Error("db_timeout");
    });
    const handle = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: gaParticipants });
    const res = await handle(ownerA, new Request("https://api.test/strangers"), agentA, "strangers");
    expect(res.status).toBe(503);
  });

  it("enforces strict Public-only fence on approve unless promoteToGuest=true is explicit", async () => {
    const rpc = vi.fn(async (_name: string, args: Record<string, unknown>) => ({
      session: { id: sessionId, state: args.p_promote_to_guest ? "promoted_guest" : "active", revision: 2 },
      promotedToGuest: Boolean(args.p_promote_to_guest),
      guestContact: args.p_promote_to_guest ? { id: "g1", monthly_micro_usd: args.p_monthly_micro_usd } : null,
    }));
    const handle = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, promotionEnabled: () => true, participants: gaParticipants });

    // Default approval keeps Public-only (promoteToGuest=false, monthlyMicroUsd=null).
    const resPublic = await handle(
      ownerA,
      jsonRequest({}, `/strangers/${sessionId}/approve`, "POST"),
      agentA,
      "strangers-approve",
      sessionId,
    );
    expect(resPublic.status).toBe(200);
    expect(await resPublic.json()).toMatchObject({ promotedToGuest: false, guestContact: null });
    expect(rpc).toHaveBeenLastCalledWith("agent_stranger_approve", {
      p_owner: ownerA.principal,
      p_agent: agentA,
      p_session: sessionId,
      p_promote_to_guest: false,
      p_monthly_micro_usd: null,
    });

    // Rejects monthlyMicroUsd without promoteToGuest=true, and rejects promoteToGuest=true without monthlyMicroUsd.
    expect((await handle(ownerA, jsonRequest({ monthlyMicroUsd: 1000 }, `/strangers/${sessionId}/approve`, "POST"), agentA, "strangers-approve", sessionId)).status).toBe(400);
    expect((await handle(ownerA, jsonRequest({ promoteToGuest: true }, `/strangers/${sessionId}/approve`, "POST"), agentA, "strangers-approve", sessionId)).status).toBe(400);

    // Explicit promoteToGuest=true with valid monthlyMicroUsd succeeds when promotion switch is on.
    const resPromote = await handle(
      ownerA,
      jsonRequest({ promoteToGuest: true, monthlyMicroUsd: 2_000_000 }, `/strangers/${sessionId}/approve`, "POST"),
      agentA,
      "strangers-approve",
      sessionId,
    );
    expect(resPromote.status).toBe(200);
    expect(await resPromote.json()).toMatchObject({ promotedToGuest: true });
  });

  it("W0-8: refuses promoteToGuest=true with flag-off 503 when promotion switch is off, while plain approval succeeds", async () => {
    const rpc = vi.fn(async (_name: string, args: Record<string, unknown>) => ({
      session: { id: sessionId, state: "active", revision: 2 },
      promotedToGuest: Boolean(args.p_promote_to_guest),
      guestContact: null,
    }));
    const gate = parseStrangerParticipants(ownerA.principal);
    for (const handle of [
      matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: () => gate }),
      matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, promotionEnabled: () => false, participants: () => gate }),
    ]) {
      rpc.mockClear();
      const refused = await handle(
        ownerA,
        jsonRequest({ promoteToGuest: true, monthlyMicroUsd: 2_000_000 }, `/strangers/${sessionId}/approve`, "POST"),
        agentA,
        "strangers-approve",
        sessionId,
      );
      expect(refused.status).toBe(503);
      expect(await refused.json()).toEqual({ error: "matrix_503" });
      expect(rpc).not.toHaveBeenCalled();

      const plain = await handle(
        ownerA,
        jsonRequest({}, `/strangers/${sessionId}/approve`, "POST"),
        agentA,
        "strangers-approve",
        sessionId,
      );
      expect(plain.status).toBe(200);
      expect(await plain.json()).toMatchObject({ promotedToGuest: false, guestContact: null });
      expect(rpc).toHaveBeenCalledTimes(1);
    }
  });

  it("W0-1 & W0-11: enforces participant allowlist fail-closed and refuses publicDiscoverable=true while list is set", async () => {
    const outsider = { principal: "00000000-0000-4000-8000-000000000055", issuer: "https://mas.test/", subject: "01OUTSIDER" };
    const rpc = vi.fn(async (name: string) => {
      if (name === "agent_public_access_read") return { audienceMode: "only_me", publicDiscoverable: false, revision: 0 };
      if (name === "agent_public_access_write") return { audienceMode: "anyone_requests", publicDiscoverable: false, revision: 1 };
      throw new Error(`unexpected rpc: ${name}`);
    });
    const gate = parseStrangerParticipants(` ${ownerA.principal.toUpperCase()} `);
    const handle = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: () => gate });

    // W0-1: Non-participant owner GET and PUT get flag-off 503 with zero RPC calls.
    const outsiderGet = await handle(outsider, new Request("https://api.test/access-policy"), agentA, "access-policy");
    const outsiderPut = await handle(
      outsider,
      jsonRequest({ expectedRevision: 0, audienceMode: "anyone_requests" }),
      agentA,
      "access-policy",
    );
    const outsiderList = await handle(outsider, new Request("https://api.test/strangers"), agentA, "strangers");
    expect(outsiderGet.status).toBe(503);
    expect(await outsiderGet.json()).toEqual({ error: "matrix_503" });
    expect(outsiderPut.status).toBe(503);
    expect(outsiderList.status).toBe(503);
    expect(rpc).not.toHaveBeenCalled();

    // W0-11: Participant owner writing publicDiscoverable=true while list is set is refused with zero RPC calls.
    const discoverableRefused = await handle(
      ownerA,
      jsonRequest({ expectedRevision: 0, audienceMode: "anyone_requests", publicDiscoverable: true }),
      agentA,
      "access-policy",
    );
    expect(discoverableRefused.status).toBe(403);
    expect(await discoverableRefused.json()).toEqual({
      error: "matrix_403",
      details: { reason: "public_discovery_unavailable" },
    });
    expect(rpc).not.toHaveBeenCalled();

    // Participant owner can read and write with publicDiscoverable=false or omitted.
    expect((await handle(ownerA, new Request("https://api.test/access-policy"), agentA, "access-policy")).status).toBe(200);
    expect((await handle(
      ownerA,
      jsonRequest({ expectedRevision: 0, audienceMode: "anyone_requests", publicDiscoverable: false }),
      agentA,
      "access-policy",
    )).status).toBe(200);
    expect((await handle(
      ownerA,
      jsonRequest({ expectedRevision: 1, audienceMode: "anyone_requests" }),
      agentA,
      "access-policy",
    )).status).toBe(200);

    // Malformed participant lists fail closed even for otherwise-valid principals.
    for (const bad of ["", "   ", "*", "not-a-uuid", `${ownerA.principal},`, `,${ownerA.principal}`, `${ownerA.principal},${ownerA.principal}`, `${ownerA.principal}\n`]) {
      const parsed = parseStrangerParticipants(bad);
      expect(parsed).toEqual({ restricted: true, participants: null });
      expect(isStrangerParticipantAllowed(parsed, ownerA.principal)).toBe(false);
      const closed = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: () => parsed });
      rpc.mockClear();
      expect((await closed(ownerA, new Request("https://api.test/access-policy"), agentA, "access-policy")).status).toBe(503);
      expect(rpc).not.toHaveBeenCalled();
    }
  });

  it("performs 1-click Block & Revoke (DB block + Matrix ban & leave + MAS revoke) and unblock", async () => {
    const synapseCalls: string[] = [];
    const { auth, revoked } = makeMasHarness(async (url, init) => {
      synapseCalls.push(`${init?.method} ${new URL(url).pathname}`);
      return new Response(JSON.stringify({}), { status: 200, headers: { "content-type": "application/json" } });
    });
    const rpc = vi.fn(async (name: string) => {
      if (name === "agent_stranger_block") {
        return {
          session: { id: sessionId, state: "blocked", revision: 3 },
          room: roomId,
          visitorMxid,
          agentMasUser: "01AGENTA",
          agentMxid: agentAMxid,
          blockAllAssistants: true,
        };
      }
      if (name === "agent_stranger_unblock") {
        return { unblocked: true, removedCount: 1, sessionId, visitorMxid };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const handle = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: gaParticipants, mas: () => auth });
    const blockRes = await handle(
      ownerA,
      jsonRequest({ blockAllAssistants: true, leaveRoom: true }, `/strangers/${sessionId}/block`, "POST"),
      agentA,
      "strangers-block",
      sessionId,
    );
    expect(blockRes.status).toBe(200);
    expect(await blockRes.json()).toMatchObject({ blockAllAssistants: true, matrixRevoked: true });
    expect(synapseCalls.some((c) => c.includes("/ban"))).toBe(true);
    expect(synapseCalls.some((c) => c.includes("/leave"))).toBe(true);
    expect(revoked).toHaveLength(1);

    const unblockRes = await handle(
      ownerA,
      jsonRequest({}, `/strangers/${sessionId}/unblock`, "POST"),
      agentA,
      "strangers-unblock",
      sessionId,
    );
    expect(unblockRes.status).toBe(200);
    expect(await unblockRes.json()).toMatchObject({ unblocked: true, removedCount: 1 });
  });
});

describe("matrixPublicAgentStart shell handler", () => {
  it("fails closed with 503 when feature flag is off", async () => {
    const rpc = vi.fn();
    const handle = matrixPublicAgentStart(rpc, { enabled: () => false });
    const res = await handle(visitor, jsonRequest({ handle: "alice_bot" }, "/public-agents/start", "POST"));
    expect(res.status).toBe(503);
    expect(rpc).not.toHaveBeenCalled();
  });

  it("enforces 10/hour caller rate limit with Retry-After header", async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === "check_rate_limit") return [{ allowed: false, retry_after_seconds: 120 }];
      throw new Error(`unexpected rpc: ${name}`);
    });
    const handle = matrixPublicAgentStart(rpc, { enabled: () => true, participants: gaParticipants });
    const res = await handle(visitor, jsonRequest({ handle: "alice_bot" }, "/public-agents/start", "POST"));
    expect(res.status).toBe(429);
    expect(res.headers.get("Retry-After")).toBe("120");
    expect(await res.json()).toMatchObject({ error: "matrix_429", details: { reason: "rate_limited" } });
  });

  it("returns generic 403 public_agent_unavailable on blocked/closed (no block oracle)", async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        throw matrixRpcError({ code: "42501", message: "public_agent_unavailable" });
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const handle = matrixPublicAgentStart(rpc, { enabled: () => true, participants: gaParticipants, mas: () => ({ strangerRoomStart: vi.fn() } as unknown as MasAuthority) });
    const res = await handle(visitor, jsonRequest({ handle: "alice_bot" }, "/public-agents/start", "POST"));
    expect(res.status).toBe(403);
    const body = await res.json();
    expect(body).toEqual({ error: "matrix_403", details: { reason: "public_agent_unavailable" } });
    expect(JSON.stringify(body)).not.toContain("blocked");
  });

  it("creates 2-member room as @agent-* PL 100 and sends zero-LLM canned greeting + owner notice in anyone_requests", async () => {
    const synapseRequests: Array<{ path: string; method: string; body: any }> = [];
    const { auth, revoked } = makeMasHarness(async (url, init) => {
      const path = new URL(url).pathname;
      const parsed = init?.body ? JSON.parse(String(init.body)) : null;
      synapseRequests.push({ path, method: init?.method ?? "GET", body: parsed });
      if (path.endsWith("/createRoom")) {
        return new Response(JSON.stringify({ room_id: roomId }), { status: 200 });
      }
      if (path.includes("/state/io.atum.stranger_broker/")) {
        return new Response(JSON.stringify({ event_id: "$broker0610" }), { status: 200 });
      }
      if (path.endsWith("/invite")) {
        return new Response(JSON.stringify({}), { status: 200 });
      }
      if (path.includes("/send/m.room.message/")) {
        return new Response(JSON.stringify({ event_id: "$ev0610" }), { status: 200 });
      }
      throw new Error(`unexpected synapse request: ${path}`);
    });
    const rpc = vi.fn(async (name: string) => {
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        return {
          accessKind: "stranger",
          issuer: visitor.issuer,
          owner: ownerA.principal,
          agent: agentA,
          agentMasUser: "01AGENTA",
          agentMxid: agentAMxid,
          callerMxid: visitorMxid,
          callerDisplayName: "Stranger Sam",
          ownerMxid: ownerAMxid,
          ownerDisplayName: "Alice",
          assistantDisplayName: "Alice Bot",
          ownerRoom: ownerRoomId,
          audienceMode: "anyone_requests",
          desiredState: "pending_approval",
          existingRoom: null,
          existingSessionId: null,
          publicGreeting: "Leave a note for Alice!",
        };
      }
      if (name === "public_agent_start_bind") {
        return {
          sessionId,
          room: roomId,
          state: "pending_approval",
          revision: 1,
          created: true,
          attribution: {
            ownerMxid: ownerAMxid,
            ownerDisplayName: "Alice",
            assistantDisplayName: "Alice Bot",
            kind: "assistant",
          },
        };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const handle = matrixPublicAgentStart(rpc, { enabled: () => true, participants: gaParticipants, mas: () => auth });
    const res = await handle(
      visitor,
      jsonRequest({ handle: "@alice_bot", introNote: "Hi about partnership" }, "/public-agents/start", "POST"),
    );
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      room: roomId,
      state: "pending_approval",
      sessionId,
      attribution: {
        ownerMxid: ownerAMxid,
        ownerDisplayName: "Alice",
        assistantDisplayName: "Alice Bot",
        kind: "assistant",
      },
      reused: false,
    });
    const createCall = synapseRequests.find((r) => r.path.endsWith("/createRoom"));
    expect(createCall?.body.power_level_content_override.users).toEqual({
      [agentAMxid]: 100,
      [visitorMxid]: 0,
    });
    expect(createCall?.body.power_level_content_override.invite).toBe(100);
    expect(synapseRequests.some((r) => r.path.includes(encodeURIComponent(roomId)) && r.body?.body === "Leave a note for Alice!")).toBe(true);
    expect(synapseRequests.some((r) => r.path.includes(encodeURIComponent(ownerRoomId)) && r.body?.msgtype === "m.notice")).toBe(true);
    expect(revoked).toHaveLength(1);
  });

  it("preserves Synapse Retry-After on 429 during public-agents/start", async () => {
    const { auth } = makeMasHarness(async () => new Response(
      JSON.stringify({ errcode: "M_LIMIT_EXCEEDED", retry_after_ms: 9200 }),
      { status: 429, headers: { "content-type": "application/json" } },
    ));
    const rpc = vi.fn(async (name: string) => {
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        return {
          accessKind: "stranger",
          issuer: visitor.issuer,
          owner: ownerA.principal,
          agent: agentA,
          agentMasUser: "01AGENTA",
          agentMxid: agentAMxid,
          callerMxid: visitorMxid,
          callerDisplayName: "Sam",
          ownerMxid: ownerAMxid,
          ownerDisplayName: "Alice",
          assistantDisplayName: "Alice Bot",
          ownerRoom: null,
          audienceMode: "anyone_requests",
          desiredState: "pending_approval",
          existingRoom: null,
          existingSessionId: null,
          publicGreeting: null,
        };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const handle = matrixPublicAgentStart(rpc, { enabled: () => true, participants: gaParticipants, mas: () => auth });
    const res = await handle(visitor, jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"));
    expect(res.status).toBe(429);
    expect(res.headers.get("Retry-After")).toBe("10");
    expect(await res.json()).toEqual({
      error: "matrix_429",
      details: { reason: "rate_limited", retry_after_ms: 9200 },
    });
  });

  it("P1-6: fails closed with 409 stranger_funding_required when approving under anyone_requests without pool budget", async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === "agent_stranger_approve") {
        throw matrixRpcError({ code: "PT409", message: "stranger_funding_required" });
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const handle = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: gaParticipants });
    const res = await handle(
      ownerA,
      jsonRequest({ promoteToGuest: false }, `/agents/${agentA}/strangers/${sessionId}/approve`, "POST"),
      agentA,
      "strangers-approve",
      sessionId,
    );
    expect(res.status).toBe(409);
    expect(await res.json()).toEqual({
      error: "matrix_409",
      details: { reason: "stranger_funding_required" },
    });
  });

  it("P1-5: stamps valid zero-latency HMAC broker proof on createRoom and completes missing invite on retry", async () => {
    const brokerSecret = "b".repeat(64);
    const synapseCalls: Array<{ method: string; path: string; body: any }> = [];
    let failFirstInvite = true;
    let callerInvited = false;

    const { auth } = makeMasHarness(async (url, init) => {
      const path = new URL(url).pathname;
      const method = init?.method ?? "GET";
      const body = init?.body ? JSON.parse(String(init.body)) : undefined;
      synapseCalls.push({ method, path, body });
      if (path.endsWith("/createRoom")) {
        return new Response(JSON.stringify({ room_id: roomId }), { status: 200 });
      }
      if (path.includes("/state/io.atum.stranger_broker/")) {
        return new Response(JSON.stringify({ event_id: "$broker0610" }), { status: 200 });
      }
      if (path.endsWith("/invite")) {
        if (failFirstInvite) {
          failFirstInvite = false;
          return new Response(JSON.stringify({ errcode: "M_UNKNOWN" }), { status: 503 });
        }
        callerInvited = true;
        return new Response(JSON.stringify({}), { status: 200 });
      }
      if (path.includes("/state/m.room.join_rules/")) {
        return new Response(JSON.stringify({ join_rule: "invite" }), { status: 200 });
      }
      if (path.includes("/state/m.room.history_visibility/")) {
        return new Response(JSON.stringify({ history_visibility: "invited" }), { status: 200 });
      }
      if (path.includes("/state/io.atum.stranger_broker/")) {
        return new Response(JSON.stringify({ event_id: "$broker_refresh" }), { status: 200 });
      }
      if (path.endsWith("/members")) {
        return new Response(JSON.stringify({
          chunk: [
            { type: "m.room.member", state_key: agentAMxid, content: { membership: "join" } },
            ...(callerInvited
              ? [{ type: "m.room.member", state_key: visitorMxid, content: { membership: "invite" } }]
              : []),
          ],
        }), { status: 200 });
      }
      return new Response(JSON.stringify({ event_id: "$ev1" }), { status: 200 });
    }, { strangerBrokerSecret: brokerSecret });

    let boundRoom: string | null = null;
    const rpc = vi.fn(async (name: string, params: Record<string, unknown>) => {
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        return {
          accessKind: "stranger",
          issuer: visitor.issuer,
          owner: ownerA.principal,
          agent: agentA,
          agentMasUser: "01AGENTA",
          agentMxid: agentAMxid,
          callerMxid: visitorMxid,
          callerDisplayName: "Stranger Sam",
          ownerMxid: ownerAMxid,
          ownerDisplayName: "Alice",
          assistantDisplayName: "Alice Bot",
          ownerRoom: null,
          audienceMode: "anyone_requests",
          desiredState: "pending_approval",
          existingRoom: boundRoom,
          existingSessionId: boundRoom ? sessionId : null,
          publicGreeting: null,
        };
      }
      if (name === "public_agent_start_bind") {
        boundRoom = String(params.p_room);
        return {
          sessionId,
          room: boundRoom,
          state: "pending_approval",
          revision: 1,
          created: true,
          attribution: {
            ownerMxid: ownerAMxid,
            ownerDisplayName: "Alice",
            assistantDisplayName: "Alice Bot",
            kind: "assistant",
          },
        };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });

    const handle = matrixPublicAgentStart(rpc, { enabled: () => true, participants: gaParticipants, mas: () => auth });

    // Attempt 1: createRoom omits io.atum.stranger_broker, beforeBind commits room,
    // PUT /state/io.atum.stranger_broker/ stamps room-bound v2 HMAC proof, then transient 503 fails /invite.
    const first = await handle(visitor, jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"));
    expect(first.status).toBe(503);
    expect(boundRoom).toBe(roomId);
    const createCall = synapseCalls.find((c) => c.path.endsWith("/createRoom"));
    expect(createCall?.body?.initial_state?.some((ev: any) => ev.type === "io.atum.stranger_broker")).toBe(false);
    const firstStamp = synapseCalls.find((c) => c.method === "PUT" && c.path.includes("/state/io.atum.stranger_broker/"));
    expect(firstStamp?.body?.room_id).toBe(roomId);
    const expectedSig = createHmac("sha256", brokerSecret)
      .update(
        `atum.stranger-broker/v2\n${roomId}\n${agentAMxid}\n${visitorMxid}\n${firstStamp!.body.issued_at}\n${firstStamp!.body.nonce}`,
        "utf8",
      )
      .digest("hex");
    expect(firstStamp?.body?.sig).toBe(expectedSig);

    // Attempt 2 (retry on already-bound room where visitor wasn't invited yet):
    // refreshes room-bound v2 io.atum.stranger_broker state event and completes missing /invite idempotently!
    const retry = await handle(visitor, jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"));
    expect(retry.status).toBe(200);
    expect(callerInvited).toBe(true);
    expect(synapseCalls.filter((c) => c.method === "PUT" && c.path.includes("/state/io.atum.stranger_broker/"))).toHaveLength(2);
    expect(synapseCalls.filter((c) => c.path.endsWith("/invite"))).toHaveLength(2);
  });

  it("P1-5: fails closed with 503 when ATUM_MATRIX_STRANGER_BROKER_SECRET is missing or short", async () => {
    const prev = process.env.ATUM_MATRIX_STRANGER_BROKER_SECRET;
    delete process.env.ATUM_MATRIX_STRANGER_BROKER_SECRET;
    try {
      const synapseCalls: string[] = [];
      const { auth } = makeMasHarness(async (url) => {
        synapseCalls.push(url);
        return new Response("{}", { status: 200 });
      }, { strangerBrokerSecret: "too-short" });
      const rpc = vi.fn(async (name: string) => {
        if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
        if (name === "public_agent_start_context") {
          return {
            accessKind: "stranger",
            issuer: visitor.issuer,
            owner: ownerA.principal,
            agent: agentA,
            agentMasUser: "01AGENTA",
            agentMxid: agentAMxid,
            callerMxid: visitorMxid,
            callerDisplayName: "Sam",
            ownerMxid: ownerAMxid,
            ownerDisplayName: "Alice",
            assistantDisplayName: "Alice Bot",
            ownerRoom: null,
            audienceMode: "anyone_requests",
            desiredState: "pending_approval",
            existingRoom: null,
            existingSessionId: null,
            publicGreeting: null,
          };
        }
        throw new Error(`unexpected rpc: ${name}`);
      });
      const handle = matrixPublicAgentStart(rpc, { enabled: () => true, participants: gaParticipants, mas: () => auth });
      const res = await handle(visitor, jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"));
      expect(res.status).toBe(503);
      expect(synapseCalls).toEqual([]);
      expect(auth.session).not.toHaveBeenCalled();
    } finally {
      if (prev === undefined) delete process.env.ATUM_MATRIX_STRANGER_BROKER_SECRET;
      else process.env.ATUM_MATRIX_STRANGER_BROKER_SECRET = prev;
    }
  });

  it("rejects browser Cookie, Origin, and X-Atum-Principal headers on native stranger routes", async () => {
    const mas = {
      introspect: vi.fn(async () => ({ active: true, sub: "01VISITOR", client_id: "native", scope: "urn:matrix:org.matrix.msc2967.client:api:*" })),
      userMatrixId: vi.fn(async () => visitorMxid),
    } as unknown as MasAuthority;
    const rpc = vi.fn();
    const handler = matrixDomainHandler(
      { issuer: "https://mas.test/", nativeClientId: "native" },
      mas,
      rpc,
      undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
      undefined, undefined, undefined, undefined, undefined, undefined,
      {
        deviceServices: vi.fn(),
        answering: vi.fn(),
        serviceStatus: vi.fn(),
        executionPolicy: vi.fn(),
        modelChoice: vi.fn(),
        dailyCapNotice: vi.fn(),
        sweep: vi.fn(),
        strangers: vi.fn(async () => new Response("{}", { status: 200 })),
      },
      undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
      vi.fn(async () => new Response("{}", { status: 200 })),
    );

    for (const badHeader of [
      { cookie: "sb=1" },
      { origin: "https://evil.example" },
      { "x-atum-principal": visitor.principal },
    ]) {
      const req = new Request("https://api.test/api/matrix/v1/public-agents/start", {
        method: "POST",
        headers: { authorization: "Bearer tok", "content-type": "application/json", ...badHeader },
        body: JSON.stringify({ handle: "alice_bot" }),
      });
      const res = await handler(req, "public-agent-start");
      expect(res.status).toBe(403);
    }
    expect(rpc).not.toHaveBeenCalled();
  });

  it("W0-2 & W0-3: enforces participant gate on caller (503) and resolved owner (403 public_agent_unavailable)", async () => {
    const nonParticipantOwner = "00000000-0000-4000-8000-000000000088";
    const strangerRoomStart = vi.fn(async () => ({ room: roomId }));

    // W0-2: Non-participant caller (even an existing enabled friend) gets flag-off 503 with zero RPC or room calls.
    const rpcNonParticipant = vi.fn();
    const onlyOwnerGate = parseStrangerParticipants(ownerA.principal);
    const handleW02 = matrixPublicAgentStart(rpcNonParticipant, {
      enabled: () => true,
      participants: () => onlyOwnerGate,
      mas: () => ({ strangerRoomStart } as unknown as MasAuthority),
    });
    const resW02 = await handleW02(visitor, jsonRequest({ handle: "alice_bot" }, "/public-agents/start", "POST"));
    expect(resW02.status).toBe(503);
    expect(await resW02.json()).toEqual({ error: "matrix_503" });
    expect(rpcNonParticipant).not.toHaveBeenCalled();
    expect(strangerRoomStart).not.toHaveBeenCalled();

    // W0-3: Participant caller targeting a non-participant owner (both stranger AND existing friend!) gets 403 public_agent_unavailable and zero room calls.
    for (const accessKind of ["stranger", "friend"] as const) {
      strangerRoomStart.mockClear();
      const rpcW03 = vi.fn(async (name: string) => {
        if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
        if (name === "public_agent_start_context") {
          return {
            accessKind,
            issuer: visitor.issuer,
            owner: nonParticipantOwner,
            agent: agentA,
            agentMasUser: "01AGENTA",
            agentMxid: agentAMxid,
            callerMxid: visitorMxid,
            callerDisplayName: "Visitor",
            ownerMxid: ownerAMxid,
            ownerDisplayName: "Outsider",
            assistantDisplayName: "Outsider Bot",
            ownerRoom: null,
            audienceMode: accessKind === "friend" ? "friends" : "anyone_requests",
            desiredState: accessKind === "friend" ? "active" : "pending_approval",
            existingRoom: accessKind === "friend" ? roomId : null,
            existingSessionId: null,
            publicGreeting: null,
          };
        }
        throw new Error(`unexpected rpc: ${name}`);
      });
      const callerOnlyGate = parseStrangerParticipants(visitor.principal);
      const handleW03 = matrixPublicAgentStart(rpcW03, {
        enabled: () => true,
        participants: () => callerOnlyGate,
        mas: () => ({ strangerRoomStart } as unknown as MasAuthority),
      });
      const resW03 = await handleW03(visitor, jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"));
      expect(resW03.status).toBe(403);
      expect(await resW03.json()).toEqual({ error: "matrix_403", details: { reason: "public_agent_unavailable" } });
      expect(strangerRoomStart).not.toHaveBeenCalled();
    }

    // Both caller and owner listed -> proceeds cleanly.
    strangerRoomStart.mockClear();
    const rpcBoth = vi.fn(async (name: string) => {
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        return {
          accessKind: "friend",
          issuer: visitor.issuer,
          owner: ownerA.principal,
          agent: agentA,
          agentMasUser: "01AGENTA",
          agentMxid: agentAMxid,
          callerMxid: visitorMxid,
          callerDisplayName: "Visitor",
          ownerMxid: ownerAMxid,
          ownerDisplayName: "Alice",
          assistantDisplayName: "Alice Bot",
          ownerRoom: null,
          audienceMode: "friends",
          desiredState: "active",
          existingRoom: roomId,
          existingSessionId: null,
          publicGreeting: null,
        };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const bothGate = parseStrangerParticipants(`${ownerA.principal}, ${visitor.principal}`);
    const handleBoth = matrixPublicAgentStart(rpcBoth, {
      enabled: () => true,
      participants: () => bothGate,
      mas: () => ({ strangerRoomStart } as unknown as MasAuthority),
    });
    const resBoth = await handleBoth(visitor, jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"));
    expect(resBoth.status).toBe(200);
    expect(strangerRoomStart).toHaveBeenCalledTimes(1);
  });

  it("P1-3: fails closed when allowlist is unset, empty, or conflicting, and opens globally only with explicit GA opt-in", async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === "agent_public_access_write") return { audienceMode: "anyone_requests", publicDiscoverable: true, revision: 1 };
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        return {
          accessKind: "friend",
          issuer: visitor.issuer,
          owner: ownerA.principal,
          agent: agentA,
          agentMasUser: "01AGENTA",
          agentMxid: agentAMxid,
          callerMxid: visitorMxid,
          callerDisplayName: "Visitor",
          ownerMxid: ownerAMxid,
          ownerDisplayName: "Alice",
          assistantDisplayName: "Alice Bot",
          ownerRoom: null,
          audienceMode: "friends",
          desiredState: "active",
          existingRoom: roomId,
          existingSessionId: null,
          publicGreeting: null,
        };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const strangerRoomStart = vi.fn(async () => ({ room: roomId }));
    const mas = () => ({ strangerRoomStart } as unknown as MasAuthority);

    // 1. Flag ON + allowlist unset (and allowAll omitted/false), empty/whitespace, conflicting allowAll+list, or participants omitted -> FAIL CLOSED on BOTH policy writes and room starts!
    const failClosedConfigs = [
      () => parseStrangerParticipants(undefined),
      () => parseStrangerParticipants(undefined, { allowAll: false }),
      () => parseStrangerParticipants(""),
      () => parseStrangerParticipants("   "),
      () => parseStrangerParticipants("", { allowAll: true }),
      () => parseStrangerParticipants(ownerA.principal, { allowAll: true }),
      undefined,
    ];
    for (const participants of failClosedConfigs) {
      rpc.mockClear();
      strangerRoomStart.mockClear();
      const ownerHandle = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, ...(participants ? { participants } : {}) });
      const startHandle = matrixPublicAgentStart(rpc, { enabled: () => true, mas, ...(participants ? { participants } : {}) });

      const putRes = await ownerHandle(
        ownerA,
        jsonRequest({ expectedRevision: 0, audienceMode: "anyone_requests" }),
        agentA,
        "access-policy",
      );
      const startRes = await startHandle(visitor, jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"));
      expect(putRes.status).toBe(503);
      expect(startRes.status).toBe(503);
      expect(rpc).not.toHaveBeenCalled();
      expect(strangerRoomStart).not.toHaveBeenCalled();
    }

    // 2. Flag ON + explicit principal list -> admits listed principal only.
    const listedOnly = () => parseStrangerParticipants(ownerA.principal);
    const ownerListed = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: listedOnly });
    expect((await ownerListed(
      ownerA,
      jsonRequest({ expectedRevision: 0, audienceMode: "anyone_requests" }),
      agentA,
      "access-policy",
    )).status).toBe(200);
    expect((await ownerListed(
      visitor,
      jsonRequest({ expectedRevision: 0, audienceMode: "anyone_requests" }),
      agentA,
      "access-policy",
    )).status).toBe(503);

    // 3. Flag ON + allowlist unset + explicit GA opt-in (allowAll: true) -> admits both policy writes (incl. publicDiscoverable=true) and room starts.
    rpc.mockClear();
    strangerRoomStart.mockClear();
    const gaOwner = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, participants: gaParticipants });
    const gaStart = matrixPublicAgentStart(rpc, { enabled: () => true, participants: gaParticipants, mas });
    expect((await gaOwner(
      ownerA,
      jsonRequest({ expectedRevision: 0, audienceMode: "anyone_requests", publicDiscoverable: true }),
      agentA,
      "access-policy",
    )).status).toBe(200);
    expect((await gaStart(visitor, jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"))).status).toBe(200);
    expect(strangerRoomStart).toHaveBeenCalledTimes(1);
  });
});

describe("Wave W2 contact reach & contact block seam (0643)", () => {
  it("exports 0654 Contacts-only ON & OD-6 reach defaults and fails closed when reachEnabled is off", async () => {
    expect(DEFAULT_ACCESS_AUDIENCE_MODE).toBe("friends");
    expect(DEFAULT_CONTACTS_REACH).toBe(true);
    expect(DEFAULT_CONTACT_MONTHLY_MICRO_USD).toBe(500_000);
    expect(DEFAULT_CONTACTS_MONTHLY_BUDGET_MICRO_USD).toBe(10_000_000);

    const rpc = vi.fn();
    const ownerOff = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, reachEnabled: () => false, participants: gaParticipants });
    const startOff = matrixPublicAgentStart(rpc, { enabled: () => true, reachEnabled: () => false, participants: gaParticipants });

    // contacts-block returns 503 when reach flag is off.
    const blockOff = await ownerOff(
      ownerA,
      jsonRequest({ visitorMxid }, `/agents/${agentA}/contacts/block`, "POST"),
      agentA,
      "contacts-block",
    );
    expect(blockOff.status).toBe(503);

    // access-policy rejects reach keys when reach flag is off.
    const putOff = await ownerOff(
      ownerA,
      jsonRequest({ expectedRevision: 0, audienceMode: "friends", contactsReach: true, contactMonthlyMicroUsd: 500_000, contactsMonthlyBudgetMicroUsd: 10_000_000 }),
      agentA,
      "access-policy",
    );
    expect(putOff.status).toBe(400);

    // public-agents/start rejects ownerMxid when reach flag is off.
    const startOwnerOff = await startOff(
      visitor,
      jsonRequest({ ownerMxid: ownerAMxid }, "/public-agents/start", "POST"),
    );
    expect(startOwnerOff.status).toBe(503);
    expect(rpc).not.toHaveBeenCalled();
  });

  it.each([undefined, false])("keeps the original GET and PUT policy shape with reach %s", async (flag) => {
    const original = { audienceMode: "friends", revision: 1 };
    const rpc = vi.fn(async () => ({
      ...original, contactsReach: false, contactMonthlyMicroUsd: 0, contactsMonthlyBudgetMicroUsd: 0,
      contactsAllocatedMicroUsd: 0, contactsSpendMicroUsd: 0,
    }));
    const handle = matrixStrangersOwner(rpc, {
      open: () => true, enabled: () => true, participants: gaParticipants,
      ...(flag === undefined ? {} : { reachEnabled: () => flag }),
    });
    for (const request of [new Request("https://api.test/access-policy"), jsonRequest({ expectedRevision: 0, audienceMode: "friends" })]) {
      const response = await handle(ownerA, request, agentA, "access-policy");
      expect(await response.json()).toEqual(original);
    }
  });

  it("writes reach policy when reachEnabled=true, blocks stranger modes when stranger flag is off, and maps typed refusals", async () => {
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      if (name === "agent_public_access_write") {
        const input = args.p_input as Record<string, unknown>;
        if (input.contactsMonthlyBudgetMicroUsd === 111) {
          throw matrixRpcError({ code: "PT409", message: "funding_required" });
        }
        if (input.contactsMonthlyBudgetMicroUsd === 222) {
          throw matrixRpcError({ code: "PT409", message: "assistant_not_ready" });
        }
        if (input.contactsMonthlyBudgetMicroUsd === 333) {
          throw matrixRpcError({ code: "PT409", message: "budget_below_allocated", details: "500000" });
        }
        if (input.contactsMonthlyBudgetMicroUsd === 444) {
          throw matrixRpcError({ code: "PT503", message: "contacts_reach_paused" });
        }
        return {
          audienceMode: input.audienceMode,
          contactsReach: input.contactsReach,
          contactMonthlyMicroUsd: input.contactMonthlyMicroUsd,
          contactsMonthlyBudgetMicroUsd: input.contactsMonthlyBudgetMicroUsd,
          contactsAllocatedMicroUsd: 0,
          contactsSpendMicroUsd: 0,
          revision: 1,
        };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });

    const reachOnlyOwner = matrixStrangersOwner(rpc, {
      open: () => true,
      enabled: () => false,
      reachEnabled: () => true,
    });

    // Stranger modes stay refused with 503 when only reachEnabled is true.
    expect((await reachOnlyOwner(
      ownerA,
      jsonRequest({ expectedRevision: 0, audienceMode: "anyone_requests" }),
      agentA,
      "access-policy",
    )).status).toBe(503);

    // Enabling reach in friends mode succeeds.
    const okRes = await reachOnlyOwner(
      ownerA,
      jsonRequest({
        expectedRevision: 0,
        audienceMode: "friends",
        contactsReach: true,
        contactMonthlyMicroUsd: 500_000,
        contactsMonthlyBudgetMicroUsd: 10_000_000,
      }),
      agentA,
      "access-policy",
    );
    expect(okRes.status).toBe(200);
    expect(await okRes.json()).toMatchObject({ contactsReach: true, contactMonthlyMicroUsd: 500_000, contactsMonthlyBudgetMicroUsd: 10_000_000 });

    // Typed HTTP refusals (§6.7, §6.3 rule 5).
    const rFunding = await reachOnlyOwner(ownerA, jsonRequest({ expectedRevision: 0, audienceMode: "friends", contactsReach: true, contactMonthlyMicroUsd: 100, contactsMonthlyBudgetMicroUsd: 111 }), agentA, "access-policy");
    expect(rFunding.status).toBe(409);
    expect(await rFunding.json()).toEqual({ error: "matrix_409", details: { reason: "funding_required" } });

    const rNotReady = await reachOnlyOwner(ownerA, jsonRequest({ expectedRevision: 0, audienceMode: "friends", contactsReach: true, contactMonthlyMicroUsd: 100, contactsMonthlyBudgetMicroUsd: 222 }), agentA, "access-policy");
    expect(rNotReady.status).toBe(409);
    expect(await rNotReady.json()).toEqual({ error: "matrix_409", details: { reason: "assistant_not_ready" } });

    const rBudget = await reachOnlyOwner(ownerA, jsonRequest({ expectedRevision: 0, audienceMode: "friends", contactsReach: true, contactMonthlyMicroUsd: 100, contactsMonthlyBudgetMicroUsd: 333 }), agentA, "access-policy");
    expect(rBudget.status).toBe(409);
    expect(await rBudget.json()).toEqual({ error: "matrix_409", details: { reason: "budget_below_allocated", allocatedMicroUsd: 500_000 } });

    const rPaused = await reachOnlyOwner(ownerA, jsonRequest({ expectedRevision: 0, audienceMode: "friends", contactsReach: true, contactMonthlyMicroUsd: 100, contactsMonthlyBudgetMicroUsd: 444 }), agentA, "access-policy");
    expect(rPaused.status).toBe(503);
    expect(await rPaused.json()).toEqual({ error: "matrix_503" });

    // contacts_budget_exhausted -> 429 with Retry-After.
    const budgetErr = matrixRpcError({ code: "PT429", message: "contacts_budget_exhausted", details: "3600" });
    expect(budgetErr.status).toBe(429);
    expect(budgetErr.reason).toBe("contacts_budget_exhausted");
    expect(budgetErr.retryAfterSeconds).toBe(3600);
  });

  it("R-25a & R-26: promotes existing session room before strangerRoomStart and unbinds on invite_denied", async () => {
    const existingSessionRoom = "!existing_stranger_S:atumplatform.com";
    const callOrder: string[] = [];
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      callOrder.push(`rpc:${name}`);
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        expect(args.p_owner_mxid).toBe(ownerAMxid);
        return {
          accessKind: "contact",
          issuer: visitor.issuer,
          owner: ownerA.principal,
          agent: agentA,
          agentMasUser: "01AGENTA",
          agentMxid: agentAMxid,
          callerMxid: visitorMxid,
          callerDisplayName: "Bob",
          ownerMxid: ownerAMxid,
          ownerDisplayName: "Alice",
          assistantDisplayName: "Alice Bot",
          ownerRoom: null,
          audienceMode: "anyone_front_desk",
          desiredState: "preparing",
          existingRoom: existingSessionRoom,
          existingSessionId: sessionId,
          publicGreeting: null,
        };
      }
      if (name === "contact_reach_bind") {
        return {
          bindAs: "contact",
          room: existingSessionRoom,
          state: "preparing",
          sessionId: null,
          created: true,
          promotedFromSession: true,
        };
      }
      if (name === "contact_reach_unbind") {
        return { unbound: true, released: true, room: existingSessionRoom };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });

    // R-25a: Shell calls contact_reach_bind FIRST, then strangerRoomStart with existingRoom and NO beforeBind.
    const strangerRoomStartOk = vi.fn(async (binding: any) => {
      callOrder.push("mas:strangerRoomStart");
      expect(binding.existingRoom).toBe(existingSessionRoom);
      expect(binding.beforeBind).toBeUndefined();
      return { room: existingSessionRoom, greetingEventId: null, ownerNoticeEventId: null };
    });
    const handleOk = matrixPublicAgentStart(rpc, {
      enabled: () => false,
      reachEnabled: () => true,
      mas: () => ({ strangerRoomStart: strangerRoomStartOk } as unknown as MasAuthority),
    });
    const resOk = await handleOk(visitor, jsonRequest({ ownerMxid: ownerAMxid }, "/public-agents/start", "POST"));
    expect(resOk.status).toBe(200);
    expect(await resOk.json()).toMatchObject({ room: existingSessionRoom, state: "preparing", sessionId: null, reused: false });
    expect(callOrder).toEqual(["rpc:check_rate_limit", "rpc:public_agent_start_context", "rpc:contact_reach_bind", "mas:strangerRoomStart"]);

    // R-26: invite_denied after contact_reach_bind triggers contact_reach_unbind.
    callOrder.length = 0;
    const strangerRoomStartDenied = vi.fn(async () => {
      callOrder.push("mas:strangerRoomStart");
      throw new MatrixAuthorityError(403, undefined, undefined, undefined, "invite_denied");
    });
    const handleDenied = matrixPublicAgentStart(rpc, {
      enabled: () => false,
      reachEnabled: () => true,
      mas: () => ({ strangerRoomStart: strangerRoomStartDenied } as unknown as MasAuthority),
    });
    const resDenied = await handleDenied(visitor, jsonRequest({ ownerMxid: ownerAMxid }, "/public-agents/start", "POST"));
    expect(resDenied.status).toBe(403);
    expect(await resDenied.json()).toEqual({ error: "matrix_403", details: { reason: "invite_denied" } });
    expect(callOrder).toContain("rpc:contact_reach_unbind");
  });

  it("R-27 & R-28: cleans up created room on malformed/foreign beforeBind (503) and on canonical friend winner", async () => {
    const createdRoom = "!created_temp:atumplatform.com";
    const friendWinRoom = "!friend_win_F:atumplatform.com";
    const synapsePaths: string[] = [];

    const makeSynapse = () => makeMasHarness(async (url, init) => {
      const path = new URL(url).pathname;
      synapsePaths.push(`${init?.method ?? "GET"} ${path}`);
      if (path.endsWith("/createRoom")) return new Response(JSON.stringify({ room_id: createdRoom }), { status: 200 });
      if (path.includes("/state/m.room.join_rules/")) return new Response(JSON.stringify({ join_rule: "invite" }), { status: 200 });
      if (path.includes("/state/m.room.history_visibility/")) return new Response(JSON.stringify({ history_visibility: "invited" }), { status: 200 });
      if (path.endsWith("/members")) {
        return new Response(JSON.stringify({
          chunk: [
            { type: "m.room.member", state_key: agentAMxid, content: { membership: "join" } },
            { type: "m.room.member", state_key: visitorMxid, content: { membership: "join" } },
          ],
        }), { status: 200 });
      }
      return new Response(JSON.stringify({}), { status: 200 });
    });

    // R-27: foreign room with created=true and promotedFromSession=false -> 503 AND created room cleaned up!
    const { auth: authR27 } = makeSynapse();
    const rpcR27 = vi.fn(async (name: string) => {
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        return {
          accessKind: "contact", issuer: visitor.issuer, owner: ownerA.principal, agent: agentA,
          agentMasUser: "01AGENTA", agentMxid: agentAMxid, callerMxid: visitorMxid,
          callerDisplayName: "Bob", ownerMxid: ownerAMxid, ownerDisplayName: "Alice",
          assistantDisplayName: "Alice Bot", ownerRoom: null, audienceMode: "friends",
          desiredState: "preparing", existingRoom: null, existingSessionId: null, publicGreeting: null,
        };
      }
      if (name === "contact_reach_bind") {
        return { bindAs: "contact", room: "!foreign_room:atumplatform.com", state: "preparing", sessionId: null, created: true, promotedFromSession: false };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const resR27 = await matrixPublicAgentStart(rpcR27, { enabled: () => false, reachEnabled: () => true, mas: () => authR27 })(
      visitor,
      jsonRequest({ ownerMxid: ownerAMxid }, "/public-agents/start", "POST"),
    );
    expect(resR27.status).toBe(503);
    expect(synapsePaths.some((p) => p.includes(encodeURIComponent(createdRoom)) && p.endsWith("/leave"))).toBe(true);
    expect(synapsePaths.some((p) => p.includes(encodeURIComponent(createdRoom)) && p.endsWith("/forget"))).toBe(true);

    for (const missing of ["sessionId", "promotedFromSession"]) {
      synapsePaths.length = 0;
      const { auth } = makeSynapse();
      const incomplete = async (name: string) => name === "contact_reach_bind"
        ? { bindAs: "contact", room: createdRoom, state: "preparing", sessionId: null, created: true,
            promotedFromSession: false, [missing]: undefined }
        : rpcR27(name);
      const response = await matrixPublicAgentStart(incomplete, { enabled: () => false, reachEnabled: () => true, mas: () => auth })(
        visitor, jsonRequest({ ownerMxid: ownerAMxid }, "/public-agents/start", "POST"),
      );
      expect(response.status).toBe(503);
      expect(synapsePaths.some((p) => p.endsWith("/forget"))).toBe(true);
      expect(synapsePaths.some((p) => p.endsWith("/invite"))).toBe(false);
    }

    // R-28: delayed stranger bind returns bindAs='friend' -> cleans up created room, verifies friendWinRoom, returns friend state!
    synapsePaths.length = 0;
    const { auth: authR28 } = makeSynapse();
    const rpcR28 = vi.fn(async (name: string) => {
      if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === "public_agent_start_context") {
        return {
          accessKind: "stranger", issuer: visitor.issuer, owner: ownerA.principal, agent: agentA,
          agentMasUser: "01AGENTA", agentMxid: agentAMxid, callerMxid: visitorMxid,
          callerDisplayName: "Bob", ownerMxid: ownerAMxid, ownerDisplayName: "Alice",
          assistantDisplayName: "Alice Bot", ownerRoom: null, audienceMode: "anyone_front_desk",
          desiredState: "active", existingRoom: null, existingSessionId: null, publicGreeting: null,
        };
      }
      if (name === "public_agent_start_bind") {
        return { bindAs: "friend", room: friendWinRoom, state: "active", sessionId: null, created: false };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const resR28 = await matrixPublicAgentStart(rpcR28, { enabled: () => true, reachEnabled: () => true, participants: gaParticipants, mas: () => authR28 })(
      visitor,
      jsonRequest({ agentMxid: agentAMxid }, "/public-agents/start", "POST"),
    );
    expect(resR28.status).toBe(200);
    expect(await resR28.json()).toMatchObject({ room: friendWinRoom, state: "active", sessionId: null, reused: true });
    expect(synapsePaths.some((p) => p.includes(encodeURIComponent(createdRoom)) && p.endsWith("/leave"))).toBe(true);
    expect(synapsePaths.some((p) => p.includes(encodeURIComponent(friendWinRoom)) && p.endsWith("/members"))).toBe(true);
  });

  it("R-30: never reports a successful block for a missing or inconsistent database receipt", async () => {
    const receipt = { blocked: true, visitorMxid, blockAllAssistants: false, rooms: [] };
    for (const result of [{}, { ...receipt, blocked: false }, { ...receipt, rooms: null },
      { ...receipt, visitorMxid: ownerAMxid }, { ...receipt, blockAllAssistants: true }]) {
      const handle = matrixStrangersOwner(async () => result, {
        open: () => true, enabled: () => false, reachEnabled: () => true,
      });
      const response = await handle(ownerA, jsonRequest({ visitorMxid }, "/contacts/block", "POST"), agentA, "contacts-block");
      expect(response.status).toBe(503);
    }
  });

  it("R-30, R-32, R-33: contacts-block revokes all affected rooms best-effort and stays 200 when Matrix leave fails", async () => {
    const agentB = "00000000-0000-4000-8000-000000000022";
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      expect(name).toBe("agent_contact_block");
      expect(args).toEqual({
        p_owner: ownerA.principal,
        p_agent: agentA,
        p_visitor_mxid: visitorMxid,
        p_block_all: true,
      });
      return {
        blocked: true,
        visitorMxid,
        blockAllAssistants: true,
        rooms: [
          { agent: agentA, agentMasUser: "01AGENTA", agentMxid: agentAMxid, room: "!r1:atumplatform.com" },
          { agent: agentB, agentMasUser: "01AGENTB", agentMxid: "@agent-0123456789abcdef0124:atumplatform.com", room: "!r2:atumplatform.com" },
        ],
      };
    });

    // R-32: multi-room best-effort revoke succeeds.
    const revokeOk = vi.fn(async () => ({ revokedMatrix: true }));
    const handleOk = matrixStrangersOwner(rpc, {
      open: () => true,
      enabled: () => false,
      reachEnabled: () => true,
      mas: () => ({ strangerRoomRevoke: revokeOk } as unknown as MasAuthority),
    });
    const resOk = await handleOk(
      ownerA,
      jsonRequest({ visitorMxid, blockAllAssistants: true }, `/agents/${agentA}/contacts/block`, "POST"),
      agentA,
      "contacts-block",
    );
    expect(resOk.status).toBe(200);
    expect(await resOk.json()).toEqual({
      blocked: true,
      visitorMxid,
      blockAllAssistants: true,
      roomsRevoked: 2,
      roomsTotal: 2,
    });
    expect(revokeOk).toHaveBeenCalledTimes(2);

    // R-33: Matrix leave throws -> DB block is authoritative, still 200 with roomsRevoked=0.
    const revokeFail = vi.fn(async () => { throw new Error("synapse_down"); });
    const handleFail = matrixStrangersOwner(rpc, {
      open: () => true,
      enabled: () => false,
      reachEnabled: () => true,
      mas: () => ({ strangerRoomRevoke: revokeFail } as unknown as MasAuthority),
    });
    const resFail = await handleFail(
      ownerA,
      jsonRequest({ visitorMxid, blockAllAssistants: true }, `/agents/${agentA}/contacts/block`, "POST"),
      agentA,
      "contacts-block",
    );
    expect(resFail.status).toBe(200);
    expect(await resFail.json()).toEqual({
      blocked: true,
      visitorMxid,
      blockAllAssistants: true,
      roomsRevoked: 0,
      roomsTotal: 2,
    });
  });

  it("0645: contacts-unblock gates on reach flag, validates input, and handles per-agent, global-remaining, and all-assistants unblocks", async () => {
    // Flag off -> 503 before any RPC call.
    const rpcOff = vi.fn();
    const offHandle = matrixStrangersOwner(rpcOff, { open: () => true, enabled: () => true, reachEnabled: () => false });
    expect((await offHandle(ownerA, jsonRequest({ visitorMxid }, `/agents/${agentA}/contacts/unblock`, "POST"), agentA, "contacts-unblock")).status).toBe(503);
    expect(rpcOff).not.toHaveBeenCalled();

    // Invalid inputs -> 400 before RPC.
    const rpcInvalid = vi.fn();
    const invHandle = matrixStrangersOwner(rpcInvalid, { open: () => true, enabled: () => false, reachEnabled: () => true });
    for (const badReq of [
      new Request(`https://api.test/agents/${agentA}/contacts/unblock`, { method: "GET" }),
      jsonRequest({ visitorMxid }, `/agents/${agentA}/contacts/unblock?extra=1`, "POST"),
      jsonRequest({}, `/agents/${agentA}/contacts/unblock`, "POST"),
      jsonRequest({ visitorMxid: "not-an-mxid" }, `/agents/${agentA}/contacts/unblock`, "POST"),
      jsonRequest({ visitorMxid: agentAMxid }, `/agents/${agentA}/contacts/unblock`, "POST"),
      jsonRequest({ visitorMxid: "@app-moon:atumplatform.com" }, `/agents/${agentA}/contacts/unblock`, "POST"),
      jsonRequest({ visitorMxid, unblockAllAssistants: "yes" }, `/agents/${agentA}/contacts/unblock`, "POST"),
      jsonRequest({ visitorMxid, extraKey: true }, `/agents/${agentA}/contacts/unblock`, "POST"),
    ]) {
      expect((await invHandle(ownerA, badReq, agentA, "contacts-unblock")).status).toBe(400);
    }
    expect((await invHandle(ownerA, jsonRequest({ visitorMxid }, "/contacts/unblock", "POST"), "not-a-uuid", "contacts-unblock")).status).toBe(400);
    expect(rpcInvalid).not.toHaveBeenCalled();

    // Happy path 1: per-agent unblock clears block.
    const rpcPerAgent = vi.fn(async (name: string, args: Record<string, unknown>) => {
      expect(name).toBe("agent_contact_unblock");
      expect(args).toEqual({
        p_owner: ownerA.principal,
        p_agent: agentA,
        p_visitor_mxid: visitorMxid,
        p_unblock_all_assistants: false,
      });
      return {
        blocked: false,
        unblocked: true,
        visitorMxid,
        blockedAllAssistants: false,
        clearedRows: 1,
      };
    });
    const handlePerAgent = matrixStrangersOwner(rpcPerAgent, { open: () => true, enabled: () => false, reachEnabled: () => true });
    const resPerAgent = await handlePerAgent(ownerA, jsonRequest({ visitorMxid }, `/agents/${agentA}/contacts/unblock`, "POST"), agentA, "contacts-unblock");
    expect(resPerAgent.status).toBe(200);
    expect(await resPerAgent.json()).toEqual({
      blocked: false,
      unblocked: true,
      visitorMxid,
      blockedAllAssistants: false,
      clearedRows: 1,
    });

    // Happy path 2: per-agent unblock when global block still applies -> honest blockedAllAssistants=true.
    const rpcGlobalRemains = vi.fn(async () => ({
      blocked: true,
      unblocked: false,
      visitorMxid,
      blockedAllAssistants: true,
      clearedRows: 0,
    }));
    const handleGlobalRemains = matrixStrangersOwner(rpcGlobalRemains, { open: () => true, enabled: () => false, reachEnabled: () => true });
    const resGlobalRemains = await handleGlobalRemains(
      ownerA,
      jsonRequest({ visitorMxid, unblockAllAssistants: false }, `/agents/${agentA}/contacts/unblock`, "POST"),
      agentA,
      "contacts-unblock",
    );
    expect(resGlobalRemains.status).toBe(200);
    expect(await resGlobalRemains.json()).toEqual({
      blocked: true,
      unblocked: false,
      visitorMxid,
      blockedAllAssistants: true,
      clearedRows: 0,
    });

    // Happy path 3: unblockAllAssistants=true clears all blocks.
    const rpcAll = vi.fn(async (name: string, args: Record<string, unknown>) => {
      expect(name).toBe("agent_contact_unblock");
      expect(args.p_unblock_all_assistants).toBe(true);
      return {
        blocked: false,
        unblocked: true,
        visitorMxid,
        blockedAllAssistants: false,
        clearedRows: 2,
      };
    });
    const handleAll = matrixStrangersOwner(rpcAll, { open: () => true, enabled: () => false, reachEnabled: () => true });
    const resAll = await handleAll(
      ownerA,
      jsonRequest({ visitorMxid, unblockAllAssistants: true }, `/agents/${agentA}/contacts/unblock`, "POST"),
      agentA,
      "contacts-unblock",
    );
    expect(resAll.status).toBe(200);
    expect(await resAll.json()).toEqual({
      blocked: false,
      unblocked: true,
      visitorMxid,
      blockedAllAssistants: false,
      clearedRows: 2,
    });

    // Error propagation (403 non-owner, 404 unknown visitor, 503 DB failure & inconsistent receipts).
    const handleDenied = matrixStrangersOwner(async () => { throw new MatrixAuthorityError(403); }, { open: () => true, enabled: () => false, reachEnabled: () => true });
    expect((await handleDenied(ownerA, jsonRequest({ visitorMxid }, `/agents/${agentA}/contacts/unblock`, "POST"), agentA, "contacts-unblock")).status).toBe(403);

    const handleNotFound = matrixStrangersOwner(async () => { throw new MatrixAuthorityError(404); }, { open: () => true, enabled: () => false, reachEnabled: () => true });
    expect((await handleNotFound(ownerA, jsonRequest({ visitorMxid }, `/agents/${agentA}/contacts/unblock`, "POST"), agentA, "contacts-unblock")).status).toBe(404);

    const handleDbError = matrixStrangersOwner(async () => { throw new Error("pg_timeout"); }, { open: () => true, enabled: () => false, reachEnabled: () => true });
    expect((await handleDbError(ownerA, jsonRequest({ visitorMxid }, `/agents/${agentA}/contacts/unblock`, "POST"), agentA, "contacts-unblock")).status).toBe(503);

    const validReceipt = { blocked: false, unblocked: true, visitorMxid, blockedAllAssistants: false, clearedRows: 1 };
    for (const badReceipt of [
      null,
      [],
      {},
      { ...validReceipt, blocked: true, unblocked: true },
      { ...validReceipt, blockedAllAssistants: true },
      { ...validReceipt, visitorMxid: ownerAMxid },
      { ...validReceipt, clearedRows: -1 },
      { ...validReceipt, clearedRows: "1" },
    ]) {
      const badHandle = matrixStrangersOwner(async () => badReceipt, { open: () => true, enabled: () => false, reachEnabled: () => true });
      expect((await badHandle(ownerA, jsonRequest({ visitorMxid }, `/agents/${agentA}/contacts/unblock`, "POST"), agentA, "contacts-unblock")).status).toBe(503);
    }
    // Inconsistent receipt when unblockAllAssistants=true claims still blocked -> 503.
    const badAllHandle = matrixStrangersOwner(
      async () => ({ blocked: true, unblocked: false, visitorMxid, blockedAllAssistants: true, clearedRows: 0 }),
      { open: () => true, enabled: () => false, reachEnabled: () => true },
    );
    expect((await badAllHandle(ownerA, jsonRequest({ visitorMxid, unblockAllAssistants: true }, `/agents/${agentA}/contacts/unblock`, "POST"), agentA, "contacts-unblock")).status).toBe(503);
  });

  it("0654: reads Contacts-only ON revision=0 default, strips reach fields when reachEnabled=false, and supports one-tap Off & cap edits", async () => {
    const defaultPolicy = {
      audienceMode: DEFAULT_ACCESS_AUDIENCE_MODE,
      publicDiscoverable: false,
      publicBio: null,
      publicGreeting: null,
      strangerMonthlyMicroUsd: 0,
      strangerDailyTurns: 5,
      strangerMaxMonthlyVisitors: 50,
      payerMode: "owner_capped",
      fundingReady: true,
      contactsReach: DEFAULT_CONTACTS_REACH,
      contactMonthlyMicroUsd: DEFAULT_CONTACT_MONTHLY_MICRO_USD,
      contactsMonthlyBudgetMicroUsd: DEFAULT_CONTACTS_MONTHLY_BUDGET_MICRO_USD,
      contactsAllocatedMicroUsd: 0,
      contactsSpendMicroUsd: 0,
      revision: 0,
    };

    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      if (name === "agent_public_access_read") return defaultPolicy;
      if (name === "agent_public_access_write") {
        const input = args.p_input as Record<string, unknown>;
        return {
          ...defaultPolicy,
          audienceMode: input.audienceMode,
          contactsReach: input.audienceMode === "only_me"
            ? false
            : (input.contactsReach ?? true),
          contactMonthlyMicroUsd: input.contactMonthlyMicroUsd ?? defaultPolicy.contactMonthlyMicroUsd,
          contactsMonthlyBudgetMicroUsd: input.contactsMonthlyBudgetMicroUsd ?? defaultPolicy.contactsMonthlyBudgetMicroUsd,
          revision: (args.p_expected_revision as number) + 1,
        };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });

    // When reachEnabled=true, GET returns full Contacts-only ON revision=0 shape.
    const reachOwner = matrixStrangersOwner(rpc, { open: () => true, enabled: () => false, reachEnabled: () => true });
    const getReachOn = await reachOwner(ownerA, new Request("https://api.test/access-policy"), agentA, "access-policy");
    expect(getReachOn.status).toBe(200);
    expect(await getReachOn.json()).toEqual(defaultPolicy);

    // When reachEnabled=false, policyReply preserves the legacy wire shape (strips all 5 reach fields).
    const legacyOwner = matrixStrangersOwner(rpc, { open: () => true, enabled: () => true, reachEnabled: () => false, participants: gaParticipants });
    const getReachOff = await legacyOwner(ownerA, new Request("https://api.test/access-policy"), agentA, "access-policy");
    expect(getReachOff.status).toBe(200);
    const legacyBody = await getReachOff.json();
    expect(legacyBody).toMatchObject({ audienceMode: "friends", revision: 0 });
    expect(legacyBody).not.toHaveProperty("contactsReach");
    expect(legacyBody).not.toHaveProperty("contactMonthlyMicroUsd");
    expect(legacyBody).not.toHaveProperty("contactsMonthlyBudgetMicroUsd");

    // One-tap toggle OFF from revision=0 via audienceMode='only_me' (omitting contactsReach).
    const offOnlyMe = await reachOwner(
      ownerA,
      jsonRequest({ expectedRevision: 0, audienceMode: "only_me" }),
      agentA,
      "access-policy",
    );
    expect(offOnlyMe.status).toBe(200);
    expect(await offOnlyMe.json()).toMatchObject({ audienceMode: "only_me", contactsReach: false, revision: 1 });

    // One-tap toggle OFF from revision=0 via audienceMode='friends', contactsReach=false.
    const offFriends = await reachOwner(
      ownerA,
      jsonRequest({ expectedRevision: 0, audienceMode: "friends", contactsReach: false }),
      agentA,
      "access-policy",
    );
    expect(offFriends.status).toBe(200);
    expect(await offFriends.json()).toMatchObject({ audienceMode: "friends", contactsReach: false, revision: 1 });

    // Editing $0.50 / $10 caps directly from default revision=0 succeeds cleanly.
    const editCaps = await reachOwner(
      ownerA,
      jsonRequest({
        expectedRevision: 0,
        audienceMode: "friends",
        contactsReach: true,
        contactMonthlyMicroUsd: 250_000,
        contactsMonthlyBudgetMicroUsd: 5_000_000,
      }),
      agentA,
      "access-policy",
    );
    expect(editCaps.status).toBe(200);
    expect(await editCaps.json()).toMatchObject({
      audienceMode: "friends",
      contactsReach: true,
      contactMonthlyMicroUsd: 250_000,
      contactsMonthlyBudgetMicroUsd: 5_000_000,
      revision: 1,
    });
  });

  it("0645: contacts-blocks gates on reach flag, validates input, returns strict blocks shape, and fails closed on bad DB receipts", async () => {
    const rpcOff = vi.fn();
    const offHandle = matrixStrangersOwner(rpcOff, { open: () => true, enabled: () => true, reachEnabled: () => false });
    expect((await offHandle(ownerA, new Request(`https://api.test/agents/${agentA}/contacts/blocks`), agentA, "contacts-blocks")).status).toBe(503);
    expect(rpcOff).not.toHaveBeenCalled();

    const rpcInvalid = vi.fn();
    const invHandle = matrixStrangersOwner(rpcInvalid, { open: () => true, enabled: () => false, reachEnabled: () => true });
    expect((await invHandle(ownerA, new Request(`https://api.test/agents/${agentA}/contacts/blocks`, { method: "POST" }), agentA, "contacts-blocks")).status).toBe(400);
    expect((await invHandle(ownerA, new Request(`https://api.test/agents/${agentA}/contacts/blocks?foo=bar`), agentA, "contacts-blocks")).status).toBe(400);
    expect((await invHandle(ownerA, new Request("https://api.test/agents/bad/contacts/blocks"), "not-a-uuid", "contacts-blocks")).status).toBe(400);
    expect(rpcInvalid).not.toHaveBeenCalled();

    const blockedAt = "2026-12-13T12:00:00.000Z";
    const rpcOk = vi.fn(async (name: string, args: Record<string, unknown>) => {
      expect(name).toBe("agent_contact_blocks_list");
      expect(args).toEqual({ p_owner: ownerA.principal, p_agent: agentA });
      return {
        blocks: [
          {
            visitorMxid,
            visitorPrincipal: visitor.principal,
            blockAllAssistants: false,
            blockedAt,
            unexpectedExtra: "must-not-leak",
          },
        ],
      };
    });
    const handleOk = matrixStrangersOwner(rpcOk, { open: () => true, enabled: () => false, reachEnabled: () => true });
    const resOk = await handleOk(ownerA, new Request(`https://api.test/agents/${agentA}/contacts/blocks`), agentA, "contacts-blocks");
    expect(resOk.status).toBe(200);
    expect(await resOk.json()).toEqual({
      blocks: [
        {
          visitorMxid,
          visitorPrincipal: visitor.principal,
          blockAllAssistants: false,
          blockedAt,
        },
      ],
    });

    // Non-owner 403 and DB error 503.
    const handleDenied = matrixStrangersOwner(async () => { throw new MatrixAuthorityError(403); }, { open: () => true, enabled: () => false, reachEnabled: () => true });
    expect((await handleDenied(ownerA, new Request(`https://api.test/agents/${agentA}/contacts/blocks`), agentA, "contacts-blocks")).status).toBe(403);

    const handleDbError = matrixStrangersOwner(async () => { throw new Error("pg_down"); }, { open: () => true, enabled: () => false, reachEnabled: () => true });
    expect((await handleDbError(ownerA, new Request(`https://api.test/agents/${agentA}/contacts/blocks`), agentA, "contacts-blocks")).status).toBe(503);

    for (const badPayload of [
      null,
      [],
      {},
      { blocks: "nope" },
      { blocks: [null] },
      { blocks: [{ visitorMxid: agentAMxid, visitorPrincipal: visitor.principal, blockAllAssistants: false, blockedAt }] },
      { blocks: [{ visitorMxid, visitorPrincipal: "not-a-uuid", blockAllAssistants: false, blockedAt }] },
      { blocks: [{ visitorMxid, visitorPrincipal: visitor.principal, blockAllAssistants: "no", blockedAt }] },
      { blocks: [{ visitorMxid, visitorPrincipal: visitor.principal, blockAllAssistants: false, blockedAt: "" }] },
    ]) {
      const badHandle = matrixStrangersOwner(async () => badPayload, { open: () => true, enabled: () => false, reachEnabled: () => true });
      expect((await badHandle(ownerA, new Request(`https://api.test/agents/${agentA}/contacts/blocks`), agentA, "contacts-blocks")).status).toBe(503);
    }
  });
});
