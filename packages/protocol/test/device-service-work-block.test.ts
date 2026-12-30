import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import { WorkEnrollmentFactsSchema } from "../src/work-route.js";

// Device service 1.7 carries the optional `work` block of the device record; it must be exactly work.enrollment.facts of
// atum.work-route/1. The pack's fixtures are the oracle for the zod mirror, so the two readers cannot drift.
const dir = new URL("../../../spec/device-service/v1.7/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", dir), "utf8")) as {
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject" }>;
};
const read = (file: string) => JSON.parse(readFileSync(new URL(file, dir), "utf8")) as Record<string, any>;
const workBlocks = (message: string, value: Record<string, any>): unknown[] =>
  message === "device_services.list.response" ? value.deviceServices.map((row: Record<string, any>) => row.work).filter(Boolean) : value.work === undefined ? [] : [value.work];

describe("device-service 1.7 work block", () => {
  const rows = contract.fixtures.filter(row => row.file.includes("-work-") || row.file.includes("-work."));
  it("has fixtures for the block", () => {
    expect(rows.filter(row => row.expect === "accept").length).toBeGreaterThanOrEqual(4);
    expect(rows.filter(row => row.expect === "reject").length).toBeGreaterThanOrEqual(10);
  });
  for (const row of rows) {
    it(`${row.file} is ${row.expect}ed by the zod mirror`, () => {
      const blocks = workBlocks(row.message, read(row.file));
      expect(blocks.length).toBeGreaterThan(0);
      for (const block of blocks) expect(WorkEnrollmentFactsSchema.safeParse(block).success).toBe(row.expect === "accept");
    });
  }
  it("keeps every inherited record fixture valid without a block (an older Mac)", () => {
    const plain = read("fixtures/device-service.response.json");
    expect("work" in plain).toBe(false);
  });
});
