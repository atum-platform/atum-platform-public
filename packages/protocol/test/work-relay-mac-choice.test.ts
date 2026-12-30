import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  WORK_RELAY_MACHINES_MAX, WorkRelayMachinesSchema, WorkRelayPlanMachinesSchema, WorkRelaySelectionSchema, WorkRelaySelectionSetSchema,
} from "../src/work-relay.js";

// atum.work-route/1.5 (spec/work-route/v1.5): the optional Mac on the selection, its write semantics and the ranked machines read.
const root = new URL("../../../spec/work-route/v1.5/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8"));
const contract = load("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const device = "47500000-0000-4000-8000-0000000000d1";
const agent = "47500000-0000-4000-8000-0000000000a1";
const choice = { provider: "atum-work", plan: "codex", model: "gpt-6.2-sol" };

describe("work-route/1.5 Mac choice", () => {
  it("accepts a selection with and without deviceServiceId and rejects unknown keys", () => {
    expect(WorkRelaySelectionSchema.safeParse({ ...choice, revision: 1 }).success).toBe(true);
    expect(WorkRelaySelectionSchema.safeParse({ ...choice, revision: 1, deviceServiceId: device }).success).toBe(true);
    expect(WorkRelaySelectionSchema.safeParse({ ...choice, revision: 1, deviceServiceId: null }).success).toBe(false);
    expect(WorkRelaySelectionSchema.safeParse({ ...choice, revision: 1, deviceServiceId: "mac-mini" }).success).toBe(false);
    expect(WorkRelaySelectionSchema.safeParse({ ...choice, revision: 1, deviceName: "Mac mini" }).success).toBe(false);
  });

  it("the write distinguishes absent (keep), null (Automatic) and a UUID, and never takes a revision", () => {
    const write = (selection: Record<string, unknown>) => WorkRelaySelectionSetSchema.safeParse({ agentPrincipal: agent, expectedRevision: 3, selection });
    expect(write(choice).success).toBe(true);
    expect(write(choice).success && Object.hasOwn(write(choice).data!.selection, "deviceServiceId")).toBe(false);
    const automatic = write({ ...choice, deviceServiceId: null });
    expect(automatic.success && automatic.data.selection.deviceServiceId).toBeNull();
    const named = write({ ...choice, deviceServiceId: device });
    expect(named.success && named.data.selection.deviceServiceId).toBe(device);
    expect(write({ ...choice, deviceServiceId: "nope" }).success).toBe(false);
    expect(write({ ...choice, revision: 4 }).success).toBe(false);
    expect(write({ ...choice, deviceName: "Mac mini" }).success).toBe(false);
  });

  it("the machines read lists each plan once, unique, bounded, and carries no names", () => {
    const plans = (machines: string[]) => ({ plans: ["codex", "claude", "antigravity"].map(plan => ({ plan, machines: plan === "codex" ? machines : [] })) });
    expect(WorkRelayPlanMachinesSchema.safeParse(plans([device])).success).toBe(true);
    expect(WorkRelayPlanMachinesSchema.safeParse(plans([device, device])).success).toBe(false);
    expect(WorkRelayMachinesSchema.safeParse(Array.from({ length: WORK_RELAY_MACHINES_MAX + 1 }, (_, i) => `47500000-0000-4000-8000-${String(i).padStart(12, "0")}`)).success).toBe(false);
    expect(WorkRelayPlanMachinesSchema.safeParse({ plans: plans([device]).plans.slice(1) }).success).toBe(false);
    expect(WorkRelayPlanMachinesSchema.safeParse({ plans: [{ plan: "codex", machines: [device], names: ["Mac"] }, ...plans([]).plans.slice(1)] }).success).toBe(false);
  });

  const readers: Record<string, (value: unknown) => boolean> = {
    "work.relay.selection": value => WorkRelaySelectionSchema.safeParse(value).success,
    "work.relay.selection_set": value => WorkRelaySelectionSetSchema.safeParse(value).success,
    "work.plan_machines": value => WorkRelayPlanMachinesSchema.safeParse(value).success,
  };
  for (const fixture of contract.fixtures.filter(f => f.message !== undefined && f.file.includes("selection-") || f.file.includes("plan-machines"))) {
    it(`pack fixture ${fixture.file} agrees with the executable reader`, () => {
      const read = readers[fixture.message!];
      expect(read, fixture.message).toBeDefined();
      expect(read!(load(fixture.file))).toBe(fixture.expect === "accept");
    });
  }

  it("the frozen 1.4 selection fixture is carried unchanged and still parses", () => {
    expect(WorkRelaySelectionSchema.safeParse(load("fixtures/relay/selection.json")).success).toBe(true);
  });
});
