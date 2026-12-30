import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  ControllerJobDefinitionResponseSchema,
  ControllerJobFireRequestSchema,
  ControllerJobFireResponseSchema,
  ControllerJobReconcileRequestSchema,
  ControllerJobResolveRequestSchema,
  ControllerJobsSnapshotSchema,
  ControllerJobsV2SnapshotSchema,
  HermesCronJobDefinitionSchema,
} from "../src/scheduled-jobs.js";

const jobId = "ar_22800000000040008000000000000005";
const routineId = "22800000-0000-4000-8000-000000000005";
const definitionDigest = "a".repeat(64);

const nativeDefinition = {
  id: jobId,
  name: "Morning brief",
  prompt: "Summarize my priorities.",
  skills: [],
  skill: null,
  model: null,
  provider: null,
  base_url: null,
  script: null,
  no_agent: false,
  monitor_script: null,
  monitor_url: null,
  context_from: null,
  schedule: { kind: "cron", expr: "30 9 * * *", display: "daily at 09:30" },
  schedule_display: "daily at 09:30",
  repeat: { times: null, completed: 0 },
  deliver: "origin",
  origin: { platform: "atum", kind: "managed_job", job_id: jobId },
  enabled_toolsets: null,
  workdir: null,
  attach_to_session: false,
  reasoning_effort: null,
  failure_deliver: null,
  interpreter: null,
} as const;

const atumExtension = {
  profile: "atum.managed-job-extension/1",
  source: { kind: "routine", routineId },
  creator: { kind: "system", templateKey: "hoi_tham", originalHomeJobId: null },
  routine: {
    schedule: { kind: "daily", hour: 9, minute: 30 },
    timezone: "America/New_York",
    notifications: true,
  },
  execution: {
    class: "agent_turn",
    budgetClass: "scheduled_occurrence",
    audiencePolicyRef: "agent-room/current",
    sourcePolicyRef: "agent-runtime/current",
  },
} as const;

const definition = { jobId, definitionRevision: 3, definitionDigest, nativeDefinition, atumExtension } as const;

