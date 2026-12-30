import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  WORK_CONSENT_AGENTS_MAX, WORK_CONSENT_DEVICES_MAX, WORK_CONSENT_FRESHNESS_BOUND_SECONDS, WORK_PLAN_REFUSAL_REASONS,
  WORK_SUBSCRIPTION_FACT_MAX_AGE_SECONDS, WORK_SUBSCRIPTION_FACT_REFRESH_SECONDS, WorkAgentSubscriptionsSchema, WorkConsentRecordSchema,
  WorkConsentRevokeSchema, WorkConsentSetSchema, WorkConsentSnapshotSchema, WorkLaunchArguments12Schema, WorkSubscriptionReportReplySchema,
  WorkSubscriptionReportSchema, WorkSubscriptionStateSchema, WorkSyncAck12Schema, WorkSyncPage12Schema, WorkSyncPull12Schema,
  workCloudPlanDecision, workPlanLaunchDecision,
} from "../src/work-route.js";

// The subscription amendment's consumer conformance (spec/work-route/v1.2): the pack's fixtures are the oracle.
const pack = new URL("../../../spec/work-route/v1.2/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
interface Fixture { file: string; message?: string; expect: "accept" | "reject"; violation?: string }
const contract = load("contract.json") as { fixtures: Fixture[]; parameters: Record<string, unknown>; base: { path: string } };

const schemas = {
  "work.mac.subscription": WorkSubscriptionReportSchema,
  "work.mac.subscription.reply": WorkSubscriptionReportReplySchema,
  "work.consent.set": WorkConsentSetSchema,
  "work.consent.revoke": WorkConsentRevokeSchema,
  "work.consent.record": WorkConsentRecordSchema,
  "work.subscription.state": WorkSubscriptionStateSchema,
  "work.consent.snapshot": WorkConsentSnapshotSchema,
  "work.agent.subscriptions": WorkAgentSubscriptionsSchema,
  "work.sync.pull": WorkSyncPull12Schema,
  "work.sync.ack": WorkSyncAck12Schema,
} as const;
const added = new Set(Object.keys(schemas));

describe("work-route 1.2 subscriptions: consumer conformance", () => {
  for (const fixture of contract.fixtures.filter(entry => entry.message && entry.message in schemas && entry.file.includes("/") && !entry.file.startsWith("fixtures/call-"))) {
    // A fixture inherited from 1.1 for a widened message must still pass the widened reader.
    it(`${fixture.expect}: ${fixture.file}`, () => {
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema.safeParse(load(fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }

  it("the sync page, widened with the consent snapshot, keeps every inherited page fixture and accepts the new ones", () => {
    for (const fixture of contract.fixtures.filter(entry => entry.message === "work.sync.page")) {
      const ok = WorkSyncPage12Schema.safeParse(load(fixture.file)).success;
      if (fixture.expect === "accept") expect(ok, fixture.file).toBe(true);
    }
    const withConsent = load("fixtures/sync-page-with-consent.accept.json");
    expect(WorkSyncPage12Schema.safeParse(withConsent).success).toBe(true);
    withConsent.consent.note = "x";
    expect(WorkSyncPage12Schema.safeParse(withConsent).success).toBe(false);
  });

  it("the launch tool takes only plan: codex, and nothing else the gate owns", () => {
    const args = load("fixtures/call-launch-plan.accept.json").params.arguments;
    expect(WorkLaunchArguments12Schema.safeParse(args).success).toBe(true);
    expect(WorkLaunchArguments12Schema.safeParse({ ...args, plan: "claude" }).success).toBe(false);
    expect(WorkLaunchArguments12Schema.safeParse({ ...args, provider: "codex" }).success).toBe(false);
    const { plan: _plan, ...without } = args;
    expect(WorkLaunchArguments12Schema.safeParse(without).success).toBe(true);
  });

  it("the plan refusal reasons are exactly the ones the pack widens refusal_reason with", () => {
    expect([...WORK_PLAN_REFUSAL_REASONS].sort()).toEqual([...(contract as unknown as { types: { plan_refusal_reason: { enum: string[] } } }).types.plan_refusal_reason.enum].sort());
  });

  it("the Mac's decision and the cloud's follow the pack's vectors", () => {
    for (const fixture of contract.fixtures.filter(entry => entry.message === "work.vector.plan_launch" && entry.expect === "accept")) {
      const body = load(fixture.file);
      expect(workPlanLaunchDecision(body), fixture.file).toBe(body.expect);
      expect(body.boundSeconds).toBe(WORK_CONSENT_FRESHNESS_BOUND_SECONDS);
    }
    for (const fixture of contract.fixtures.filter(entry => entry.message === "work.vector.cloud_plan" && entry.expect === "accept")) {
      const body = load(fixture.file);
      expect(workCloudPlanDecision(body), fixture.file).toBe(body.expect);
    }
  });

  it("mirrors every message the amendment adds, and the constants", () => {
    const names = new Set(contract.fixtures.filter(entry => entry.message && /^work\.(mac\.subscription|consent|subscription|agent\.subscriptions)/u.test(entry.message)).map(entry => entry.message as string));
    for (const name of names) expect(added.has(name), `${name} has a mirror`).toBe(true);
    expect(contract.parameters).toMatchObject({
      subscription_fact_refresh_seconds: WORK_SUBSCRIPTION_FACT_REFRESH_SECONDS,
      subscription_fact_max_age_seconds: WORK_SUBSCRIPTION_FACT_MAX_AGE_SECONDS,
      consent_freshness_bound_seconds: WORK_CONSENT_FRESHNESS_BOUND_SECONDS,
      consent_agents_max: WORK_CONSENT_AGENTS_MAX,
      consent_devices_max: WORK_CONSENT_DEVICES_MAX,
    });
    expect(contract.base.path).toBe("spec/work-route/v1.1");
  });
});
