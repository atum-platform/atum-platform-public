import snapshot from "./fixtures/hermes-execution-status.json";
import { describe, expect, it } from "vitest";
import { ExecutionStatusSnapshotSchema, ExecutionPolicySnapshotSchema } from "@atum/protocol";
import { matrixExecutionPolicy } from "../execution-policy";

const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };

describe("Hermes execution compatibility", () => {
  it.each([
    { state: "idle", current: null, desired: "cloud", entry: { state: "ready" } },
    { state: "working", current: "cloud", desired: "cloud", entry: { state: "working" } },
    { state: "unavailable", current: null, desired: null, entry: { state: "offline", reason: "locked" } },
    { state: "unavailable", current: null, desired: null, entry: { state: "offline", reason: "stale" } },
    { state: "unavailable", current: null, desired: null, entry: { state: "offline", reason: "not_present" } },
    { state: "unavailable", current: null, desired: null, entry: { state: "degraded", reason: "consent_required" } },
  ])("parses and serves $state / $entry.state through the real provider boundary", async ({ entry, ...fields }) => {
    const value = { ...snapshot, ...fields, destinations: { cloud: { ...entry, observedAt: snapshot.asOf } } };
    expect(ExecutionStatusSnapshotSchema.parse(value)).toEqual(value);
    const handler = matrixExecutionPolicy(async (name, args) => {
      expect(name).toBe("matrix_execution_status");
      expect(args).toEqual({ p_owner: owner.principal, p_agent: snapshot.agentPrincipal });
      return value;
    }, { open: () => true });
    const result = await handler(owner, new Request(`https://api.test/agents/${snapshot.agentPrincipal}/execution-status`), snapshot.agentPrincipal, "execution-status");
    expect(result.status).toBe(200);
    expect(await result.json()).toEqual(value);
  });

  it("reproduces cloud-only policy versus Mac inventory schema rejection", () => {
    const value = { ...snapshot, destinations: { ...snapshot.destinations,
      "mac:22222222-2222-4222-8222-222222222222": { state: "offline", reason: "not_present", observedAt: snapshot.asOf } } };
    expect(ExecutionStatusSnapshotSchema.safeParse(value).success).toBe(false);
  });

  it("serves the matching saved Hermes policy", async () => {
    const policy = { profile: "atum.execution-policy/1", agentPrincipal: snapshot.agentPrincipal,
      revision: snapshot.policyRevision, source: "saved", order: ["cloud"], disabled: [] };
    expect(ExecutionPolicySnapshotSchema.parse(policy)).toEqual(policy);
    const handler = matrixExecutionPolicy(async () => policy, { open: () => true });
    const result = await handler(owner, new Request("https://api.test/execution-policy"), snapshot.agentPrincipal, "execution-policy");
    expect(result.status).toBe(200);
    expect(await result.json()).toEqual(policy);
  });
  it("returns the desktop inventory conflict for an unsupported Hermes policy write", async () => {
    const handler = matrixExecutionPolicy(async (name) => {
      expect(name).toBe("matrix_execution_policy_write");
      return { _executionPolicyError: { reason: "inventory_changed", revision: 7 } };
    }, { open: () => true });
    const result = await handler(owner, new Request("https://api.test/execution-policy", {
      method: "PUT", headers: { "content-type": "application/json" },
      body: JSON.stringify({ requestId: owner.principal, expectedRevision: 7, order: ["cloud"], disabled: ["cloud"] }),
    }), snapshot.agentPrincipal, "execution-policy");
    expect(result.status).toBe(409);
    expect(await result.json()).toEqual({ error: "matrix_409", details: { reason: "inventory_changed" }, revision: 7 });
  });

});