describe("Hermes managed job projection", () => {
  it("keeps the v0.22.5 definition and Atum authority extension separate", () => {
    expect(HermesCronJobDefinitionSchema.parse(nativeDefinition)).toEqual(nativeDefinition);
    expect(ControllerJobDefinitionResponseSchema.parse({
      profile: "atum.controller-job-definition/1",
      agentPrincipal: "22800000-0000-4000-8000-000000000004",
      ...definition,
    })).toMatchObject(definition);
  });

  it("represents a manual run without consuming the scheduled instant", () => {
    const snapshot = {
      profile: "atum.controller-jobs/1",
      agentPrincipal: "22800000-0000-4000-8000-000000000004",
      legacyState: "clear",
      jobs: [{
        ...definition,
        executionGeneration: 0,
        clockState: "projection_only",
        runtime: {
          enabled: true,
          state: "scheduled",
          scheduledNextRunAt: 1_800_000_000_000,
          manualRunAt: 1_799_999_000_000,
          nextOccurrenceAt: 1_799_999_000_000,
          nextTrigger: "manual",
        },
      }],
    } as const;
    expect(ControllerJobsSnapshotSchema.parse(snapshot)).toEqual(snapshot);
  });

  it("rejects identity drift, a second clock and inconsistent trigger selection", () => {
    expect(() => ControllerJobResolveRequestSchema.parse({
      profile: "atum.controller-job-resolve/1",
      jobId: "../escape",
      definitionRevision: 3,
      definitionDigest,
    })).toThrow();
    const base = ControllerJobsSnapshotSchema.parse({
      profile: "atum.controller-jobs/1",
      agentPrincipal: "22800000-0000-4000-8000-000000000004",
      legacyState: "clear",
      jobs: [{
        ...definition,
        executionGeneration: 0,
        clockState: "projection_only",
        runtime: {
          enabled: false,
          state: "paused",
          scheduledNextRunAt: null,
          manualRunAt: null,
          nextOccurrenceAt: null,
          nextTrigger: null,
        },
      }],
    });
    expect(() => ControllerJobsSnapshotSchema.parse({
      ...base,
      jobs: [{ ...base.jobs[0], clockState: "armed" }],
    })).toThrow();
    expect(() => ControllerJobsSnapshotSchema.parse({
      ...base,
      jobs: [{
        ...base.jobs[0],
        runtime: { ...base.jobs[0]!.runtime, manualRunAt: 10, nextOccurrenceAt: 11, nextTrigger: "manual" },
      }],
    })).toThrow();
  });

  it("binds a durable external arm and fire claim to one nonzero execution generation", () => {
    const arm = {
      armId: "22800000-0000-4000-8000-000000000006",
      executionGeneration: 1,
      occurrenceAt: 1_800_000_000_000,
      nextTrigger: "scheduled",
      catchupWindowMs: 7_200_000,
      state: "armed",
      claimExpiresAt: null,
    } as const;
    const managed = {
      profile: "atum.controller-jobs/2",
      agentPrincipal: "22800000-0000-4000-8000-000000000004",
      legacyState: "clear",
      jobs: [{ ...definition, executionGeneration: 1, clockState: "external", arm,
        runtime: { enabled: true, state: "scheduled", scheduledNextRunAt: arm.occurrenceAt,
          manualRunAt: null, nextOccurrenceAt: arm.occurrenceAt, nextTrigger: "scheduled" } }],
    } as const;
    expect(ControllerJobsV2SnapshotSchema.parse(managed)).toEqual(managed);

    const leaseToken = "22800000-0000-4000-8000-000000000007";
    expect(ControllerJobReconcileRequestSchema.parse({
      profile: "atum.controller-job-reconcile/1", operation: "reconcile", leaseToken,
    })).toBeTruthy();
    expect(ControllerJobFireRequestSchema.parse({
      profile: "atum.controller-job-fire/1", operation: "claim", leaseToken,
    })).toBeTruthy();
    expect(ControllerJobFireResponseSchema.parse({
      profile: "atum.controller-job-fire/1", operation: "claimed",
      agentPrincipal: managed.agentPrincipal,
      fire: { ...definition, coverage: {
        profile: "atum.routine-coverage/1", sinceMs: arm.occurrenceAt-604800000, throughMs: arm.occurrenceAt,
        firstRoundup: true, includesMorningBrief: true, timezone: "Asia/Ho_Chi_Minh", header: "[Weekly roundup window] since Monday",
      }, arm: { ...arm, state: "claimed", claimExpiresAt: arm.occurrenceAt + 120_000 } },
    })).toBeTruthy();
  });

  it("rejects a managed arm whose generation differs from its job", () => {
    expect(() => ControllerJobsV2SnapshotSchema.parse({
      profile: "atum.controller-jobs/2",
      agentPrincipal: "22800000-0000-4000-8000-000000000004",
      legacyState: "clear",
      jobs: [{ ...definition, executionGeneration: 2, clockState: "external",
        runtime: { enabled: true, state: "scheduled", scheduledNextRunAt: 10,
          manualRunAt: null, nextOccurrenceAt: 10, nextTrigger: "scheduled" },
        arm: { armId: "22800000-0000-4000-8000-000000000006", executionGeneration: 1,
          occurrenceAt: 10, nextTrigger: "scheduled", catchupWindowMs: 120_000,
          state: "armed", claimExpiresAt: null } }],
    })).toThrow();
  });
});

describe("native sweep projection", () => {
  const sweep = JSON.parse(readFileSync(new URL("../../../spec/scheduled-jobs/v3/fixtures/sweep.snapshot.json", import.meta.url), "utf8"));
  it("accepts the strict sweep variant and explicit activation", () => {
    expect(ControllerJobsV2SnapshotSchema.parse(sweep).jobs[0]?.atumExtension.source.kind).toBe("sweep");
    expect(ControllerJobReconcileRequestSchema.safeParse({profile:"atum.controller-job-reconcile/2",operation:"reconcile",leaseToken:"22800000-0000-4000-8000-000000000006"}).success).toBe(true);
  });
  it("retains capacity for 64 routines plus the sweep", () => {
    const value=structuredClone(sweep);
    const example=value.jobs[0];
    for(let i=0;i<64;i++) {
      const id=`ar_capacity_${i}`;
      value.jobs.push({...example, jobId:id, atumExtension,
        nativeDefinition:{...nativeDefinition,id,origin:{...nativeDefinition.origin,job_id:id}}});
    }
    expect(ControllerJobsV2SnapshotSchema.safeParse(value).success).toBe(true);
    value.jobs.push({...example});
    expect(ControllerJobsV2SnapshotSchema.safeParse(value).success).toBe(false);
  });
  it("rejects wrong budgets, unknown fields and broken warm-up state", () => {
    for (const mutate of [
      (e: any) => { e.execution.budgetClass="scheduled_occurrence"; },
      (e: any) => { e.routine={}; },
      (e: any) => { e.sweep.warmupNextIndex=5; },
    ]) {
      const value=structuredClone(sweep); mutate(value.jobs[0].atumExtension);
      expect(ControllerJobsV2SnapshotSchema.safeParse(value).success).toBe(false);
    }
  });
});
