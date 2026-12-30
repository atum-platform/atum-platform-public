import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  ExecutionPolicyErrorSchema,
  ExecutionPolicyModeCaseSchema,
  ExecutionPolicyOffCaseSchema,
  ExecutionPolicyOffSchema,
  ExecutionPolicySnapshotSchema,
  ExecutionPolicyUpdateSchema,
  ExecutionSelectionCaseSchema,
  ExecutionSelectionInputSchema,
  ExecutionStatusSnapshotSchema,
  ExecutionValidationCaseSchema,
  resolveExecutionSelection,
} from "../src/execution-policy.js";

const pack = new URL("../../../spec/execution-policy/v1/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));

interface Fixture {
  file: string;
  message: string;
  expect: "accept" | "reject";
}

const contract = load("contract.json") as { fixtures: Fixture[]; amendment: { previous_sha256: string } };
const schemas = {
  "policy.update.request": ExecutionPolicyUpdateSchema,
  "policy.off.request": ExecutionPolicyOffSchema,
  "policy.snapshot": ExecutionPolicySnapshotSchema,
  "status.snapshot": ExecutionStatusSnapshotSchema,
  "selection.case": ExecutionSelectionCaseSchema,
  "validation.case": ExecutionValidationCaseSchema,
  "error.response": ExecutionPolicyErrorSchema,
  "policy.off.case": ExecutionPolicyOffCaseSchema,
  "policy.mode.case": ExecutionPolicyModeCaseSchema,
};

describe("execution-policy consumer conformance", () => {
  it("records the exact frozen pin amended by Contract 6", () => {
    expect(contract.amendment.previous_sha256).toBe("310e50b8d5278619def8037127983b4e03d4a076122ee02162092d98e1984bbc");
  });

  for (const fixture of contract.fixtures) {
    it(`${fixture.expect}: ${fixture.file}`, () => {
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema, `no mirror for ${fixture.message}`).toBeDefined();
      expect(schema.safeParse(load(fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }

  for (const fixture of contract.fixtures.filter((entry) => entry.message === "selection.case" && entry.expect === "accept")) {
    it(`resolves ${fixture.file}`, () => {
      const { expected, caseId: _caseId, ...input } = ExecutionSelectionCaseSchema.parse(load(fixture.file));
      expect(resolveExecutionSelection(input)).toEqual(expected);
    });
  }

  for (const fixture of contract.fixtures.filter((entry) => entry.message === "validation.case" && entry.expect === "accept")) {
    it(`applies semantic case ${fixture.file}`, () => {
      const value = ExecutionValidationCaseSchema.parse(load(fixture.file));
      const schema = {
        "policy.snapshot": ExecutionPolicySnapshotSchema,
        "status.snapshot": ExecutionStatusSnapshotSchema,
        "selection.input": ExecutionSelectionInputSchema,
      }[value.subject];
      expect(schema.safeParse(value.value).success).toBe(value.accepted);
    });
  }

  it("refuses duplicate logical destinations and disabled IDs outside the order", () => {
    const value = load("fixtures/policy-update.request.json");
    value.order.push("cloud");
    expect(ExecutionPolicyUpdateSchema.safeParse(value).success).toBe(false);
    value.order.pop();
    value.disabled.push("mac:55555555-5555-4555-8555-555555555555");
    expect(ExecutionPolicyUpdateSchema.safeParse(value).success).toBe(false);
  });

  it("keeps the off request identity-free and exactly revision-fenced", () => {
    const value = load("fixtures/policy-off.request.json");
    expect(ExecutionPolicyOffSchema.parse(value)).toEqual(value);
    expect(ExecutionPolicyOffSchema.safeParse({ ...value, agentPrincipal: "11111111-1111-4111-8111-111111111111" }).success).toBe(false);
    expect(ExecutionPolicyOffSchema.safeParse({ requestId: value.requestId }).success).toBe(false);
  });

  it("treats stale taken work as resettable and the default order as non-authority", () => {
    const value = load("fixtures/off-stale-taken-resets.case.json");
    expect(ExecutionPolicyOffCaseSchema.parse(value).expected).toMatchObject({
      outcome: "reset", source: "default", revision: 0, answeringMode: "local",
      defaultCloudFirstIsRoutingAuthority: false,
    });
    expect(ExecutionPolicyOffCaseSchema.safeParse({ ...value, liveCloudTerm: true }).success).toBe(true);
    expect(ExecutionPolicyOffCaseSchema.parse(load("fixtures/off-stale-taken-live-term-resets.case.json")).expected.outcome).toBe("reset");
    expect(ExecutionPolicyOffCaseSchema.safeParse({
      ...value, expected: { ...value.expected, defaultCloudFirstIsRoutingAuthority: true },
    }).success).toBe(false);
  });

  it("preserves an already-local compatibility mode when live cloud work blocks off", () => {
    expect(ExecutionPolicyOffCaseSchema.parse(load("fixtures/off-disabled-cloud-busy-local.case.json")))
      .toMatchObject({ currentAnsweringMode: "local", expected: { outcome: "queue_busy", answeringMode: "local" } });
  });

  it("defers a cloud-to-local compatibility flip only for a live cloud turn", () => {
    expect(ExecutionPolicyModeCaseSchema.parse(load("fixtures/mode-cloud-disabled-live.case.json")))
      .toMatchObject({ expectedMode: "cloud", deferred: true });
    const value = load("fixtures/mode-cloud-disabled.case.json");
    expect(ExecutionPolicyModeCaseSchema.parse(value)).toMatchObject({ expectedMode: "local", deferred: false });
    expect(ExecutionPolicyModeCaseSchema.safeParse({ ...value, deferred: true }).success).toBe(false);
  });

  it("retains an active current term even after the owner disables it", () => {
    const value = load("fixtures/selection-active-turn-retained.case.json");
    value.policy.disabled.push("cloud");
    const { expected: _expected, caseId: _caseId, ...input } = ExecutionSelectionCaseSchema.parse(value);
    expect(resolveExecutionSelection(input)).toEqual({ action: "retain", desired: "cloud", reason: "active_turn" });
  });

  it("never selects a busy destination ahead of a ready fallback", () => {
    const value = load("fixtures/selection-default-cloud.case.json");
    value.inventory.cloud.activity = "busy";
    const { expected: _expected, caseId: _caseId, ...input } = ExecutionSelectionCaseSchema.parse(value);
    expect(resolveExecutionSelection(input)).toEqual({
      action: "acquire",
      desired: "mac:22222222-2222-4222-8222-222222222222",
      reason: "policy_first",
    });
  });
});
