import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  WORK_SETTLEMENT_REPORTS_MAX,
  WORK_SETTLEMENT_RETENTION_DAYS,
  WorkAgentSettlementsSchema,
  WorkSettlementsReplySchema,
  WorkSettlementsReportSchema,
} from "../src/work-route.js";

// The settlement amendment's consumer conformance (spec/work-route/v1.1): the pack's fixtures are the oracle.
const pack = new URL("../../../spec/work-route/v1.1/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
interface Fixture { file: string; message?: string; expect: "accept" | "reject"; violation?: string }
const contract = load("contract.json") as { fixtures: Fixture[]; parameters: Record<string, unknown>; base: { path: string } };

const schemas = {
  "work.mac.settlements": WorkSettlementsReportSchema,
  "work.mac.settlements.reply": WorkSettlementsReplySchema,
  "work.agent.settlements": WorkAgentSettlementsSchema,
} as const;

describe("work-route 1.1 settlements: consumer conformance", () => {
  for (const fixture of contract.fixtures.filter(entry => entry.message && entry.message in schemas)) {
    it(`${fixture.expect}: ${fixture.file}`, () => {
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema.safeParse(load(fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }

  it("mirrors every message the amendment adds, and the constants", () => {
    const added = new Set(contract.fixtures.filter(entry => entry.message?.includes("settlements")).map(entry => entry.message as string));
    for (const name of added) expect(name in schemas, `${name} has a mirror`).toBe(true);
    expect(contract.parameters).toMatchObject({
      settlement_reports_max: WORK_SETTLEMENT_REPORTS_MAX,
      settlement_retention_days: WORK_SETTLEMENT_RETENTION_DAYS,
    });
    expect(contract.base.path).toBe("spec/work-route/v1");
  });

  it("refuses a report admitted above the Mac's current epoch (a relation the pack's schema cannot state)", () => {
    const body = load("fixtures/settlements-agent.accept.json");
    expect(WorkSettlementsReportSchema.safeParse(body).success).toBe(true);
    body.reports[0].routeEpochAtAdmit = body.routeEpoch + 1;
    expect(WorkSettlementsReportSchema.safeParse(body).success).toBe(false);
  });
});
