import { describe, expect, it, vi } from "vitest";
import { MatrixAuthorityError, masAuthority, matrixRpcError, type MasAuthority } from "../matrix-authority";
import { matrixPeerBots } from "../matrix-peer-bots";

const ownerA = { principal: "00000000-0000-4000-8000-000000000001", issuer: "https://mas.test/", subject: "01OWNERA" };
const ownerB = { principal: "00000000-0000-4000-8000-000000000002", issuer: "https://mas.test/", subject: "01OWNERB" };
const agentA = "00000000-0000-4000-8000-000000000011";
const agentB = "00000000-0000-4000-8000-000000000012";
const agentAMxid = "@agent-0123456789abcdef0123:atumplatform.com";
const agentBMxid = "@agent-fedcba9876543210fedc:atumplatform.com";
const ownerAMxid = "@alice:atumplatform.com";
const ownerBMxid = "@bob:atumplatform.com";
const outsiderMxid = "@carol:atumplatform.com";
const roomId = "!peer0602:atumplatform.com";
const roomId2 = "!peer0602-race:atumplatform.com";

function jsonRequest(
  body: unknown,
  path = "/peer-bots",
  method = "POST",
  extraHeaders: Record<string, string> = {},
) {
  return new Request(`https://api.test${path}`, {
    method,
    headers: { "content-type": "application/json", ...extraHeaders },
    body: JSON.stringify(body),
  });
}

function makeMasHarness(synapseHandler: (url: string, init?: RequestInit) => Promise<Response>) {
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
    },
  );
  auth.session = vi.fn(async (action: string, binding: any) => {
    if (action === "create") {
      seq += 1;
      return { data: { id: `sess-${seq}-${binding.masUser}`, attributes: { access_token: `tok-${seq}-${binding.masUser}` } } };
    }
    if (action === "revoke") {
      revoked.push(binding.sessionId);
      return {};
    }
    throw new Error(`unexpected session action: ${action}`);
  });
  return { auth, revoked };
}

