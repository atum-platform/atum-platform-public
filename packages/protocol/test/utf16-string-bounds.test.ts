import { describe, expect, it } from "vitest";
import { z } from "zod";
import { DeviceResourceRefSchema } from "../src/index.js";
import { utf16Length, utf16Max, utf16Min } from "../src/utf16-string-bounds.js";

describe("protocol string limits", () => {
  it("limits device resource titles to 500 UTF-16 code units after trimming", () => {
    const title = DeviceResourceRefSchema.shape.title;
    expect(title.parse(` ${"😀".repeat(250)} `)).toBe("😀".repeat(250));
    expect(title.safeParse("😀".repeat(251))).toMatchObject({
      success: false,
      error: { issues: [{ code: "too_big", maximum: 500 }] },
    });
    expect(title.maxLength).toBe(500);
  });

  it("applies minimum, maximum and exact lengths while retaining native metadata", () => {
    const range = z.string().check(utf16Min(2), utf16Max(3));
    const exact = z.string().check(utf16Length(2));
    // Expected outcomes from native string bounds on Zod 4.1.12.
    for (const [value, acceptsRange, acceptsExact] of [
      ["", false, false],
      ["a", false, false],
      ["ab", true, true],
      ["abc", true, false],
      ["abcd", false, false],
      ["😀", true, true],
      ["😀a", true, false],
      ["😀😀", false, false],
    ] as const) {
      expect(range.safeParse(value).success, value).toBe(acceptsRange);
      expect(exact.safeParse(value).success, value).toBe(acceptsExact);
    }
    expect(z.toJSONSchema(range)).toMatchObject({ minLength: 2, maxLength: 3 });
    expect(z.toJSONSchema(exact)).toMatchObject({ minLength: 2, maxLength: 2 });
  });
});
