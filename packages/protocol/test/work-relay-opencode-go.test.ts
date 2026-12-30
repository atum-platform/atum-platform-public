import { readFileSync } from "node:fs";
import { expect, it } from "vitest";
import {
  WorkRelayAgentSubscriptions16Schema, WorkRelayConsentRecord16Schema, WorkRelayConsentRevoke16Schema,
  WorkRelayConsentSet16Schema, WorkRelayOpenCodeGoModelSchema, WorkRelayPlanEligibility16Schema,
  WorkRelayPlanMachines16Schema, WorkRelaySelection16Schema, WorkRelaySelectionSet16Schema,
  WorkRelaySubscriptionReport16Schema, WorkRelaySubscriptionReportReply16Schema, WorkRelaySubscriptionState16Schema,
  WorkRelaySyncPage16Schema, WorkRelaySyncPull16Schema,
} from "../src/work-relay-1.6.js";
import { WorkRelaySelectionSchema, WorkRelayPlanMachinesSchema, WorkRelaySyncPageSchema } from "../src/work-relay.js";
import { AccountConnectionsSchema } from "../src/account-connections/index.js";

const root = new URL("../../../spec/work-route/v1.6/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8"));
const contract = load("contract.json") as { fixtures: Array<{ file: string; message: string; expect: string }> };
const schemas = {
  "work.1.6.relay.selection": WorkRelaySelection16Schema,
  "work.1.6.relay.selection_set": WorkRelaySelectionSet16Schema,
  "work.1.6.plan_eligibility": WorkRelayPlanEligibility16Schema,
  "work.1.6.plan_machines": WorkRelayPlanMachines16Schema,
  "work.1.6.mac.subscription": WorkRelaySubscriptionReport16Schema,
  "work.1.6.mac.subscription.reply": WorkRelaySubscriptionReportReply16Schema,
  "work.1.6.consent.set": WorkRelayConsentSet16Schema,
  "work.1.6.consent.revoke": WorkRelayConsentRevoke16Schema,
  "work.1.6.consent.record": WorkRelayConsentRecord16Schema,
  "work.1.6.subscription.state": WorkRelaySubscriptionState16Schema,
  "work.1.6.agent.subscriptions": WorkRelayAgentSubscriptions16Schema,
  "work.1.6.sync.pull": WorkRelaySyncPull16Schema,
  "work.1.6.sync.page": WorkRelaySyncPage16Schema,
};
for (const fixture of contract.fixtures.filter(row => row.file.startsWith("fixtures/1.6/"))) {
  it(`${fixture.file} agrees with the executable reader`, () => {
    const schema = schemas[fixture.message as keyof typeof schemas];
    expect(schema.safeParse(load(fixture.file)).success).toBe(fixture.expect === "accept");
  });
}

it("keeps the original readers strict and allows the old selection in the successor", () => {
  const legacy = load("fixtures/relay/selection-device.json");
  expect(WorkRelaySelectionSchema.parse(legacy)).toEqual(WorkRelaySelection16Schema.parse(legacy));
  expect(WorkRelaySelectionSchema.safeParse(load("fixtures/1.6/selection.accept.json")).success).toBe(false);
  expect(WorkRelayPlanMachinesSchema.safeParse(load("fixtures/1.6/machines.accept.json")).success).toBe(false);
  expect(WorkRelaySyncPageSchema.safeParse(load("fixtures/1.6/sync-page.accept.json")).success).toBe(false);
});

it("admits only a bounded complete native model ID", () => {
  const prefix = "opencode-go/";
  expect(WorkRelayOpenCodeGoModelSchema.safeParse(prefix + "a".repeat(200 - prefix.length)).success).toBe(true);
  for (const id of ["", prefix, prefix + "a/b", prefix + "-a", prefix + "a\n", prefix + "á", prefix + "a".repeat(201 - prefix.length)]) {
    expect(WorkRelayOpenCodeGoModelSchema.safeParse(id).success, JSON.stringify(id)).toBe(false);
  }
});

it("keeps the separate cloud-custodied account connection contract", () => {
  const entry = { id: "opencode_go", provider: "opencode_go", kind: "apiKey", custody: "cloud", status: "connected",
    reach: { chat: "direct", work: "none", agents: "all" } };
  const registry = { profile: "atum.account-connections/1", connections: [entry] };
  expect(AccountConnectionsSchema.safeParse(registry).success).toBe(true);
  expect(AccountConnectionsSchema.safeParse({ ...registry, connections: [{ ...entry, id: "opencode-go", provider: "opencode-go" }] }).success).toBe(false);
});
