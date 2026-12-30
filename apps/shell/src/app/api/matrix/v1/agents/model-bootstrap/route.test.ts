import { describe, expect, it } from "vitest";
import {
  AGENT_MODEL_BOOTSTRAP_PROFILE,
  WORK_ACCOUNT_SNAPSHOT_PROFILE,
  WORK_MODEL_EFFORTS,
  WORK_PLAN_PROVIDERS,
  WORK_RELAY_PLANS_16,
  type WorkLivenessState,
} from "@atum/protocol";
import { matrixAgentModelBootstrap } from "@/lib/agent-model-bootstrap";
import { matrixDeviceServices } from "@/lib/device-services";
import { domainRpcError } from "@/lib/domain-rpc-error";
import { matrixDomainHandler, type DomainIdentity, type MasAuthority, type Rpc } from "@/lib/matrix-authority";
import { workOperation } from "@/lib/work-route";

const ownerId = "47500000-0000-4000-8000-000000000001";
const otherId = "47500000-0000-4000-8000-0000000000ff";
const dev1 = "47500000-0000-4000-8000-000000000002";
const dev2 = "47500000-0000-4000-8000-000000000009";
const agent1 = "47500000-0000-4000-8000-000000000011";
const agent2 = "47500000-0000-4000-8000-000000000012";
const policyDigest = "a".repeat(64);
const owner: DomainIdentity = { issuer: "https://auth.test/", subject: "owner-sub", principal: ownerId };

function sampleCloudOffer(agentPrincipal: string) {
  return {
    profile: "atum.model-choice/1.1" as const,
    agentPrincipal,
    revision: 0,
    source: "default" as const,
    policyVersion: "2026-12-06.1",
    policyDigest,
    choice: { v: 2 as const, source: "atum" as const, model: "sonnet", effort: "medium" as const },
    models: [
      {
        alias: "sonnet",
        displayName: "Raw Sonnet",
        providerModel: "anthropic/claude-sonnet-5.5-20260928",
        contextBudget: 200_000,
        outputBudget: 16_384,
        efforts: ["low" as const, "medium" as const, "high" as const],
        defaultEffort: "medium" as const,
        inputModalities: ["text" as const],
        supportsTools: true as const,
        cost: { currency: "USD" as const, inputPerMtok: "3.00", outputPerMtok: "15.00", maxTurnMicroProtons: 5_000_000 },
        eligibility: { state: "ready" as const },
      },
    ],
    runtimes: [{ runtime: "cloud" as const }],
    grant: {
      profile: "atum.model-grant/1" as const,
      state: "active" as const,
      alias: "default",
      model: "sonnet",
      effort: "medium" as const,
      policyDigest,
      contextBudget: 200_000,
      outputBudget: 16_384,
      maxTurnMicroProtons: 5_000_000,
    },
  };
}

function sampleDestinations(agentPrincipal: string) {
  return {
    profile: "atum.model-choice/1.3" as const,
    agentPrincipal,
    revision: 1,
    policyDigest,
    recommended: { source: "atum" as const, model: "sonnet", effort: "medium" as const },
    choices: [{ destination: "cloud" as const, source: "atum" as const, model: "sonnet", effort: "medium" as const }],
    dailyCap: { dailyProtons: 0, timeZone: "Asia/Ho_Chi_Minh" as const, warningPercent: 80 as const, counts: "atum_billed_only" as const },
    spend: { day: "2026-12-06", usedProtons: 0, state: "normal" as const, notice: "none" as const },
  };
}

