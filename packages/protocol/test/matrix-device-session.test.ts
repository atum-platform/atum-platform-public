import { readFileSync } from "node:fs";
import { expect, test } from "vitest";
import { EndOwnDeviceSessionRequestSchema, EndOwnDeviceSessionResponseSchema } from "../src/index.js";
const pack = new URL("../../../spec/matrix-device-session/v1/", import.meta.url);
const read = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
for (const fixture of read("contract.json").fixtures) test(fixture.file, () => {
  const schema = fixture.message === "response" ? EndOwnDeviceSessionResponseSchema : EndOwnDeviceSessionRequestSchema;
  expect(schema.safeParse(read(fixture.file)).success).toBe(fixture.expect === "accept");
});
test("device IDs preserve case and reject control characters and oversized UTF-8", () => {
  expect(EndOwnDeviceSessionRequestSchema.parse({deviceId: "a A/雪"}).deviceId).toBe("a A/雪");
  for (const deviceId of ["a\n", "雪".repeat(86)])
    expect(EndOwnDeviceSessionRequestSchema.safeParse({deviceId}).success).toBe(false);
});
