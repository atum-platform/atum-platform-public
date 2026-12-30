import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_HOME_DAILY_CAP_PROFILE,
  OutboxBodySchema,
  STATUS_CODES,
  StatusCodeSchema,
} from "../src/agent-home.js";

type Fixture = { file: string; message?: string; expect: "accept" | "reject" };
const root = new URL("../../../spec/agent-home/v1.7/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  contract_id: string;
  version: string;
  base: { contract: string };
  amendments: { id: string; change: string }[];
  types: { status_code: { enum: string[] } };
  fixtures: Fixture[];
};
const fixtures = contract.fixtures.filter(f => f.message).map(f => ({
  ...f,
  value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) as unknown,
}));

describe("agent-home/1.7 daily-cap statuses", () => {
  it("is the additive profile on top of the 1.5 home line", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(AGENT_HOME_DAILY_CAP_PROFILE);
    expect(contract.base.contract).toBe("atum.agent-home/1.5");
  });

  it("adds exactly the two daily-cap codes to the closed status enum", () => {
    expect(contract.types.status_code.enum).toEqual(expect.arrayContaining(["daily_cap", "daily_cap_warning"]));
    for (const code of STATUS_CODES) expect(contract.types.status_code.enum).toContain(code);
    expect(StatusCodeSchema.parse("daily_cap")).toBe("daily_cap");
    expect(StatusCodeSchema.parse("daily_cap_warning")).toBe("daily_cap_warning");
    expect(StatusCodeSchema.safeParse("couldnt_confirm").success).toBe(true);
  });

  it("states the warning does not close and the refusal does, without a new shape", () => {
    const text = contract.amendments.map(amendment => amendment.change).join("\n");
    expect(text).toContain("does not close the message or the turn");
    expect(text).toContain("terminal for that message");
    expect(text).toContain("couldnt_confirm");
    expect(text).toContain("cap of 0");
  });

  it.each(fixtures.filter(f => f.file.includes("status-daily-cap")))(
    "$file is $expect for the status body",
    fixture => expect(OutboxBodySchema.safeParse(fixture.value).success).toBe(fixture.expect === "accept"),
  );

  it("accepts both new codes and still refuses an unknown code", () => {
    for (const code of ["daily_cap", "daily_cap_warning"]) {
      expect(OutboxBodySchema.safeParse({ v: 1, kind: "status", roomId: "!daily:atumplatform.com", statusCode: code }).success).toBe(true);
    }
    expect(OutboxBodySchema.safeParse({ v: 1, kind: "status", roomId: "!daily:atumplatform.com", statusCode: "daily_cap_typo" }).success).toBe(false);
  });
});