function sampleAccountSnapshot(snapshotRevision = 1_796_500_000_010) {
  return {
    profile: WORK_ACCOUNT_SNAPSHOT_PROFILE,
    issuedAt: 1_796_500_000_000,
    snapshotRevision,
    accountConsent: {
      state: "on" as const,
      alsoWhenScheduled: true,
      revision: 2,
      grantedAt: 1_796_499_000_000,
      pausedPlans: [],
    },
    plans: {
      codex: {
        consent: {
          provider: "codex" as const,
          state: "on" as const,
          agents: "all" as const,
          devices: [dev1, dev2],
          alsoWhenScheduled: true,
          revision: 2,
          grantedAt: 1_796_499_000_000,
        },
        facts: [
          {
            deviceServiceId: dev1,
            provider: "codex" as const,
            status: "connected" as const,
            observedAt: 1_796_499_990_000,
            displayName: "MacBook Pro",
            models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", efforts: ["low" as const, "high" as const, "xhigh" as const], defaultEffort: "high" as const }],
            liveness: "online" as const,
            livenessSource: "heartbeat" as const,
            lastHeartbeatAt: 1_796_499_995_000,
            avgRttMs: 24,
          },
          {
            deviceServiceId: dev2,
            provider: "codex" as const,
            status: "connected" as const,
            observedAt: 1_796_499_900_000,
            displayName: "Mac mini",
            models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol" }],
            liveness: "online" as WorkLivenessState,
            livenessSource: "legacy_fact" as const,
          },
        ],
        rankedMachines: [dev1, dev2],
      },
      claude: {
        consent: { provider: "claude" as const, state: "off" as const, agents: [], devices: [], alsoWhenScheduled: false, revision: 2 },
        facts: [],
        rankedMachines: [],
      },
      antigravity: {
        consent: { provider: "antigravity" as const, state: "off" as const, agents: [], devices: [], alsoWhenScheduled: false, revision: 2 },
        facts: [],
        rankedMachines: [],
      },
      "opencode-go": {
        consent: { provider: "opencode-go" as const, state: "on" as const, agents: "all" as const, devices: [dev1], alsoWhenScheduled: false, revision: 2, grantedAt: 1_796_499_000_000 },
        facts: [
          {
            deviceServiceId: dev1,
            provider: "opencode-go" as const,
            status: "connected" as const,
            observedAt: 1_796_499_990_000,
            displayName: "MacBook Pro",
            models: [{ id: "opencode-go/deepseek-v4.1-flash", displayName: "DeepSeek V4.1 Flash" }],
            liveness: "online" as const,
            livenessSource: "heartbeat" as const,
            lastHeartbeatAt: 1_796_499_995_000,
          },
        ],
        rankedMachines: [dev1],
      },
    },
    accountConnections: {
      profile: "atum.account-connections/1" as const,
      connections: [
        {
          id: "codex" as const,
          kind: "plan" as const,
          provider: "codex" as const,
          custody: "device" as const,
          status: "connected" as const,
          devices: [{ deviceServiceId: dev1, displayName: "MacBook Pro", status: "connected" as const, observedAt: 1_796_499_990_000 }],
          models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol" }],
          reach: { chat: "relay" as const, work: "native" as const, agents: "all" as const },
        },
        {
          id: "opencode_go" as const,
          kind: "apiKey" as const,
          provider: "opencode_go" as const,
          custody: "cloud" as const,
          status: "not_connected" as const,
          models: [],
          reach: { chat: "direct" as const, work: "none" as const, agents: "all" as const },
        },
      ],
    },
    subscriptions: {
      chatGptRelay: { profile: "atum.chatgpt-relay/1" as const, revision: 0, state: "disabled" as const, models: [] as [] },
      openCodeGo: {
        profile: "atum.provider-connections/1" as const,
        revision: 0,
        connections: [{ provider: "opencode_go" as const, state: "disconnected" as const, revision: 0, models: [], modelPolicy: "none" as const }],
      },
    },
  };
}

