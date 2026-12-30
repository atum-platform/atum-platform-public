import { describe, expect, it } from "vitest";
import {
  AGENT_MODEL_BOOTSTRAP_PROFILE,
  AgentHomePlacementSummarySchema,
  AgentModelBootstrapSchema,
  WORK_ACCOUNT_SNAPSHOT_PROFILE,
  WORK_MODEL_EFFORTS,
  WorkAccountSnapshotRequestSchema,
  WorkAccountSnapshotSchema,
  WorkHeartbeatReplySchema,
  WorkHeartbeatRequestSchema,
  WorkPlanEligibilityWithMachines16Schema,
  WorkPlanEligibilityWithMachinesSchema,
} from "../src/index.js";

const owner1 = "47500000-0000-4000-8000-000000000099";
const dev1 = "47500000-0000-4000-8000-000000000001";
const dev2 = "47500000-0000-4000-8000-000000000002";
const agent1 = "47500000-0000-4000-8000-000000000011";
const agent2 = "47500000-0000-4000-8000-000000000012";
const digest = "a".repeat(64);

function sampleCloudOffer(agentPrincipal = agent1) {
  return {
    profile: "atum.model-choice/1.1" as const,
    agentPrincipal,
    revision: 0,
    source: "default" as const,
    policyVersion: "2026-12-06.1",
    policyDigest: digest,
    choice: { v: 2 as const, source: "atum" as const, model: "gpt-luna", effort: "medium" as const },
    models: [
      {
        alias: "gpt-luna",
        displayName: "GPT-6 Luna",
        providerModel: "openai/gpt-6-luna",
        contextBudget: 128_000,
        outputBudget: 16_384,
        efforts: ["low" as const, "medium" as const, "high" as const],
        defaultEffort: "medium" as const,
        inputModalities: ["text" as const],
        supportsTools: true as const,
        cost: { currency: "USD" as const, inputPerMtok: "1.00", outputPerMtok: "4.00", maxTurnMicroProtons: 5_000_000 },
        eligibility: { state: "ready" as const },
      },
    ],
    runtimes: [{ runtime: "cloud" as const }],
    grant: {
      profile: "atum.model-grant/1" as const,
      state: "active" as const,
      alias: "default",
      model: "gpt-luna",
      effort: "medium" as const,
      policyDigest: digest,
      contextBudget: 128_000,
      outputBudget: 16_384,
      maxTurnMicroProtons: 5_000_000,
    },
  };
}

function sampleDestinations(agentPrincipal = agent1) {
  return {
    profile: "atum.model-choice/1.3" as const,
    agentPrincipal,
    revision: 1,
    policyDigest: digest,
    recommended: { source: "atum" as const, model: "gpt-luna", effort: "medium" as const },
    choices: [{ destination: "cloud" as const, source: "atum" as const, model: "gpt-luna", effort: "medium" as const }],
    dailyCap: { dailyProtons: 0, timeZone: "Asia/Ho_Chi_Minh" as const, warningPercent: 80 as const, counts: "atum_billed_only" as const },
    spend: { day: "2026-12-06", usedProtons: 0, state: "normal" as const, notice: "none" as const },
  };
}

function sampleAccountSnapshot() {
  return {
    profile: WORK_ACCOUNT_SNAPSHOT_PROFILE,
    issuedAt: 1_796_500_000_000,
    snapshotRevision: 1_796_500_000_005,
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
            displayName: "Mac Studio",
            models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", efforts: ["low" as const, "high" as const, "xhigh" as const], defaultEffort: "high" as const }],
            liveness: "online" as const,
            livenessSource: "heartbeat" as const,
            lastHeartbeatAt: 1_796_499_995_000,
            avgRttMs: 28,
          },
          {
            deviceServiceId: dev2,
            provider: "codex" as const,
            status: "stale" as const,
            observedAt: 1_796_499_000_000,
            displayName: "MacBook Pro",
            models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol" }],
            liveness: "online" as const,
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
            displayName: "Mac Studio",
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
          devices: [{ deviceServiceId: dev1, displayName: "Mac Studio", status: "connected" as const, observedAt: 1_796_499_990_000 }],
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
        connections: [{ provider: "opencode_go" as const, state: "disconnected" as const, revision: 0, models: [], modelPolicy: "none" as const }] as [
          { provider: "opencode_go"; state: "disconnected"; revision: 0; models: []; modelPolicy: "none" },
        ],
      },
    },
  };
}

