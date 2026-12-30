import { expect, it } from "vitest";
import { z } from "zod";
import { AttachmentSchema, CapabilityNameSchema, TurnRequestSchema, canonicalJson } from "../src/index.js";

it("retains the capability limits in Zod getters and generated JSON Schema", () => {
  expect(CapabilityNameSchema.minLength).toBe(3);
  expect(CapabilityNameSchema.maxLength).toBe(100);
  expect(z.toJSONSchema(CapabilityNameSchema)).toMatchObject({ minLength: 3, maxLength: 100 });
});

it("counts supplementary characters towards both locale bounds", () => {
  const locale = TurnRequestSchema.shape.user.shape.locale;
  expect(locale.safeParse("a").success).toBe(false);
  expect(locale.safeParse("😀").success).toBe(true);
  expect(locale.safeParse("😀".repeat(17) + "a").success).toBe(true);
  expect(locale.safeParse("😀".repeat(18)).success).toBe(false);
});

it("preserves an own __proto__ property when encoding canonical JSON", () => {
  const value: unknown = JSON.parse('{"outer":{"key":1,"__proto__":{"value":2}}}');
  expect(canonicalJson(value)).toBe('{"outer":{"__proto__":{"value":2},"key":1}}');
  expect(canonicalJson(value)).not.toBe(canonicalJson({ outer: { key: 1 } }));
});

it("applies the URL bound before the URL validator removes interior tabs", () => {
  const prefix = "https://example.test/";
  const url = AttachmentSchema.shape.url;
  const boundary = prefix + "\t".repeat(4_096 - prefix.length - 1) + "a";
  expect(url.safeParse(` ${boundary} `).success).toBe(true);
  expect(url.safeParse(boundary + "b").success).toBe(false);
});
