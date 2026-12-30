import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { HelloSchema } from "../src/device-service.js";

// device-service 1.8 (spec/device-service/v1.8): the optional `power.keepAwake` of the Mac's Hello.
const root = new URL("../../../spec/device-service/v1.8/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8"));
const contract = load("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const hello = load("fixtures/hello.frame.json").body;

describe("device-service/1.8 hello power", () => {
  it("a 1.7 hello without power still parses, and keepAwake is exactly a boolean", () => {
    expect(HelloSchema.safeParse(hello).success).toBe(true);
    expect(HelloSchema.safeParse({ ...hello, power: { keepAwake: true } }).success).toBe(true);
    expect(HelloSchema.safeParse({ ...hello, power: { keepAwake: false } }).success).toBe(true);
    for (const power of [{}, { keepAwake: "yes" }, { keepAwake: 1 }, { keepAwake: true, onBattery: false }, null]) {
      expect(HelloSchema.safeParse({ ...hello, power }).success, JSON.stringify(power)).toBe(false);
    }
  });
  for (const fixture of contract.fixtures.filter(f => f.file.includes("hello-power"))) {
    it(`pack fixture ${fixture.file} agrees with the executable reader`, () => {
      expect(HelloSchema.safeParse(load(fixture.file).body).success).toBe(fixture.expect === "accept");
    });
  }
});
