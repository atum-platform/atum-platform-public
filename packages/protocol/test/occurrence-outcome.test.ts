import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  OCCURRENCE_OUTCOME_PROFILE,
  OccurrenceOutcomeReceiptSchema,
  decodeOccurrenceOutcome,
} from "../src/occurrence-outcome.js";

const root = new URL("../../../spec/occurrence-outcome/v1/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  contract_id: string;
  version: number;
  fixtures: Array<{ file: string; expect: "accept" | "reject" }>;
};

describe("occurrence outcome v1", () => {
  it("accepts every positive fixture and rejects the closed-code escape", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(OCCURRENCE_OUTCOME_PROFILE);
    for (const fixture of contract.fixtures) {
      const value = JSON.parse(readFileSync(new URL(fixture.file, root), "utf8"));
      expect(OccurrenceOutcomeReceiptSchema.safeParse(value).success, fixture.file)
        .toBe(fixture.expect === "accept");
    }
  });

  it("decodes new receipts first and projects old terminal rows without rewriting them", () => {
    const typed = JSON.parse(readFileSync(new URL("fixtures/native-script-failed.json", root), "utf8"));
    expect(decodeOccurrenceOutcome(typed, { outcome: "answered" })).toEqual(typed);
    expect(decodeOccurrenceOutcome(undefined, { outcome: "answered", deliveryDisposition: "silent" }))
      .toMatchObject({ code: "completed", disposition: "silent", native: null });
    expect(decodeOccurrenceOutcome(undefined, { outcome: "failed" }))
      .toMatchObject({ code: "legacy_unclassified", disposition: "failed" });
    expect(decodeOccurrenceOutcome(undefined, { state: "claimed" })).toBeNull();
  });
});
