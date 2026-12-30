import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { test } from "node:test";
import { hostChatMemory } from "./host-chat-memory.ts";
import { authenticateSupervisor } from "./connection-mint.ts";
import { BoundaryError, bridgeHeader, bridgeVersion } from "./connection-device-flow.ts";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { domainRpcError } from "./domain-rpc-error.ts";

const OWNER = "64200000-0000-4000-8000-000000000031";
const OTHER_OWNER = "64200000-0000-4000-8000-000000000099";
const AGENT = "64200000-0000-4000-8000-000000000032";
const COMPUTER = "64200000-0000-4000-8000-000000000033";
const INCARNATION = "64200000-0000-4000-8000-000000000034";
const ISSUER = "https://mas.test/";
const RUNTIME_CRED = "synthetic-runtime-chat-memory";
const ROOM = "!personal1:chat.test";

interface MockEffect {
  effectId: string;
  owner: string;
  roomId: string;
  kind: "memory" | "skill" | "inbox" | "note";
  state: "open" | "claimed" | "closed";
  claimedBy: string | null;
  outcome: string | null;
  openedAtMs: number;
  commitByMs: number;
}

function createHostBridgeHarness(options: { afterSql?: () => void } = {}) {
  const binding = {
    owner: OWNER,
    agent: AGENT,
    computer: COMPUTER,
    incarnation: INCARNATION,
    generation: 1,
    audience: "owner",
    runtime: "hermes",
    state: "active",
    desired: "running",
  };
  const identity = { ...binding, issuer: ISSUER, ownerMasUser: "OWNER", masUser: "AGENT" };
  let revoked = false;
  let enrolled = true;
  let ownerStatus: "active" | "locked" | "deactivated" | "unknown" = "active";
  let agentStatus: "active" | "locked" | "deactivated" | "unknown" = "active";
  let capabilityDeny = false;
  let roomPolicy: { state: "included" | "excluded" | "resuming"; generation: number; resumePosition: number | null } = {
    state: "included",
    generation: 0,
    resumePosition: null,
  };

  const effects = new Map<string, MockEffect>();
  const observations: Array<Record<string, unknown>> = [];
  const rpcCalls: Array<{ name: string; args: Record<string, unknown> }> = [];

  const authenticate = authenticateSupervisor({
    enrollments: async () => enrolled
      ? [{
        computer: COMPUTER,
        incarnation: INCARNATION,
        owners: [OWNER],
        digest: createHash("sha256").update("host-secret").digest("hex"),
      }]
      : [],
    checkRuntime: async (cred) => {
      assert.equal(cred, RUNTIME_CRED);
      if (revoked) throw new BoundaryError(403);
      return { ...binding };
    },
  });

  const rpc: Rpc = async (name, args) => {
    rpcCalls.push({ name, args: { ...args } });
    if (name === "agent_runtime_chats_binding") {
      assert.equal(args.p_credential, RUNTIME_CRED);
      assert.equal(args.p_issuer, ISSUER);
      if (revoked) throw new BoundaryError(403);
      return { ...identity };
    }

    if (name === "chat_memory_capability_observe") {
      if (capabilityDeny) throw new MatrixAuthorityError(403);
      observations.push({ ...args });
      return {
        outcome: "ok",
        owner: args.p_owner,
        agent: args.p_agent,
        roomId: args.p_room_id ?? ROOM,
        bindingGeneration: args.p_binding_generation,
        computer: args.p_computer,
        incarnation: args.p_incarnation,
        enforced: true,
      };
    }

    if (name === "chat_memory_check") {
      assert.equal(args.p_owner, OWNER);
      const pos = args.p_position as number | null;
      let decision = "eligible";
      if (roomPolicy.generation > 0) {
        if (roomPolicy.state === "excluded") decision = "excluded";
        else if (roomPolicy.state === "resuming") decision = "resuming";
        else if (pos === null) decision = "unknown";
        else decision = pos > (roomPolicy.resumePosition ?? 0) ? "eligible" : "stale";
      }
      options.afterSql?.();
      return {
        decision,
        state: roomPolicy.state,
        generation: roomPolicy.generation,
        resumePosition: roomPolicy.resumePosition,
      };
    }

    if (name === "chat_memory_list") {
      assert.equal(args.p_owner, OWNER);
      options.afterSql?.();
      const collectorRooms = roomPolicy.generation > 0
        ? [{
          roomId: ROOM,
          state: roomPolicy.state,
          generation: roomPolicy.generation,
          resumeToken: roomPolicy.state === "included" ? "s50_0" : null,
          resumePosition: roomPolicy.resumePosition,
          resumedAtMs: roomPolicy.state === "included" ? 1_797_159_600_000 : null,
          purgeDue: 1,
          purged: 1,
          sinkEpoch: 1,
          purgeOwed: false,
        }]
        : [];
      const rooms = collectorRooms.map((r) => ({
        roomId: r.roomId,
        eligible: true,
        capability: { enforced: true },
        state: r.state,
        generation: r.generation,
        enforcement: "confirmed",
        ...(r.state === "included" && r.resumedAtMs ? { resumedAtMs: r.resumedAtMs } : {}),
        knowledgeBase: "purged",
      }));
      return { v: 1, revision: roomPolicy.generation, rooms, collectorRooms };
    }

    if (name === "chat_memory_effect_open") {
      assert.equal(args.p_owner, OWNER);
      const pos = args.p_position as number | null;
      if (roomPolicy.generation > 0) {
        if (roomPolicy.state === "excluded" || roomPolicy.state === "resuming") {
          options.afterSql?.();
          return { allowed: false, decision: roomPolicy.state, state: roomPolicy.state, generation: roomPolicy.generation, resumePosition: roomPolicy.resumePosition };
        }
        if (pos === null || pos <= (roomPolicy.resumePosition ?? 0)) {
          options.afterSql?.();
          return { allowed: false, decision: pos === null ? "unknown" : "stale", state: roomPolicy.state, generation: roomPolicy.generation, resumePosition: roomPolicy.resumePosition };
        }
      }
      const effectId = randomUUID();
      const nowMs = Date.now();
      const eff: MockEffect = {
        effectId,
        owner: OWNER,
        roomId: String(args.p_room_id),
        kind: args.p_kind as MockEffect["kind"],
        state: "open",
        claimedBy: null,
        outcome: null,
        openedAtMs: nowMs,
        commitByMs: nowMs + 10_000,
      };
      effects.set(effectId, eff);
      options.afterSql?.();
      return {
        allowed: true,
        effectId,
        roomId: eff.roomId,
        kind: eff.kind,
        state: eff.state,
        generation: roomPolicy.generation,
        openedAtMs: eff.openedAtMs,
        commitByMs: eff.commitByMs,
      };
    }

    if (name === "chat_memory_effect_claim") {
      assert.equal(args.p_owner, OWNER);
      const eff = effects.get(String(args.p_effect_id));
      if (!eff || eff.owner !== args.p_owner) return { claimed: false, reason: "not_found" };
      if (eff.kind !== "note") return { claimed: false, reason: "not_claimable_kind", kind: eff.kind, state: eff.state };
      if (eff.state === "closed") return { claimed: false, reason: "already_closed", state: eff.state, outcome: eff.outcome };
      if (eff.state === "claimed") return { claimed: false, reason: "already_claimed", state: eff.state, claimedBy: eff.claimedBy };
      eff.state = "claimed";
      eff.claimedBy = String(args.p_claimer);
      return {
        claimed: true,
        effectId: eff.effectId,
        roomId: eff.roomId,
        kind: eff.kind,
        state: eff.state,
        claimedBy: eff.claimedBy,
        claimedAtMs: Date.now(),
        commitByMs: eff.commitByMs,
      };
    }

    if (name === "chat_memory_effect_cancel") {
      assert.equal(args.p_owner, OWNER);
      const eff = effects.get(String(args.p_effect_id));
      if (!eff || eff.owner !== args.p_owner) return { cancelled: false, reason: "not_found" };
      if (eff.kind !== "note") return { cancelled: false, reason: "not_cancellable_kind", kind: eff.kind, state: eff.state };
      if (eff.state === "claimed") return { cancelled: false, reason: "already_claimed", state: eff.state, claimedBy: eff.claimedBy };
      if (eff.state === "closed") return { cancelled: eff.outcome === "cancelled", alreadyClosed: true, effectId: eff.effectId, state: eff.state, outcome: eff.outcome };
      eff.state = "closed";
      eff.outcome = "cancelled";
      return { cancelled: true, alreadyClosed: false, effectId: eff.effectId, roomId: eff.roomId, state: eff.state, outcome: eff.outcome, closedAtMs: Date.now() };
    }

    if (name === "chat_memory_effect_list_open") {
      const targetOwner = String(args.p_owner);
      const filterRoom = args.p_room_id ? String(args.p_room_id) : null;
      const open = [...effects.values()]
        .filter((e) => e.owner === targetOwner && e.state !== "closed" && (!filterRoom || e.roomId === filterRoom))
        .map((e) => ({
          effectId: e.effectId,
          roomId: e.roomId,
          kind: e.kind,
          state: e.state,
          claimedBy: e.claimedBy,
          openedAtMs: e.openedAtMs,
          claimedAtMs: e.state === "claimed" ? e.openedAtMs : null,
          commitByMs: e.commitByMs,
        }));
      return { effects: open };
    }

    if (name === "chat_memory_effect_close") {
      const eff = effects.get(String(args.p_effect_id));
      if (!eff) return { closed: false, reason: "not_found" };
      if (eff.state === "closed") return { closed: true, alreadyClosed: true, effectId: eff.effectId, roomId: eff.roomId, state: eff.state, outcome: eff.outcome };
      if (eff.kind !== "note" && args.p_outcome === "cancelled") {
        return { closed: false, reason: "cannot_cancel_non_note", kind: eff.kind, state: eff.state };
      }
      if (eff.state === "claimed" && args.p_outcome === "cancelled") {
        return { closed: false, reason: "cannot_cancel_claimed", state: eff.state, claimedBy: eff.claimedBy };
      }
      eff.state = "closed";
      eff.outcome = String(args.p_outcome);
      return { closed: true, alreadyClosed: false, effectId: eff.effectId, roomId: eff.roomId, state: eff.state, outcome: eff.outcome, closedAtMs: Date.now() };
    }

    throw new Error(`unexpected rpc ${name}`);
  };

  const handle = hostChatMemory({
    issuer: ISSUER,
    authenticateSupervisor: authenticate,
    rpc,
    mas: {
      userStatus: async ({ masUser }) =>
        (masUser === "OWNER" ? ownerStatus : agentStatus) as "active" | "locked" | "deactivated",
    },
  });

  const call = (
    segments: string[],
    payload: unknown = {},
    overrides: { headers?: Record<string, string>; body?: Record<string, unknown>; query?: string } = {},
  ) => {
    const body = {
      owner: OWNER,
      agent: AGENT,
      generation: 1,
      operationId: "op-chat-memory-1",
      processCredentialId: "b".repeat(64),
      payload,
      ...overrides.body,
    };
    const req = new Request(
      `https://shell.test/api/matrix/v1/cloud/host/chat-memory/${segments.join("/")}${overrides.query ?? ""}`,
      {
        method: "POST",
        headers: {
          [bridgeHeader]: bridgeVersion,
          authorization: "Bearer host-secret",
          "x-atum-computer": COMPUTER,
          "x-atum-incarnation": INCARNATION,
          "x-atum-runtime-credential": RUNTIME_CRED,
          "content-type": "application/json",
          ...overrides.headers,
        },
        body: JSON.stringify(body),
      },
    );
    return handle(req, segments);
  };

  return {
    call,
    binding,
    identity,
    effects,
    observations,
    rpcCalls,
    setRevoked(v: boolean) { revoked = v; },
    setEnrolled(v: boolean) { enrolled = v; },
    setOwnerStatus(v: typeof ownerStatus) { ownerStatus = v; },
    setAgentStatus(v: typeof agentStatus) { agentStatus = v; },
    setCapabilityDeny(v: boolean) { capabilityDeny = v; },
    setRoomPolicy(p: typeof roomPolicy) { roomPolicy = p; },
  };
}