describe("matrixPeerBots shell handler", () => {
  it("fails closed with 503 when ATUM_MATRIX_PEER_BOT_ENABLED is false", async () => {
    const rpc = vi.fn();
    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => false });
    const getRes = await handle(ownerA, new Request("https://api.test/peer-bots"), agentA, "peer-bots");
    const postRes = await handle(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid }), agentA, "peer-bots");
    expect(getRes.status).toBe(503);
    expect(postRes.status).toBe(503);
    expect(rpc).not.toHaveBeenCalled();
  });

  it("lists only the authenticated owner and agent with fundingReady projection (G2-3)", async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_room_list") {
        return [{ room: roomId, myScope: "Alice only", peerOwnerDisplayName: "Bob", fundingReady: true }];
      }
      if (name === "peer_bot_funding_status") {
        return { fundingReady: true };
      }
      throw new Error(`unexpected rpc: ${name}`);
    });
    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true });
    const res = await handle(ownerA, new Request("https://api.test/peer-bots"), agentA, "peer-bots");
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      rooms: [{ room: roomId, myScope: "Alice only", peerOwnerDisplayName: "Bob", fundingReady: true }],
      fundingReady: true,
    });
    expect(rpc).toHaveBeenCalledWith("peer_bot_room_list", { p_owner: ownerA.principal, p_agent: agentA });
    expect(rpc).toHaveBeenCalledWith("peer_bot_funding_status", { p_owner: ownerA.principal });
  });

  it("propagates peer_bot_funding_status errors as 503 instead of error-as-empty (G2-3)", async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_room_list") return [];
      throw new Error("db_down");
    });
    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true });
    const res = await handle(ownerA, new Request("https://api.test/peer-bots"), agentA, "peer-bots");
    expect(res.status).toBe(503);
  });

  it("updates myDailyTurns and private scope via PATCH peer-bots-room (G2-5)", async () => {
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      expect(name).toBe("peer_bot_room_update");
      expect(args).toEqual({
        p_owner: ownerA.principal,
        p_agent: agentA,
        p_room: roomId,
        p_daily_turns: 45,
        p_scope: "Updated scope",
        p_clear_scope: false,
      });
      return {
        room: roomId,
        dailyTurns: 45,
        myDailyTurns: 45,
        myScope: "Updated scope",
        peerOwnerDisplayName: "Bob",
        fundingReady: false,
        revision: 3,
      };
    });
    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true });
    const res = await handle(
      ownerA,
      jsonRequest({ dailyTurns: 45, scope: "Updated scope" }, `/peer-bots/${roomId}`, "PATCH"),
      agentA,
      "peer-bots-room",
      roomId,
    );
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ dailyTurns: 45, myScope: "Updated scope", peerOwnerDisplayName: "Bob", fundingReady: false });

    // Rejects empty/invalid PATCH payloads before hitting rpc.
    const badEmpty = await handle(ownerA, jsonRequest({}, `/peer-bots/${roomId}`, "PATCH"), agentA, "peer-bots-room", roomId);
    expect(badEmpty.status).toBe(400);
    const badTurns = await handle(ownerA, jsonRequest({ dailyTurns: 201 }, `/peer-bots/${roomId}`, "PATCH"), agentA, "peer-bots-room", roomId);
    expect(badTurns.status).toBe(400);
    const badScope = await handle(ownerA, jsonRequest({ scope: "x".repeat(2001) }, `/peer-bots/${roomId}`, "PATCH"), agentA, "peer-bots-room", roomId);
    expect(badScope.status).toBe(400);
    const badExtra = await handle(ownerA, jsonRequest({ dailyTurns: 10, maxDepth: 1 }, `/peer-bots/${roomId}`, "PATCH"), agentA, "peer-bots-room", roomId);
    expect(badExtra.status).toBe(400);
    const wrongMethod = await handle(ownerA, jsonRequest({ dailyTurns: 10 }, `/peer-bots/${roomId}`, "POST"), agentA, "peer-bots-room", roomId);
    expect(wrongMethod.status).toBe(400);
  });

  it("preserves Synapse Retry-After and retry_after_ms on 429s (G1-4 / G2-4)", async () => {
    const { auth } = makeMasHarness(async () => new Response(
      JSON.stringify({ errcode: "M_LIMIT_EXCEEDED", retry_after_ms: 17500 }),
      { status: 429, headers: { "content-type": "application/json" } },
    ));
    const rpc = vi.fn(async () => ({
      issuer: ownerA.issuer,
      initiatorMasUser: "01AGENTA",
      initiatorAgentMxid: agentAMxid,
      initiatorMxid: ownerAMxid,
      peerMxid: ownerBMxid,
      existingProposal: null,
    }));
    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    const res = await handle(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-429" }), agentA, "peer-bots");
    expect(res.status).toBe(429);
    expect(res.headers.get("Retry-After")).toBe("18");
    expect(res.headers.get("Cache-Control")).toBe("no-store");

    // Also honors Retry-After header directly (clamped to 1..300).
    const { auth: authHeader } = makeMasHarness(async () => new Response(
      JSON.stringify({ errcode: "M_LIMIT_EXCEEDED" }),
      { status: 429, headers: { "content-type": "application/json", "retry-after": "42" } },
    ));
    const handle2 = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => authHeader });
    const res2 = await handle2(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-429-hdr" }), agentA, "peer-bots");
    expect(res2.status).toBe(429);
    expect(res2.headers.get("Retry-After")).toBe("42");
  });

  it("rejects malformed propose payloads before hitting rpc or MAS", async () => {
    const rpc = vi.fn();
    const peerBotRoomCreate = vi.fn();
    const handle = matrixPeerBots(rpc, {
      open: () => true,
      enabled: () => true,
      mas: () => ({ peerBotRoomCreate } as unknown as MasAuthority),
    });
    for (const bad of [
      {},
      { peerOwnerMxid: ownerBMxid }, // missing requestId / Idempotency-Key
      { peerOwnerMxid: ownerBMxid, requestId: "bad space" },
      { peerOwnerMxid: agentBMxid, requestId: "req-1" },
      { peerOwnerMxid: "@app-moon:atumplatform.com", requestId: "req-1" },
      { peerOwnerMxid: ownerBMxid, requestId: "req-1", dailyTurns: 0 },
      { peerOwnerMxid: ownerBMxid, requestId: "req-1", dailyTurns: 201 },
      { peerOwnerMxid: ownerBMxid, requestId: "req-1", maxDepth: 4 },
      { peerOwnerMxid: ownerBMxid, requestId: "req-1", scope: "x".repeat(2001) },
      { peerOwnerMxid: ownerBMxid, requestId: "req-1", owner: "spoofed" },
      { peerOwnerMxid: ownerBMxid, requestId: "req-1", peerAgentMxid: "@not-an-agent:atumplatform.com" },
    ]) {
      const res = await handle(ownerA, jsonRequest(bad), agentA, "peer-bots");
      expect(res.status, JSON.stringify(bad)).toBe(400);
    }
    const mismatchRes = await handle(
      ownerA,
      jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-a" }, "/peer-bots", "POST", { "Idempotency-Key": "req-b" }),
      agentA,
      "peer-bots",
    );
    expect(mismatchRes.status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
    expect(peerBotRoomCreate).not.toHaveBeenCalled();
  });

  it("creates private invited-visibility room with io.atum.peer_bot.audience, orders createRoom -> invite(peerMxid) -> beforeBind -> invite(initiatorMxid), and revokes MAS session", async () => {
    const timeline: string[] = [];
    const calls: Array<{ method: string; path: string; body: any }> = [];
    const { auth, revoked } = makeMasHarness(async (url, init) => {
      const parsed = new URL(url);
      const body = init?.body ? JSON.parse(String(init.body)) : null;
      calls.push({ method: init?.method ?? "GET", path: parsed.pathname, body });
      if (parsed.pathname.endsWith("/createRoom")) {
        timeline.push("createRoom");
        return new Response(JSON.stringify({ room_id: roomId }), { status: 200 });
      }
      if (parsed.pathname.endsWith("/invite")) {
        timeline.push(`invite:${body?.user_id}`);
        return new Response(JSON.stringify({}), { status: 200 });
      }
      throw new Error(`unexpected ${parsed.pathname}`);
    });

    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_propose_context") {
        return {
          issuer: ownerA.issuer,
          initiatorMasUser: "01AGENTA",
          initiatorAgentMxid: agentAMxid,
          initiatorMxid: ownerAMxid,
          peerOwner: ownerB.principal,
          peerMxid: ownerBMxid,
        };
      }
      if (name === "peer_bot_room_propose") {
        timeline.push("beforeBind");
        return { room: roomId, state: "pending_peer", revision: 1, dailyTurns: 15 };
      }
      throw new Error(`unexpected rpc ${name}`);
    });

    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    const res = await handle(
      ownerA,
      jsonRequest({ peerOwnerMxid: ownerBMxid, dailyTurns: 15, scope: "Schedule Friday", requestId: "req-create-1" }),
      agentA,
      "peer-bots",
    );
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ room: roomId, state: "pending_peer", revision: 1, dailyTurns: 15 });
    expect(timeline).toEqual(["createRoom", `invite:${ownerBMxid}`, "beforeBind", `invite:${ownerAMxid}`]);
    expect(calls[0]!.path).toContain("/createRoom");
    expect(calls[0]!.body.invite).toBeUndefined();
    expect(calls[0]!.body.initial_state).toEqual([
      { type: "m.room.history_visibility", state_key: "", content: { history_visibility: "invited" } },
      {
        type: "io.atum.peer_bot.audience",
        state_key: "",
        content: { owners: [ownerAMxid, ownerBMxid], initiator_agent: agentAMxid },
      },
    ]);
    expect(calls[0]!.body.power_level_content_override.events).toEqual({ "io.atum.peer_bot.audience": 100 });
    expect(calls.slice(1).map((c) => c.body)).toEqual([{ user_id: ownerBMxid }, { user_id: ownerAMxid }]);
    expect(revoked).toEqual(["sess-1-01AGENTA"]);
  });

  it("does NOT destroy committed room if post-bind initiatorMxid invite fails", async () => {
    const calls: string[] = [];
    const { auth, revoked } = makeMasHarness(async (url, init) => {
      const parsed = new URL(url);
      const body = init?.body ? JSON.parse(String(init.body)) : null;
      calls.push(`${parsed.pathname}:${body?.user_id ?? ""}`);
      if (parsed.pathname.endsWith("/createRoom")) {
        return new Response(JSON.stringify({ room_id: roomId }), { status: 200 });
      }
      if (parsed.pathname.endsWith("/invite") && body?.user_id === ownerAMxid) {
        return new Response(JSON.stringify({ errcode: "M_FORBIDDEN" }), { status: 403 });
      }
      return new Response(JSON.stringify({}), { status: 200 });
    });

    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_propose_context") {
        return {
          issuer: ownerA.issuer,
          initiatorMasUser: "01AGENTA",
          initiatorAgentMxid: agentAMxid,
          initiatorMxid: ownerAMxid,
          peerOwner: ownerB.principal,
          peerMxid: ownerBMxid,
        };
      }
      if (name === "peer_bot_room_propose") {
        return { room: roomId, state: "pending_peer", revision: 1, dailyTurns: 20 };
      }
      throw new Error(`unexpected ${name}`);
    });

    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    const res = await handle(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-postbind-fail" }), agentA, "peer-bots");
    expect(res.status).toBe(403);
    expect(calls.some((c) => c.includes("/kick") || c.includes("/leave") || c.includes("/forget"))).toBe(false);
    expect(revoked).toEqual(["sess-1-01AGENTA"]);
  });

  it("replays existing proposal on matching Idempotency-Key without creating a second Matrix room and maps 23505 matrix_conflict to 409", async () => {
    const peerBotRoomCreate = vi.fn();
    const peerBotEnsureInitiatorInvited = vi.fn(async () => {});
    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_propose_context") {
        return {
          issuer: ownerA.issuer,
          initiatorMasUser: "01AGENTA",
          initiatorMxid: ownerAMxid,
          existingProposal: { room: roomId, state: "pending_peer", revision: 1, dailyTurns: 20, myState: "active", peerState: "pending" },
        };
      }
      throw new Error(`unexpected ${name}`);
    });
    const handle = matrixPeerBots(rpc, {
      open: () => true,
      enabled: () => true,
      mas: () => ({ peerBotRoomCreate, peerBotEnsureInitiatorInvited } as unknown as MasAuthority),
    });
    const res = await handle(
      ownerA,
      jsonRequest({ peerOwnerMxid: ownerBMxid }, "/peer-bots", "POST", { "Idempotency-Key": "req-replay-1" }),
      agentA,
      "peer-bots",
    );
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ room: roomId, state: "pending_peer", revision: 1, dailyTurns: 20, myState: "active", peerState: "pending" });
    expect(peerBotRoomCreate).not.toHaveBeenCalled();
    expect(peerBotEnsureInitiatorInvited).toHaveBeenCalledWith({
      agentPrincipal: agentA,
      room: roomId,
      initiatorMasUser: "01AGENTA",
      initiatorMxid: ownerAMxid,
    });

    // 23505 matrix_conflict maps to HTTP 409 (while P0001 matrix_conflict remains 403).
    expect(matrixRpcError({ code: "23505", message: "matrix_conflict" }).status).toBe(409);
    expect(matrixRpcError({ code: "P0001", message: "matrix_conflict" }).status).toBe(403);

    const conflictRpc = vi.fn(async () => {
      throw matrixRpcError({ code: "23505", message: "matrix_conflict" });
    });
    const conflictHandle = matrixPeerBots(conflictRpc, {
      open: () => true,
      enabled: () => true,
      mas: () => ({ peerBotRoomCreate, peerBotEnsureInitiatorInvited } as unknown as MasAuthority),
    });
    const conflictRes = await conflictHandle(
      ownerA,
      jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-replay-1", dailyTurns: 5 }),
      agentA,
      "peer-bots",
    );
    expect(conflictRes.status).toBe(409);
  });

  it("recovers missing post-bind initiator invite on idempotent retry (404 M_NOT_FOUND -> POST /invite) without creating a second room (P1-A)", async () => {
    const calls: Array<{ method: string; path: string; body: any }> = [];
    let firstAttempt = true;
    const { auth, revoked } = makeMasHarness(async (url, init) => {
      const parsed = new URL(url);
      const body = init?.body ? JSON.parse(String(init.body)) : null;
      calls.push({ method: init?.method ?? "GET", path: parsed.pathname, body });
      if (parsed.pathname.endsWith("/createRoom")) {
        return new Response(JSON.stringify({ room_id: roomId }), { status: 200 });
      }
      if (parsed.pathname.endsWith("/invite") && body?.user_id === ownerAMxid && firstAttempt) {
        firstAttempt = false;
        return new Response(JSON.stringify({ errcode: "M_UNKNOWN" }), { status: 500 });
      }
      if (parsed.pathname.includes("/state/m.room.member/")) {
        return new Response(JSON.stringify({ errcode: "M_NOT_FOUND" }), { status: 404 });
      }
      return new Response(JSON.stringify({}), { status: 200 });
    });

    let boundRow: Record<string, unknown> | null = null;
    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_propose_context") {
        return {
          issuer: ownerA.issuer,
          initiatorMasUser: "01AGENTA",
          initiatorAgentMxid: agentAMxid,
          initiatorMxid: ownerAMxid,
          peerOwner: ownerB.principal,
          peerMxid: ownerBMxid,
          existingProposal: boundRow,
        };
      }
      if (name === "peer_bot_room_propose") {
        boundRow = { room: roomId, state: "pending_peer", revision: 1, dailyTurns: 20, myState: "active", peerState: "pending" };
        return boundRow;
      }
      throw new Error(`unexpected ${name}`);
    });

    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    // First attempt commits DB bind then fails inviting initiatorMxid (503).
    const res1 = await handle(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-recover-init" }), agentA, "peer-bots");
    expect(res1.status).toBe(503);
    // Identical retry sees existingProposal -> GET /state/m.room.member/{initiatorMxid} 404 M_NOT_FOUND -> POST /invite -> 200!
    const res2 = await handle(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-recover-init" }), agentA, "peer-bots");
    expect(res2.status).toBe(200);
    expect(await res2.json()).toEqual(boundRow);
    expect(calls.filter((c) => c.path.endsWith("/createRoom")).length).toBe(1);
    expect(calls.some((c) => c.method === "GET" && c.path.includes(`/state/m.room.member/${encodeURIComponent(ownerAMxid)}`))).toBe(true);
    expect(calls.at(-1)).toMatchObject({ method: "POST", body: { user_id: ownerAMxid } });
    expect(revoked).toEqual(["sess-1-01AGENTA", "sess-2-01AGENTA"]);
  });

  it("skips POST /invite on idempotent retry when initiator already has any membership record (invite/join/leave) (P1-A)", async () => {
    for (const membership of ["invite", "join", "leave"]) {
      const calls: Array<{ method: string; path: string }> = [];
      const { auth, revoked } = makeMasHarness(async (url, init) => {
        const parsed = new URL(url);
        calls.push({ method: init?.method ?? "GET", path: parsed.pathname });
        if (parsed.pathname.includes("/state/m.room.member/")) {
          return new Response(JSON.stringify({ membership }), { status: 200 });
        }
        throw new Error(`should not call ${parsed.pathname}`);
      });
      const rpc = vi.fn(async () => ({
        issuer: ownerA.issuer,
        initiatorMasUser: "01AGENTA",
        initiatorMxid: ownerAMxid,
        existingProposal: { room: roomId, state: "pending_peer", revision: 1, dailyTurns: 20, myState: "active", peerState: "pending" },
      }));
      const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
      const res = await handle(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: `req-already-${membership}` }), agentA, "peer-bots");
      expect(res.status, membership).toBe(200);
      expect(calls.some((c) => c.path.endsWith("/invite")), membership).toBe(false);
      expect(revoked).toEqual(["sess-1-01AGENTA"]);
    }
  });

  it("cleans up losing room when concurrent duplicate requestId race binds an earlier room", async () => {
    const calls: string[] = [];
    const { auth, revoked } = makeMasHarness(async (url) => {
      const parsed = new URL(url);
      calls.push(parsed.pathname);
      if (parsed.pathname.endsWith("/createRoom")) {
        return new Response(JSON.stringify({ room_id: roomId2 }), { status: 200 });
      }
      return new Response(JSON.stringify({}), { status: 200 });
    });
    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_propose_context") {
        return {
          issuer: ownerA.issuer,
          initiatorMasUser: "01AGENTA",
          initiatorAgentMxid: agentAMxid,
          initiatorMxid: ownerAMxid,
          peerOwner: ownerB.principal,
          peerMxid: ownerBMxid,
        };
      }
      if (name === "peer_bot_room_propose") {
        return { room: roomId, state: "pending_peer", revision: 1, dailyTurns: 20 };
      }
      throw new Error(`unexpected ${name}`);
    });
    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    const res = await handle(
      ownerA,
      jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-race" }),
      agentA,
      "peer-bots",
    );
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ room: roomId, state: "pending_peer", revision: 1, dailyTurns: 20 });
    expect(calls.some((p) => p.includes(encodeURIComponent(roomId2)) && p.endsWith("/leave"))).toBe(true);
    expect(calls.some((p) => p.includes(encodeURIComponent(roomId2)) && p.endsWith("/forget"))).toBe(true);
    expect(revoked).toEqual(["sess-1-01AGENTA"]);
  });

  it("maps Synapse AtumInviteGuard 403 to invite_denied and cleans up pre-bind room without proposing", async () => {
    const calls: string[] = [];
    const { auth, revoked } = makeMasHarness(async (url, init) => {
      const parsed = new URL(url);
      const body = init?.body ? JSON.parse(String(init.body)) : null;
      calls.push(`${parsed.pathname}:${body?.user_id ?? ""}`);
      if (parsed.pathname.endsWith("/createRoom")) {
        return new Response(JSON.stringify({ room_id: roomId }), { status: 200 });
      }
      if (parsed.pathname.endsWith("/invite") && body?.user_id === ownerBMxid) {
        return new Response(JSON.stringify({ errcode: "M_FORBIDDEN" }), { status: 403 });
      }
      return new Response(JSON.stringify({}), { status: 200 });
    });

    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_propose_context") {
        return {
          issuer: ownerA.issuer,
          initiatorMasUser: "01AGENTA",
          initiatorAgentMxid: agentAMxid,
          initiatorMxid: ownerAMxid,
          peerOwner: ownerB.principal,
          peerMxid: ownerBMxid,
        };
      }
      throw new Error(`should not call ${name}`);
    });

    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    const res = await handle(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-403" }), agentA, "peer-bots");
    expect(res.status).toBe(403);
    expect(await res.json()).toEqual({ error: "matrix_403", details: { reason: "invite_denied" } });
    expect(calls.some((c) => c.includes("/kick"))).toBe(true);
    expect(calls.some((c) => c.includes("/leave"))).toBe(true);
    expect(calls.some((c) => c.includes("/forget"))).toBe(true);
    expect(revoked).toEqual(["sess-1-01AGENTA"]);
  });

  it("never destroys a bound room on uncertain post-bind 5xx error", async () => {
    const calls: string[] = [];
    const { auth, revoked } = makeMasHarness(async (url) => {
      const parsed = new URL(url);
      calls.push(parsed.pathname);
      if (parsed.pathname.endsWith("/createRoom")) {
        return new Response(JSON.stringify({ room_id: roomId }), { status: 200 });
      }
      return new Response(JSON.stringify({}), { status: 200 });
    });

    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_propose_context") {
        return {
          issuer: ownerA.issuer,
          initiatorMasUser: "01AGENTA",
          initiatorAgentMxid: agentAMxid,
          initiatorMxid: ownerAMxid,
          peerOwner: ownerB.principal,
          peerMxid: ownerBMxid,
        };
      }
      if (name === "peer_bot_room_propose") {
        throw new MatrixAuthorityError(503, undefined, undefined, undefined, "store_unavailable");
      }
      throw new Error(`unexpected ${name}`);
    });

    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    const res = await handle(ownerA, jsonRequest({ peerOwnerMxid: ownerBMxid, requestId: "req-5xx" }), agentA, "peer-bots");
    expect(res.status).toBe(503);
    expect(calls.some((c) => c.includes("/kick") || c.includes("/leave") || c.includes("/forget"))).toBe(false);
    expect(revoked).toEqual(["sess-1-01AGENTA"]);
  });

  it("accepts pending room by verifying /members, freezing io.atum.peer_bot.audience, inviting & joining peer agent, re-verifying /members, and committing accept RPC", async () => {
    const calls: Array<{ method: string; path: string; body: any }> = [];
    let joinedPeer = false;
    const { auth, revoked } = makeMasHarness(async (url, init) => {
      const parsed = new URL(url);
      const body = init?.body ? JSON.parse(String(init.body)) : null;
      calls.push({ method: init?.method ?? "GET", path: parsed.pathname, body });
      if (parsed.pathname.endsWith("/members")) {
        const chunk: any[] = [
          { type: "m.room.member", state_key: agentAMxid, content: { membership: "join" } },
          { type: "m.room.member", state_key: ownerAMxid, content: { membership: "join" } },
          { type: "m.room.member", state_key: ownerBMxid, content: { membership: "invite" } },
        ];
        if (joinedPeer) {
          chunk.push({ type: "m.room.member", state_key: agentBMxid, content: { membership: "join" } });
        }
        return new Response(JSON.stringify({ chunk }), { status: 200 });
      }
      if (parsed.pathname.includes("/join/")) {
        joinedPeer = true;
      }
      return new Response(JSON.stringify({}), { status: 200 });
    });

    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_accept_context") {
        return {
          issuer: ownerB.issuer,
          initiatorAgentMasUser: "01AGENTA",
          initiatorAgentMxid: agentAMxid,
          initiatorMxid: ownerAMxid,
          peerAgentMasUser: "01AGENTB",
          peerAgentMxid: agentBMxid,
          peerMxid: ownerBMxid,
        };
      }
      if (name === "peer_bot_room_accept") {
        return { room: roomId, state: "active", revision: 2 };
      }
      throw new Error(`unexpected ${name}`);
    });

    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    const res = await handle(ownerB, jsonRequest({ dailyTurns: 10, scope: "Bob private" }, `/peer-bots/${roomId}/accept`), agentB, "peer-bots-accept", roomId);
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ room: roomId, state: "active", revision: 2 });
    const freezeIdx = calls.findIndex((c) => c.method === "PUT" && c.path.includes("/state/io.atum.peer_bot.audience/"));
    const inviteIdx = calls.findIndex((c) => c.path.endsWith("/invite"));
    expect(freezeIdx).toBeGreaterThan(-1);
    expect(inviteIdx).toBeGreaterThan(freezeIdx);
    expect(calls[freezeIdx]!.body).toEqual({
      owners: [ownerAMxid, ownerBMxid],
      initiator_agent: agentAMxid,
      peer_agent: agentBMxid,
    });
    expect(calls.filter((c) => c.path.endsWith("/members")).length).toBe(2);
    expect(revoked).toEqual(["sess-2-01AGENTB", "sess-1-01AGENTA"]);
  });

  it("rejects accept with 403 room_audience_invalid when /members contains a pending outsider invite", async () => {
    const { auth, revoked } = makeMasHarness(async (url) => {
      const parsed = new URL(url);
      if (parsed.pathname.endsWith("/members")) {
        return new Response(
          JSON.stringify({
            chunk: [
              { type: "m.room.member", state_key: agentAMxid, content: { membership: "join" } },
              { type: "m.room.member", state_key: outsiderMxid, content: { membership: "invite" } },
            ],
          }),
          { status: 200 },
        );
      }
      throw new Error(`should not reach ${parsed.pathname}`);
    });

    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_accept_context") {
        return {
          issuer: ownerB.issuer,
          initiatorAgentMasUser: "01AGENTA",
          initiatorAgentMxid: agentAMxid,
          initiatorMxid: ownerAMxid,
          peerAgentMasUser: "01AGENTB",
          peerAgentMxid: agentBMxid,
          peerMxid: ownerBMxid,
        };
      }
      throw new Error(`should not call ${name}`);
    });

    const handle = matrixPeerBots(rpc, { open: () => true, enabled: () => true, mas: () => auth });
    const res = await handle(ownerB, jsonRequest({}, `/peer-bots/${roomId}/accept`), agentB, "peer-bots-accept", roomId);
    expect(res.status).toBe(403);
    expect(await res.json()).toEqual({ error: "matrix_403", details: { reason: "room_audience_invalid" } });
    expect(revoked).toEqual(["sess-1-01AGENTA"]);
  });

  it("revokes in DB first, strips agentMasUser from response, and tolerates best-effort Matrix leave failure", async () => {
    const peerBotRoomLeave = vi.fn(async () => { throw new Error("synapse down"); });
    const rpc = vi.fn(async (name: string) => {
      if (name === "peer_bot_room_revoke") {
        return { room: roomId, state: "revoked", revision: 3, myState: "revoked", peerState: "active", agentMasUser: "01AGENTB" };
      }
      throw new Error(`unexpected ${name}`);
    });

    const handle = matrixPeerBots(rpc, {
      open: () => true,
      enabled: () => true,
      mas: () => ({ peerBotRoomLeave } as unknown as MasAuthority),
    });
    const res = await handle(ownerB, jsonRequest({ leaveRoom: true }, `/peer-bots/${roomId}/revoke`), agentB, "peer-bots-revoke", roomId);
    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json).toEqual({ room: roomId, state: "revoked", revision: 3, myState: "revoked", peerState: "active" });
    expect(json.agentMasUser).toBeUndefined();
    expect(peerBotRoomLeave).toHaveBeenCalledTimes(1);
  });
});