describe("work liveness & model bootstrap schemas", () => {
  it("strictly validates work_heartbeat requests and replies, refusing client timestamps and missing enrollment binding", () => {
    expect(WorkHeartbeatRequestSchema.safeParse({ deviceServiceId: dev1, accountId: owner1, routeEpoch: 1, tunnelState: "online" }).success).toBe(true);
    expect(WorkHeartbeatRequestSchema.safeParse({ deviceServiceId: dev1, accountId: owner1, routeEpoch: 2, tunnelState: "degraded", avgRttMs: 145 }).success).toBe(true);
    expect(WorkHeartbeatRequestSchema.safeParse({ deviceServiceId: dev1, accountId: owner1, routeEpoch: 3, tunnelState: "sleeping", avgRttMs: 0 }).success).toBe(true);
    expect(WorkHeartbeatRequestSchema.safeParse({ deviceServiceId: dev1, accountId: owner1, routeEpoch: 4, tunnelState: "offline" }).success).toBe(true);

    for (const bad of [
      { deviceServiceId: dev1, tunnelState: "online" },
      { deviceServiceId: dev1, accountId: owner1, tunnelState: "online" },
      { deviceServiceId: dev1, routeEpoch: 1, tunnelState: "online" },
      { deviceServiceId: dev1, accountId: owner1, routeEpoch: 0, tunnelState: "online" },
      { deviceServiceId: dev1, accountId: owner1, routeEpoch: 1, tunnelState: "online", lastHeartbeatAt: 1_796_500_000_000 },
      { deviceServiceId: dev1, accountId: owner1, routeEpoch: 1, tunnelState: "online", recordedAt: 1_796_500_000_000 },
      { deviceServiceId: dev1, accountId: owner1, routeEpoch: 1, tunnelState: "online", owner: dev2 },
      { deviceServiceId: dev1, accountId: owner1, routeEpoch: 1, tunnelState: "unknown" },
      { deviceServiceId: dev1, accountId: owner1, routeEpoch: 1, tunnelState: "online", avgRttMs: -1 },
      { deviceServiceId: dev1, accountId: owner1, routeEpoch: 1, tunnelState: "online", avgRttMs: 600_001 },
      { deviceServiceId: "not-a-uuid", accountId: owner1, routeEpoch: 1, tunnelState: "online" },
    ]) {
      expect(WorkHeartbeatRequestSchema.safeParse(bad).success).toBe(false);
    }

    expect(WorkHeartbeatReplySchema.safeParse({
      deviceServiceId: dev1,
      routeEpoch: 1,
      tunnelState: "online",
      liveness: "online",
      livenessSource: "heartbeat",
      lastHeartbeatAt: 1_796_500_000_000,
      recordedAt: 1_796_500_000_000,
      avgRttMs: 42,
    }).success).toBe(true);
    expect(WorkHeartbeatReplySchema.safeParse({
      deviceServiceId: dev1,
      routeEpoch: 1,
      tunnelState: "online",
      liveness: "online",
      livenessSource: "legacy_fact",
      lastHeartbeatAt: 1_796_500_000_000,
      recordedAt: 1_796_500_000_000,
    }).success).toBe(false);
  });

  it("validates work_account_snapshot across all 4 plans and blocks Google state and secret/token leakage", () => {
    expect(WorkAccountSnapshotRequestSchema.safeParse({}).success).toBe(true);
    expect(WorkAccountSnapshotRequestSchema.safeParse({ owner: dev1 }).success).toBe(false);

    const snapshot = sampleAccountSnapshot();
    expect(WorkAccountSnapshotSchema.safeParse(snapshot).success).toBe(true);

    // Google connection / admission state is forbidden in work_account_snapshot.
    const withGoogle = structuredClone(snapshot);
    (withGoogle.accountConnections.connections as unknown[]).push({
      id: "google",
      kind: "integration",
      provider: "google",
      custody: "cloud",
      status: "connected",
      reach: { chat: "none", work: "none", agents: "all" },
    });
    expect(WorkAccountSnapshotSchema.safeParse(withGoogle).success).toBe(false);

    // Non-model integrations like drive/owner_chats are also excluded.
    const withDrive = structuredClone(snapshot);
    (withDrive.accountConnections.connections as unknown[]).push({
      id: "drive",
      kind: "integration",
      provider: "drive",
      custody: "cloud",
      status: "connected",
      reach: { chat: "none", work: "none", agents: "all" },
    });
    expect(WorkAccountSnapshotSchema.safeParse(withDrive).success).toBe(false);

    // Heartbeat liveness requires lastHeartbeatAt; legacy_fact forbids heartbeat telemetry.
    const missingHbTs = structuredClone(snapshot);
    delete (missingHbTs.plans.codex.facts[0] as Record<string, unknown>).lastHeartbeatAt;
    expect(WorkAccountSnapshotSchema.safeParse(missingHbTs).success).toBe(false);

    const legacyWithRtt = structuredClone(snapshot);
    (legacyWithRtt.plans.codex.facts[1] as Record<string, unknown>).avgRttMs = 10;
    expect(WorkAccountSnapshotSchema.safeParse(legacyWithRtt).success).toBe(false);

    // OpenCode Go forbids scheduled consent and effort metadata.
    const goScheduled = structuredClone(snapshot);
    (goScheduled.plans["opencode-go"].consent as { alsoWhenScheduled: boolean }).alsoWhenScheduled = true;
    expect(WorkAccountSnapshotSchema.safeParse(goScheduled).success).toBe(false);

    // Secret / Google OAuth token leakage is structurally rejected.
    expect(WorkAccountSnapshotSchema.safeParse({ ...snapshot, accessToken: "ya29.fake" }).success).toBe(false);
    const nestedSecret = structuredClone(snapshot);
    (nestedSecret.accountConnections.connections[0] as Record<string, unknown>).refresh_token = "1//fake";
    expect(WorkAccountSnapshotSchema.safeParse(nestedSecret).success).toBe(false);
  });

  it("validates merged plan eligibility with machines for both 3-plan and 4-plan catalogues", () => {
    const legacy = {
      plans: [
        { plan: "codex" as const, status: "selectable" as const, models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol" }], machines: [dev1, dev2] },
        { plan: "claude" as const, status: "connect" as const, models: [], machines: [] },
        { plan: "antigravity" as const, status: "unavailable" as const, models: [], machines: [] },
      ],
    };
    expect(WorkPlanEligibilityWithMachinesSchema.safeParse(legacy).success).toBe(true);
    expect(WorkPlanEligibilityWithMachines16Schema.safeParse({
      plans: [
        ...legacy.plans,
        { plan: "opencode-go" as const, status: "selectable" as const, models: [{ id: "opencode-go/deepseek-v4.1-flash", displayName: "DeepSeek V4.1 Flash" }], machines: [dev1] },
      ],
    }).success).toBe(true);

    // Out-of-order or duplicate machines fail closed.
    expect(WorkPlanEligibilityWithMachinesSchema.safeParse({ plans: [...legacy.plans].reverse() }).success).toBe(false);
    expect(WorkPlanEligibilityWithMachinesSchema.safeParse({
      plans: [{ ...legacy.plans[0], machines: [dev1, dev1] }, ...legacy.plans.slice(1)],
    }).success).toBe(false);
  });

  it("validates consolidated agent model bootstrap payload and home placement invariants", () => {
    expect(AgentHomePlacementSummarySchema.safeParse({
      locationKind: "cloud", deviceServiceId: null, homeEpoch: 1, placementRevision: 1, moveInProgress: false,
    }).success).toBe(true);
    expect(AgentHomePlacementSummarySchema.safeParse({
      locationKind: "mac", deviceServiceId: dev1, homeEpoch: 2, placementRevision: 3, moveInProgress: true,
    }).success).toBe(true);
    expect(AgentHomePlacementSummarySchema.safeParse({
      locationKind: "cloud", deviceServiceId: dev1, homeEpoch: 1, placementRevision: 1, moveInProgress: false,
    }).success).toBe(false);
    expect(AgentHomePlacementSummarySchema.safeParse({
      locationKind: "mac", deviceServiceId: null, homeEpoch: 1, placementRevision: 1, moveInProgress: false,
    }).success).toBe(false);

    const bootstrap = {
      profile: AGENT_MODEL_BOOTSTRAP_PROFILE,
      issuedAt: 1_796_500_000_000,
      snapshotRevision: 1_796_500_000_010,
      agents: [
        {
          agentPrincipal: agent1,
          cloudOffer: sampleCloudOffer(agent1),
          destinations: sampleDestinations(agent1),
          workSelection: {
            revision: 3,
            selection: { provider: "atum-work" as const, plan: "codex" as const, model: "gpt-6.2-sol", effort: "xhigh" as const, deviceServiceId: dev1 },
            efforts: [...WORK_MODEL_EFFORTS],
          },
          planEligibility: {
            plans: [
              { plan: "codex" as const, status: "selectable" as const, models: [{ id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol" }], machines: [dev1, dev2] },
              { plan: "claude" as const, status: "connect" as const, models: [], machines: [] },
              { plan: "antigravity" as const, status: "connect" as const, models: [], machines: [] },
              { plan: "opencode-go" as const, status: "connect" as const, models: [], machines: [] },
            ],
          },
          homePlacementSummary: {
            locationKind: "cloud" as const,
            deviceServiceId: null,
            homeEpoch: 1,
            placementRevision: 1,
            moveInProgress: false,
          },
        },
        {
          agentPrincipal: agent2,
          cloudOffer: sampleCloudOffer(agent2),
          destinations: sampleDestinations(agent2),
          workSelection: { revision: 0, selection: null, efforts: [...WORK_MODEL_EFFORTS] },
          planEligibility: {
            plans: [
              { plan: "codex" as const, status: "connect" as const, models: [], machines: [] },
              { plan: "claude" as const, status: "connect" as const, models: [], machines: [] },
              { plan: "antigravity" as const, status: "connect" as const, models: [], machines: [] },
              { plan: "opencode-go" as const, status: "connect" as const, models: [], machines: [] },
            ],
          },
          homePlacementSummary: null,
        },
      ],
      accountSnapshot: sampleAccountSnapshot(),
    };

    expect(AgentModelBootstrapSchema.safeParse(bootstrap).success).toBe(true);
    expect(AgentModelBootstrapSchema.safeParse({ ...bootstrap, accountSnapshot: undefined }).success).toBe(true);

    // Mismatched agentPrincipal inside cloudOffer fails closed.
    const mismatched = structuredClone(bootstrap);
    mismatched.agents[0]!.cloudOffer.agentPrincipal = agent2;
    expect(AgentModelBootstrapSchema.safeParse(mismatched).success).toBe(false);

    // Duplicate agent entries fail closed.
    const duplicated = structuredClone(bootstrap);
    duplicated.agents[1] = structuredClone(duplicated.agents[0]!);
    expect(AgentModelBootstrapSchema.safeParse(duplicated).success).toBe(false);
  });
});
