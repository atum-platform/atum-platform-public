import { describe, expect, it } from "vitest";
import { companyAIExecutionController } from "../company-ai-execution.ts";
import { companyPrivateCosController } from "../company-private-cos-controller.ts";
const id = (n: number) => `75000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const request = (body: unknown) => new Request("https://api.test/callback", { method: "POST",
  headers: { "content-type": "application/json", authorization: `Bearer ${"b".repeat(43)}`, "x-atum-controller": id(1) }, body: JSON.stringify(body) });
const outbox = { outboxId: id(4), kind: "status", bodySha256: "a".repeat(64), bodyKey: "result" };
const base = { schemaVersion: 1, taskId: id(2) };
const channelCallbacks = [
  { ...base, operation: "complete", invocationId: id(3), outcome: "uncertain", usage: { computeSeconds: 0 } },
  { ...base, operation: "commit", seq: 1, leaseToken: "l".repeat(64), leaseGeneration: 1,
    invocationId: id(3), outcome: "uncertain", usage: { computeSeconds: 0 }, expectedGeneration: 0, outbox },
  { ...base, operation: "abandon", seq: 1, leaseToken: "l".repeat(64), leaseGeneration: 1, reason: "failed", outbox },
  { ...base, operation: "published", outboxId: id(4), publishedEvent: "$result:test", scopeDigest: "a".repeat(64), correctionRevision: 0 },
  { ...base, operation: "recover", seq: 1, leaseToken: "l".repeat(64), action: "release" },
  { ...base, operation: "release", seq: 1, leaseToken: "l".repeat(64) },
  { schemaVersion: 1, operation: "outbox", leaseToken: "l".repeat(64) },
  { schemaVersion: 1, operation: "receipt", seq: 1, originReceiptEvent: "$receipt:test" },
];
describe("attempt callback HTTP envelopes", () => {
  for (const body of channelCallbacks) {
    it(`channel ${body.operation} forwards optional attempt and refuses malformed selectors`, async () => {
      const inputs: unknown[] = [];
      const handle = companyAIExecutionController(async (_name, args) => {
        inputs.push(args.p_input); return { _error: "denied" };
      }, { readCompanyAIEvent: async () => ({}) }, () => true);
      const path = [id(5), body.operation === "complete" ? "invocations" : "agent"];
      for (const attempt of [undefined, 0, 1, 100]) {
        const input = { ...body, ...(attempt === undefined ? {} : { nativeAttempt: attempt }) };
        expect((await handle(request(input), path)).status).toBe(403);
        expect(inputs.at(-1)).toEqual(input);
      }
      for (const nativeAttempt of [null, "1", -1, 101, 0.5]) {
        expect((await handle(request({ ...body, nativeAttempt }), path)).status).toBe(400);
      }
      expect(inputs).toHaveLength(4);
    });
  }
  for (const resource of ["commit", "receipt", "recover", "outbox", "published"]) {
    it(`private ${resource} preserves its JSON envelope`, async () => {
      const inputs: unknown[] = [];
      const handle = companyPrivateCosController(async (_name, args) => {
        inputs.push(args.p_input); throw { status: 403 };
      }, { room: async () => ({}), read: async () => ({}), welcome: async () => ({}) }, () => true);
      for (const nativeAttempt of [undefined, 0, 1, 100]) {
        const input = { ...base, requestId: id(6), ...(nativeAttempt === undefined ? {} : { nativeAttempt }) };
        expect((await handle(request(input), ["executors", id(5), resource])).status).toBe(403);
        expect(inputs.at(-1)).toEqual(input);
      }
      for (const nativeAttempt of [null, "1", -1, 101, 0.5]) {
        expect((await handle(request({ ...base, nativeAttempt }), ["executors", id(5), resource])).status).toBe(400);
      }
      expect(inputs).toHaveLength(4);
    });
  }
});
