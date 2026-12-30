import { describe, expect, it } from "vitest";
import { AccountPlanModelsSchema } from "../src/account-connections/index.js";
import { WorkRelaySelectionSet16Schema } from "../src/work-relay-1.6.js";
import {
  WorkRelaySelectionSet16EffortV2Schema, WorkRelaySelectionSetEffortV2Schema,
  WorkRelaySubscriptionReportEffortV2Schema,
} from "../src/work-relay-effort-v2.js";
import { WorkRelaySelectionSetSchema, WorkRelaySubscriptionReportSchema } from "../src/work-relay.js";

const id = "00000000-0000-4000-8000-0000000000a1";
const choice = { provider: "atum-work", plan: "claude", model: "sonnet" };
const write = (selection: object) => ({ agentPrincipal: id, expectedRevision: 1, selection });
const model = { id: "sonnet", displayName: "Sonnet" };
const report = (entry: object, state = "connected") => ({
  deviceServiceId: id, accountId: id, routeEpoch: 1, provider: "claude", state, observedAt: 1, models: [entry],
});

describe("Work model effort v2 capability", () => {
  it("requires v2 for Max and keeps an omitted level distinct", () => {
    const max = write({ ...choice, effort: "max" });
    expect(WorkRelaySelectionSetSchema.safeParse(max).success).toBe(false);
    expect(WorkRelaySelectionSet16Schema.safeParse(max).success).toBe(false);
    expect(WorkRelaySelectionSetEffortV2Schema.parse(max)).toEqual(max);
    expect(WorkRelaySelectionSet16EffortV2Schema.parse(max)).toEqual(max);
    expect(WorkRelaySelectionSetEffortV2Schema.parse(write(choice)).selection).not.toHaveProperty("effort");
  });

  it("does not add effort to OpenCode Go", () => {
    const go = { ...choice, plan: "opencode-go", model: "opencode-go/example" };
    expect(WorkRelaySelectionSetEffortV2Schema.safeParse(write(go)).success).toBe(false);
    expect(WorkRelaySelectionSet16EffortV2Schema.parse(write(go))).toEqual(write(go));
    expect(WorkRelaySelectionSet16EffortV2Schema.safeParse(write({ ...go, effort: "max" })).success).toBe(false);
  });

  it("checks native facts without changing the published model rows", () => {
    const native = { ...model, efforts: ["low", "max"], defaultEffort: "max" };
    expect(AccountPlanModelsSchema.safeParse([native]).success).toBe(false);
    expect(WorkRelaySubscriptionReportSchema.safeParse(report(native)).success).toBe(false);
    expect(WorkRelaySubscriptionReportEffortV2Schema.parse(report(native))).toEqual(report(native));
    for (const bad of [
      report({ ...native, defaultEffort: "medium" }),
      report({ ...native, efforts: ["max", "max"] }),
      report(native, "disconnected"),
      { ...report(native), provider: "opencode-go" },
    ]) {
      expect(WorkRelaySubscriptionReportEffortV2Schema.safeParse(bad).success).toBe(false);
    }
  });
});