test("P2d check, list, and capability/observe use verified binding identity and evaluate boundary + reply target", async () => {
  const h = createHostBridgeHarness();

  // Explicit capability/observe records observation using verified binding fields only
  const obsRes = await h.call(["capability", "observe"], { roomId: ROOM });
  assert.equal(obsRes.status, 200);
  const obsJson = await obsRes.json();
  assert.equal(obsJson.enforced, true);
  assert.equal(obsJson.bindingGeneration, 1);
  assert.equal(h.observations.length, 1);
  assert.equal(h.observations[0]!.p_owner, OWNER);
  assert.equal(h.observations[0]!.p_agent, AGENT);
  assert.equal(h.observations[0]!.p_computer, COMPUTER);
  assert.equal(h.observations[0]!.p_incarnation, INCARNATION);

  // Check on included room with boundary 50 + replyTargetPosition (T2.8a/T2.8b helper)
  h.setRoomPolicy({ state: "included", generation: 3, resumePosition: 50 });
  const checkEligible = await h.call(["check"], { roomId: ROOM, position: 60, replyTargetPosition: 40 });
  assert.equal(checkEligible.status, 200);
  assert.deepEqual(await checkEligible.json(), {
    decision: "eligible",
    state: "included",
    generation: 3,
    resumePosition: 50,
    replyTargetDecision: "stale",
  });

  // Check on stale event (position <= 50)
  const checkStale = await h.call(["check"], { roomId: ROOM, position: 50 });
  assert.equal(checkStale.status, 200);
  assert.equal((await checkStale.json()).decision, "stale");

  // Check on excluded room
  h.setRoomPolicy({ state: "excluded", generation: 4, resumePosition: null });
  const checkEx = await h.call(["check"], { roomId: ROOM, position: 99 });
  assert.equal(checkEx.status, 200);
  assert.equal((await checkEx.json()).decision, "excluded");

  // List returns rooms WITHOUT leaking resumeToken or purge internals
  h.setRoomPolicy({ state: "included", generation: 5, resumePosition: 80 });
  const listRes = await h.call(["list"], {});
  assert.equal(listRes.status, 200);
  const listJson = await listRes.json();
  assert.deepEqual(listJson, {
    v: 1,
    revision: 5,
    rooms: [{ roomId: ROOM, state: "included", generation: 5, resumePosition: 80 }],
  });
  assert.equal("resumeToken" in listJson.rooms[0]!, false);

  // Non-eligible agent (e.g. CoS) gets 403 on explicit capability/observe, while check still succeeds!
  h.setCapabilityDeny(true);
  assert.equal((await h.call(["capability", "observe"], {})).status, 403);
  assert.equal((await h.call(["check"], { roomId: ROOM, position: 90 })).status, 200);
});

