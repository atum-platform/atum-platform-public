import { createHash } from "node:crypto";
import { describe, expect, it } from "vitest";
import { companyAIExecutionController } from "../company-ai-execution.ts";
import { companyPrivateCosController } from "../company-private-cos-controller.ts";
const id = (n: number) => `75000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const body = { schemaVersion: 1, companyId: id(1), agentPrincipal: id(2),
  audience: { kind: "channel", channelId: id(3) }, roomId: "!room:test.invalid",
  threadRootEventId: "$root", triggerEventId: "$trigger", taskId: id(4), invocationId: id(5),
  disclosureEpoch: 1, leaseToken: "l".repeat(43), leaseGeneration: 1 };
const request = (value: unknown) => new Request("https://api.test/cleanup", { method: "POST",
  headers: { authorization: `Bearer ${"b".repeat(43)}`, "x-atum-controller": id(6), "content-type": "application/json" },
  body: JSON.stringify(value) });
describe("separate terminal presentation cleanup transport", () => {
  for (const scope of ["channel", "private"] as const) {
    const input = scope === "channel" ? body : { ...body,
      audience: { kind: "private", memberPrincipal: id(8), membershipIncarnation: id(9) } };
    const handler = (rpc: (name: string, args: Record<string, unknown>) => Promise<unknown>, enabled = true) => scope === "channel"
      ? companyAIExecutionController(rpc, { readCompanyAIEvent: async () => ({}) }, () => enabled)
      : companyPrivateCosController(rpc, { room: async () => ({}), read: async () => ({}), welcome: async () => ({}) }, () => enabled);
    it(`${scope} forwards exact identity and returns allow/deny without funding`, async () => {
      const calls: unknown[] = [];
      const handle = handler(async (name, args) => { calls.push({ name, args });
        return { schemaVersion: 1, allowed: false, reason: "task_not_terminal", operation: "redact_own_progress" }; });
      const response = await handle(request(input), ["executors", id(7), "presentation-cleanup"]);
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({ allowed: false, reason: "task_not_terminal" });
      expect(calls).toEqual([{ name: "company_agent_presentation_cleanup", args: { p_controller: id(6),
        p_credential_digest: createHash("sha256").update("b".repeat(43)).digest("hex"), p_executor: id(7), p_input: input } }]);
    });
    it(`${scope} rejects malformed and extra coordinates before RPC`, async () => {
      let calls = 0;
      const handle = handler(async () => { calls++; });
      for (const patch of [{ operation: "send" }, { eventId: "$other" }, { taskId: null }, { disclosureEpoch: 0 },
        { leaseGeneration: 1.5 }, { leaseToken: "bad" }, { roomId: "other" }, { threadRootEventId: "root" },
        { audience: { ...input.audience, roomId: "!other:test" } }, { schemaVersion: 2 }]) {
        expect((await handle(request({ ...input, ...patch }), ["executors", id(7), "presentation-cleanup"])).status).toBe(400);
      }
      expect(calls).toBe(0);
    });
    it(`${scope} disabled and unauthenticated requests never call RPC`, async () => {
      let calls = 0;
      const rpc = async () => { calls++; };
      expect((await handler(rpc, false)(request(input), ["executors", id(7), "presentation-cleanup"])).status).toBe(503);
      const req = request(input); req.headers.delete("authorization");
      expect((await handler(rpc)(req, ["executors", id(7), "presentation-cleanup"])).status).toBe(403);
      expect(calls).toBe(0);
    });
  }
});
