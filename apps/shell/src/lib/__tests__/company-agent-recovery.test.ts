import { describe, expect, it } from "vitest";
import { companyAIExecutionController } from "../company-ai-execution.ts";
import { companyPrivateCosController } from "../company-private-cos-controller.ts";
const id = (n: number) => `75000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const body = { schemaVersion: 1, operation: "requeue", requestId: id(1), taskId: id(2),
  invocationId: id(3), homeId: id(4), leaseToken: "l".repeat(43), leaseGeneration: 1,
  disclosureEpoch: 1, expectedGeneration: 0, effect: "none", tools: [], operationId: null };
const request = (value: unknown) => new Request("https://api.test/recovery", { method: "POST",
  headers: { authorization: `Bearer ${"b".repeat(43)}`, "x-atum-controller": id(6), "content-type": "application/json" },
  body: JSON.stringify(value) });
describe("company native recovery transport", () => {
  for (const scope of ["channel", "private"] as const) {
    it(`${scope} forwards exact recovery coordinates and evidence`, async () => {
      const calls: unknown[] = [];
      const rpc = async (name: string, args: Record<string, unknown>) => { calls.push({ name, args }); return { state: "dispatched" }; };
      const handle = scope === "channel"
        ? companyAIExecutionController(rpc, { readCompanyAIEvent: async () => ({}) }, () => true)
        : companyPrivateCosController(rpc, { room: async () => ({}), read: async () => ({}), welcome: async () => ({}) }, () => true);
      for (const operation of ["effects", "close", "requeue", "check"]) {
        expect((await handle(request({ ...body, operation }), ["executors", id(5), "recovery"])).status).toBe(200);
      }
      expect(calls).toHaveLength(4);
      expect(calls[0]).toMatchObject({ name: "company_agent_native_recovery", args: { p_executor: id(5), p_input: { ...body, operation: "effects" } } });
      for (const patch of [{ companyId: id(7) }, { attempt: 0 }, { effect: "bogus" }, { tools: ["private arguments!"] },
        { leaseGeneration: 0 }, { operationId: "oops" }, { expectedGeneration: -1 }, { requestId: null }]) {
        expect((await handle(request({ ...body, ...patch }), ["executors", id(5), "recovery"])).status).toBe(400);
      }
      expect(calls).toHaveLength(4);
    });
  }
});