test("P2d effect open/close, non-note cancel guard, cross-owner close guard, and retired claim/cancel/list-open 404", async () => {
  const h = createHostBridgeHarness();

  // Retired note-effect claim/cancel/list-open routes return 404 (Option A aggressive cut)
  assert.equal((await h.call(["effect", "claim"], { effectId: randomUUID(), claimer: "gate-1" })).status, 404);
  assert.equal((await h.call(["effect", "cancel"], { effectId: randomUUID() })).status, 404);
  assert.equal((await h.call(["effect", "list-open"], { roomId: ROOM })).status, 404);

  // Live non-note local effect (`memory`): open -> cannot close with cancelled -> closes on committed!
  const openMem = await (await h.call(["effect", "open"], { roomId: ROOM, position: 102, kind: "memory" })).json();
  assert.equal(openMem.allowed, true);
  assert.equal((await (await h.call(["effect", "close"], { effectId: openMem.effectId, outcome: "cancelled" })).json()).reason, "cannot_cancel_non_note");
  assert.equal((await (await h.call(["effect", "close"], { effectId: openMem.effectId, outcome: "committed" })).json()).closed, true);

  // Cross-owner close guard: an open effect belonging to OTHER_OWNER cannot be closed by OWNER!
  const foreignEffectId = randomUUID();
  h.effects.set(foreignEffectId, {
    effectId: foreignEffectId,
    owner: OTHER_OWNER,
    roomId: "!other:chat.test",
    kind: "memory",
    state: "open",
    claimedBy: null,
    outcome: null,
    openedAtMs: Date.now(),
    commitByMs: Date.now() + 10_000,
  });
  const crossClose = await h.call(["effect", "close"], { effectId: foreignEffectId, outcome: "terminated" });
  assert.equal(crossClose.status, 200);
  assert.deepEqual(await crossClose.json(), { closed: false, reason: "not_found" });
  assert.equal(h.effects.get(foreignEffectId)!.state, "open", "foreign owner's effect must remain untouched!");
});

