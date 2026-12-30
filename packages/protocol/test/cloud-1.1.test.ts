import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { AgentTakeResponseSchema, OutboxBodySchema, OutboxRefSchema } from "../src/agent-home.js";
import { MigrationFrameSchema, MigrationChunkHeaderSchema, DEVICE_SERVICE_SIGNING_DOMAIN } from "../src/device-service.js";

interface Fixture { file: string; message?: string; expect: "accept" | "reject" }
function fixtures(pack: string) {
  const root = new URL(`../../../spec/${pack}/v1.1/`, import.meta.url);
  const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { fixtures: Fixture[] };
  return contract.fixtures.filter(f => f.message).map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) }));
}
describe("agent-home/1.1 Zod mirrors", () => {
  for (const fixture of fixtures("agent-home").filter(f => ["agent.take.response", "outbox.body"].includes(f.message!))) {
    it(fixture.file, () => {
      const schema = fixture.message === "agent.take.response" ? AgentTakeResponseSchema : OutboxBodySchema;
      expect(schema.safeParse(fixture.value).success).toBe(fixture.expect === "accept");
    });
  }
  it("keeps reply_unreadable limited to status references", () => {
    const outbox = { outboxId: "18200000-0000-4000-8000-000000000001", bodySha256: "a".repeat(64), bodyKey: "key", statusCode: "reply_unreadable" };
    expect(OutboxRefSchema.safeParse({ ...outbox, kind: "status" }).success).toBe(true);
    expect(OutboxRefSchema.safeParse({ ...outbox, kind: "answer" }).success).toBe(false);
  });
  it("keeps stale identities in the same order as the old seq list", () => {
    expect(AgentTakeResponseSchema.safeParse({ item: null, stale: [2], staleItems: [{ seq: 3, source: "matrix", takenLeaseGeneration: 1, dispatched: false }] }).success).toBe(false);
  });
});
describe("device-service/1.1 Zod mirrors", () => {
  for (const fixture of fixtures("device-service").filter(f => f.message!.startsWith("frame.Migration"))) {
    it(fixture.file, () => expect(MigrationFrameSchema.safeParse(fixture.value).success).toBe(fixture.expect === "accept"));
  }
  it("retains the original signing domain and caps each binary chunk header", () => {
    expect(DEVICE_SERVICE_SIGNING_DOMAIN).toBe("atum.device-service.v1\0");
    expect(MigrationChunkHeaderSchema.safeParse({ migrationId: "18200000-0000-4000-8000-000000000001", offset: 0, size: 1_048_001 }).success).toBe(false);
  });
});