function sampleBootstrap(principals: string[] = [agent1, agent2], includeAccount = false, snapshotRevision = 1_796_500_000_010) {
  return {
    profile: AGENT_MODEL_BOOTSTRAP_PROFILE,
    issuedAt: 1_796_500_000_000,
    snapshotRevision,
    agents: principals.map((agentPrincipal, index) => ({
      agentPrincipal,
      cloudOffer: sampleCloudOffer(agentPrincipal),
      destinations: sampleDestinations(agentPrincipal),
      workSelection: index === 0
        ? {
            revision: 4,
            selection: { provider: "atum-work" as const, plan: "codex" as const, model: "gpt-6.2-sol", effort: "xhigh" as const, deviceServiceId: dev1 },
            efforts: [...WORK_MODEL_EFFORTS],
          }
        : { revision: 0, selection: null, efforts: [...WORK_MODEL_EFFORTS] },
      planEligibility: {
        plans: [
          { plan: "codex" as const, status: "selectable" as const, models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol" }], machines: [dev1, dev2] },
          { plan: "claude" as const, status: "connect" as const, models: [], machines: [] },
          { plan: "antigravity" as const, status: "connect" as const, models: [], machines: [] },
          { plan: "opencode-go" as const, status: "selectable" as const, models: [{ id: "opencode-go/deepseek-v4.1-flash", displayName: "DeepSeek V4.1 Flash" }], machines: [dev1] },
        ],
      },
      homePlacementSummary: index === 0
        ? { locationKind: "cloud" as const, deviceServiceId: null, homeEpoch: 1, placementRevision: 2, moveInProgress: false }
        : null,
    })),
    ...(includeAccount ? { accountSnapshot: sampleAccountSnapshot(snapshotRevision) } : {}),
  };
}

describe("GET /api/matrix/v1/agents/model-bootstrap", () => {
  it("batches multiple agents + includeAccount=1 in one RPC and projects managed offer names", async () => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const rpc: Rpc = async (name, args) => {
      calls.push({ name, args });
      const requested = (args.p_agents as string[] | null) ?? [agent1, agent2];
      return sampleBootstrap(requested, Boolean(args.p_include_account));
    };
    const handle = matrixAgentModelBootstrap(rpc, { open: () => true });

    const req = new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?principals=${agent2.toUpperCase()},${agent1}&includeAccount=1`);
    const res = await handle(owner, req);
    expect(res.status).toBe(200);
    expect(res.headers.get("etag")).toMatch(/^"mb1-1796500000010-[A-Za-z0-9_-]{22}"$/);
    expect(res.headers.get("x-atum-snapshot-revision")).toBe("1796500000010");
    expect(res.headers.get("cache-control")).toBe("no-store");

    const body = await res.json();
    expect(body.agents.map((a: { agentPrincipal: string }) => a.agentPrincipal)).toEqual([agent2, agent1]);
    expect(body.agents[0].cloudOffer.models[0].displayName).toBe("Sonnet 5.5");
    expect(body.accountSnapshot?.profile).toBe(WORK_ACCOUNT_SNAPSHOT_PROFILE);
    expect(body.accountSnapshot?.plans.codex.facts[0].liveness).toBe("online");
    expect(calls).toEqual([
      {
        name: "matrix_agents_model_bootstrap",
        args: { p_owner: ownerId, p_agents: [agent2, agent1], p_include_account: true },
      },
    ]);
  });

  it("returns 304 Not Modified strictly on matching content-hashed ETag, never on bare sinceRevision or stale state", async () => {
    let revision = 1_796_500_000_010;
    let dev2Liveness: "online" | "degraded" | "offline" = "online";
    const rpc: Rpc = async (_name, args) => {
      const snap = sampleBootstrap((args.p_agents as string[] | null) ?? [agent1], Boolean(args.p_include_account), revision);
      if (snap.accountSnapshot) {
        snap.accountSnapshot.plans.codex.facts[1]!.liveness = dev2Liveness;
      }
      return snap;
    };
    const handle = matrixAgentModelBootstrap(rpc, { open: () => true });

    const initial = await handle(owner, new Request("https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1"));
    expect(initial.status).toBe(200);
    const etag = initial.headers.get("etag")!;

    const hitEtag = await handle(owner, new Request("https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1", {
      headers: { "if-none-match": etag },
    }));
    expect(hitEtag.status).toBe(304);
    expect(hitEtag.headers.get("etag")).toBe(etag);
    expect(await hitEtag.text()).toBe("");

    const hitWeakEtag = await handle(owner, new Request("https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1", {
      headers: { "if-none-match": `W/${etag}` },
    }));
    expect(hitWeakEtag.status).toBe(304);

    // Matching If-None-Match + matching sinceRevision -> 304.
    const hitEtagAndRev = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1&sinceRevision=${revision}`, {
      headers: { "if-none-match": etag },
    }));
    expect(hitEtagAndRev.status).toBe(304);

    // Bare sinceRevision WITHOUT If-None-Match NEVER returns 304 (prevents stale 304 on query/liveness drift).
    const bareSinceRevision = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1&sinceRevision=${revision}`));
    expect(bareSinceRevision.status).toBe(200);

    // Wildcard If-None-Match: * NEVER returns 304.
    const wildcard = await handle(owner, new Request("https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1", {
      headers: { "if-none-match": "*" },
    }));
    expect(wildcard.status).toBe(200);

    // Changing includeAccount or principals with the old ETag NEVER returns 304 even at the same revision.
    const flippedAccount = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=0&sinceRevision=${revision}`, {
      headers: { "if-none-match": etag },
    }));
    expect(flippedAccount.status).toBe(200);
    expect(flippedAccount.headers.get("etag")).not.toBe(etag);

    const changedPrincipals = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?principals=${agent1},${agent2}&includeAccount=1&sinceRevision=${revision}`, {
      headers: { "if-none-match": etag },
    }));
    expect(changedPrincipals.status).toBe(200);

    // Another Mac transitioning online -> degraded even at the SAME snapshotRevision invalidates ETag -> 200.
    dev2Liveness = "degraded";
    const decayedMac = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1&sinceRevision=${revision}`, {
      headers: { "if-none-match": etag },
    }));
    expect(decayedMac.status).toBe(200);
    expect(decayedMac.headers.get("etag")).not.toBe(etag);
    dev2Liveness = "online";

    // Mismatched If-None-Match even with matching sinceRevision returns 200 to stay sound.
    const mismatchEtag = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1&sinceRevision=${revision}`, {
      headers: { "if-none-match": '"stale-etag"' },
    }));
    expect(mismatchEtag.status).toBe(200);

    // Revision bump invalidates both sinceRevision and If-None-Match.
    revision += 1;
    const bumped = await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1&sinceRevision=${revision - 1}`, {
      headers: { "if-none-match": etag },
    }));
    expect(bumped.status).toBe(200);
    expect(bumped.headers.get("x-atum-snapshot-revision")).toBe(String(revision));
  });

  it("enforces fail-closed auth via matrixDomainHandler (1 MAS introspect + 1 identity handle + 1 DB RPC)", async () => {
    const rpcCalls: string[] = [];
    let introspectCalls = 0;
    const mas: MasAuthority = {
      async introspect(token: string) {
        introspectCalls += 1;
        if (token !== "valid-native-token") return { active: false };
        const now = Math.floor(Date.now() / 1000);
        return {
          active: true,
          sub: owner.subject,
          iss: owner.issuer,
          scope: "openid",
          token_type: "access_token",
          client_id: "native-client",
          nbf: now - 60,
          exp: now + 600,
        };
      },
      async userStatus() { return "active"; },
      async agentUser() { throw new Error("unused"); },
      async session() { throw new Error("unused"); },
    };
    const rpc: Rpc = async (name, args) => {
      rpcCalls.push(name);
      if (name === "matrix_identity_handle") return { principal: ownerId, handle: "owner" };
      if (name === "matrix_resolve_principal_named" || name === "matrix_resolve_principal") return { principal: ownerId };
      if (name === "matrix_agents_model_bootstrap") {
        return sampleBootstrap((args.p_agents as string[] | null) ?? [agent1], Boolean(args.p_include_account));
      }
      throw new Error(`unexpected rpc ${name}`);
    };
    const handler = matrixDomainHandler(
      {
        issuer: owner.issuer,
        nativeClientId: "native-client",
      },
      mas,
      rpc,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      {
        deviceServices: matrixDeviceServices(rpc, { open: () => true, mas: () => mas }),
        answering: async () => new Response(null, { status: 500 }),
        serviceStatus: async () => new Response(null, { status: 500 }),
        executionPolicy: async () => new Response(null, { status: 500 }),
        modelChoice: async () => new Response(null, { status: 500 }),
        agentModelBootstrap: matrixAgentModelBootstrap(rpc, { open: () => true }),
        dailyCapNotice: async () => new Response(null, { status: 500 }),
        sweep: async () => new Response(null, { status: 500 }),
      },
    );

    // Missing bearer -> 401
    const unauth = await handler(new Request("https://api.test/api/matrix/v1/agents/model-bootstrap"), "agent-model-bootstrap");
    expect(unauth.status).toBe(401);

    // Cookie or forged x-atum-principal header -> 403 fail-closed
    const withCookie = await handler(new Request("https://api.test/api/matrix/v1/agents/model-bootstrap", {
      headers: { authorization: "Bearer valid-native-token", cookie: "session=1" },
    }), "agent-model-bootstrap");
    expect(withCookie.status).toBe(403);

    const withPrincipal = await handler(new Request("https://api.test/api/matrix/v1/agents/model-bootstrap", {
      headers: { authorization: "Bearer valid-native-token", "x-atum-principal": otherId },
    }), "agent-model-bootstrap");
    expect(withPrincipal.status).toBe(403);

    // Valid native bearer -> exact 1 MAS introspect + 1 identity resolution + 1 bootstrap RPC!
    rpcCalls.length = 0;
    introspectCalls = 0;
    const ok = await handler(new Request("https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1", {
      headers: { authorization: "Bearer valid-native-token" },
    }), "agent-model-bootstrap");
    expect(ok.status).toBe(200);
    expect(introspectCalls).toBe(1);
    expect(rpcCalls.filter((n) => n === "matrix_agents_model_bootstrap")).toHaveLength(1);
  });

  it("rejects malformed queries, closed gate, mismatched agents, and any Google token/secret leakage", async () => {
    let calls = 0;
    const closed = matrixAgentModelBootstrap(async () => { calls += 1; return sampleBootstrap(); }, { open: () => false });
    expect((await closed(owner, new Request("https://api.test/api/matrix/v1/agents/model-bootstrap"))).status).toBe(503);
    expect(calls).toBe(0);

    const open = matrixAgentModelBootstrap(async () => { calls += 1; return sampleBootstrap(); }, { open: () => true });
    for (const badUrl of [
      "https://api.test/api/matrix/v1/agents/model-bootstrap?unknown=1",
      "https://api.test/api/matrix/v1/agents/model-bootstrap?principals=",
      "https://api.test/api/matrix/v1/agents/model-bootstrap?principals=not-a-uuid",
      `https://api.test/api/matrix/v1/agents/model-bootstrap?principals=${agent1},${agent1}`,
      "https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=true",
      "https://api.test/api/matrix/v1/agents/model-bootstrap?sinceRevision=-1",
      "https://api.test/api/matrix/v1/agents/model-bootstrap?sinceRevision=abc",
      `https://api.test/api/matrix/v1/agents/model-bootstrap?principals=${agent1}&principals=${agent2}`,
    ]) {
      expect((await open(owner, new Request(badUrl))).status).toBe(400);
    }
    expect((await open(owner, new Request("https://api.test/api/matrix/v1/agents/model-bootstrap", { method: "POST" }))).status).toBe(400);
    expect(calls).toBe(0);

    // Leaked Google access token inside SQL response fails closed with 503.
    const leaky = matrixAgentModelBootstrap(async () => {
      const payload = sampleBootstrap([agent1], true);
      (payload.accountSnapshot!.accountConnections.connections[0] as Record<string, unknown>).access_token = "ya29.secret";
      return payload;
    }, { open: () => true });
    expect((await leaky(owner, new Request("https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1"))).status).toBe(503);

    // Leaked Google connection/admission state inside accountSnapshot fails closed with 503.
    const googleLeak = matrixAgentModelBootstrap(async () => {
      const payload = sampleBootstrap([agent1], true);
      (payload.accountSnapshot!.accountConnections.connections as unknown[]).push({
        id: "google",
        kind: "integration",
        provider: "google",
        custody: "cloud",
        status: "connected",
        reach: { chat: "none", work: "none", agents: "all" },
      });
      return payload;
    }, { open: () => true });
    expect((await googleLeak(owner, new Request("https://api.test/api/matrix/v1/agents/model-bootstrap?includeAccount=1"))).status).toBe(503);

    // Returned principals out of requested order fails closed with 503.
    const wrongOrder = matrixAgentModelBootstrap(async () => sampleBootstrap([agent1, agent2]), { open: () => true });
    expect((await wrongOrder(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?principals=${agent2},${agent1}`))).status).toBe(503);

    // SQL not-found maps to 404 via domainRpcError.
    const notFound = matrixAgentModelBootstrap(async () => {
      throw domainRpcError("matrix_agents_model_bootstrap", { code: "P0001", message: "matrix_not_found" });
    }, { open: () => true });
    expect((await notFound(owner, new Request(`https://api.test/api/matrix/v1/agents/model-bootstrap?principals=${agent1}`))).status).toBe(404);
  });
});

describe("work-route Slice 1 operations (Vitest)", () => {
  it("routes work_heartbeat, work_account_snapshot, and merged single-RPC work_plan_eligibility_read", async () => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const hbReply = {
      deviceServiceId: dev1,
      routeEpoch: 1,
      tunnelState: "online" as const,
      liveness: "online" as const,
      livenessSource: "heartbeat" as const,
      lastHeartbeatAt: 1_796_500_000_000,
      recordedAt: 1_796_500_000_000,
      avgRttMs: 31,
    };
    const acctSnap = sampleAccountSnapshot();
    const mergedPlans16 = WORK_RELAY_PLANS_16.map((plan) => ({
      plan,
      status: plan === "codex" ? ("selectable" as const) : ("connect" as const),
      models: plan === "codex" ? [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol" }] : [],
      machines: plan === "codex" ? [dev1, dev2] : [],
    }));
    const rpc: Rpc = async (name, args) => {
      calls.push({ name, args });
      if (name === "device_service_work_heartbeat") return hbReply;
      if (name === "device_service_work_account_snapshot") return acctSnap;
      if (name === "device_service_work_plan_eligibility_with_machines_read") {
        return { plans: mergedPlans16.slice(0, (args.p_plans as string[]).length) };
      }
      if (name === "device_service_work_plan_eligibility_read") {
        return {
          plans: mergedPlans16.slice(0, (args.p_plans as string[]).length).map(({ machines: _m, ...row }) => row),
        };
      }
      throw new Error(`unexpected ${name}`);
    };

    expect(await workOperation(rpc, ownerId, { operation: "work_heartbeat", deviceServiceId: dev1, accountId: ownerId, routeEpoch: 1, tunnelState: "online", avgRttMs: 31 }, null))
      .toEqual(hbReply);
    expect(await workOperation(rpc, ownerId, { operation: "work_account_snapshot" }, null))
      .toEqual(acctSnap);

    // Single merged RPC when supportsSelectionDevice = true (both 3-plan and 4-plan).
    const withMachines3 = await workOperation(rpc, ownerId, { operation: "work_plan_eligibility_read", agentPrincipal: agent1 }, null, false, true, false);
    expect(withMachines3).toEqual({ plans: mergedPlans16.slice(0, WORK_PLAN_PROVIDERS.length) });
    const withMachines4 = await workOperation(rpc, ownerId, { operation: "work_plan_eligibility_read", agentPrincipal: agent1 }, null, false, true, true);
    expect(withMachines4).toEqual({ plans: mergedPlans16 });

    expect(calls.map((c) => c.name)).toEqual([
      "device_service_work_heartbeat",
      "device_service_work_account_snapshot",
      "device_service_work_plan_eligibility_with_machines_read",
      "device_service_work_plan_eligibility_with_machines_read",
    ]);
  });
});