test("P2d auth, strict envelope, post-I/O revocation abort, unknown action 404, and domainRpcError mapping", async () => {
  // Revocation during effect/open -> returns 403 AND aborts the never-delivered effect!
  let revokeNow = false;
  const h = createHostBridgeHarness({
    afterSql: () => {
      if (revokeNow) h.setRevoked(true);
    },
  });
  revokeNow = true;
  const revokedOpen = await h.call(["effect", "open"], { roomId: ROOM, position: 50, kind: "memory" });
  assert.equal(revokedOpen.status, 403);
  assert.equal(h.effects.size, 1);
  const [abortedEff] = [...h.effects.values()];
  assert.equal(abortedEff!.state, "closed");
  assert.equal(abortedEff!.outcome, "aborted");

  // Unknown path -> 404; bad bridge version -> 409; missing credential -> 401; untrusted headers -> 403; bad payload -> 400
  const h2 = createHostBridgeHarness();
  assert.equal((await h2.call(["unknown-action"], {})).status, 404);
  assert.equal((await h2.call(["check"], { roomId: ROOM, position: 1 }, { headers: { [bridgeHeader]: "wrong" } })).status, 409);
  assert.equal((await h2.call(["check"], { roomId: ROOM, position: 1 }, { headers: { "x-atum-runtime-credential": "" } })).status, 401);
  assert.equal((await h2.call(["check"], { roomId: ROOM, position: 1 }, { headers: { cookie: "session=1" } })).status, 403);
  assert.equal((await h2.call(["check"], { roomId: "#alias:chat.test", position: 1 })).status, 400);
  assert.equal((await h2.call(["check"], { roomId: ROOM, position: 1, owner: OTHER_OWNER })).status, 400);
  assert.equal((await h2.call(["check"], { roomId: ROOM, position: 1 }, { body: { owner: OTHER_OWNER } })).status, 403);

  // MAS participant locked -> 403; unknown -> 503
  h2.setOwnerStatus("locked");
  assert.equal((await h2.call(["check"], { roomId: ROOM, position: 1 })).status, 403);
  h2.setOwnerStatus("unknown");
  assert.equal((await h2.call(["check"], { roomId: ROOM, position: 1 })).status, 503);

  // domainRpcError mapping for chat_memory_*
  const err400 = domainRpcError("chat_memory_set", { code: "22023", message: "chat_memory_invalid" });
  assert.ok(err400 instanceof MatrixAuthorityError && err400.status === 400);
  const err403 = domainRpcError("chat_memory_capability_observe", { code: "42501", message: "chat_memory_denied" });
  assert.ok(err403 instanceof MatrixAuthorityError && err403.status === 403);
  const err503 = domainRpcError("chat_memory_list", { code: "XX000", message: "unexpected" });
  assert.ok(err503 instanceof MatrixAuthorityError && err503.status === 503);
});
