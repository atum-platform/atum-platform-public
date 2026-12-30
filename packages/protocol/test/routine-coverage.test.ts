import { describe, it, expect } from "vitest";
import { readFileSync } from "node:fs";
import { RoutineCoverageSchema, RoutineSeedKeySchema, RoutineSupersededOutcomeSchema } from "../src/routine-coverage.js";
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`../../../spec/weekly-roundup/v1/fixtures/${name}.json`, import.meta.url), "utf8"));
describe("weekly roundup R0", () => {
  it("carries the frozen seed, coverage and superseded fixtures", () => {
    expect(RoutineSeedKeySchema.parse(fixture("seed"))).toBe("weekly_roundup");
    expect(RoutineCoverageSchema.parse(fixture("coverage"))).toEqual(fixture("coverage"));
    expect(RoutineSupersededOutcomeSchema.parse(fixture("superseded"))).toEqual(fixture("superseded"));
  });
  it("rejects reversed/overlong windows and client-added source watermarks", () => {
    const c=fixture("coverage");
    expect(RoutineCoverageSchema.safeParse({...c,sinceMs:c.throughMs}).success).toBe(false);
    expect(RoutineCoverageSchema.safeParse({...c,sinceMs:c.throughMs-29*86400000}).success).toBe(false);
    expect(RoutineCoverageSchema.safeParse({...c,sourceOutcomes:{mail:"ok"}}).success).toBe(false);
  });
});
