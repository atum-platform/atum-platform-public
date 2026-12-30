import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AUDIENCE_SOURCE_JSON_BYTES, AudienceSourceBodySchema, AudienceEditSchema, AudienceCardDisplaySchema, AudienceCompiledScopeSchema, AudienceHostReceiptSchema,
  canonicalAudienceDigestInput,
} from "../src/audience-turn.js";

const vectors = JSON.parse(readFileSync(new URL("../conformance/audience-turn-v1.json", import.meta.url), "utf8"));

describe("atum.audience-turn/1", () => {
  it("binds the exact displayed multilingual operations and the selected subset to the canonical digest", () => {
    const card = AudienceCardDisplaySchema.parse(vectors.display);
    const digest = (input: typeof card) => createHash("sha256").update(canonicalAudienceDigestInput(input)).digest("hex");
    expect(digest(card)).toBe(vectors.digest);
    expect(digest({ ...card, selected: [0] })).not.toBe(vectors.digest);
    expect(digest({ ...card, binding: { ...card.binding, owner: card.binding.agent } })).not.toBe(vectors.digest);
  });

  it("uses the shared NFC digest for decomposed Vietnamese and normalizes editor input", () => {
    const { display, digest } = vectors.nfdProposal;
    expect(display.operations[1].value).toBe("Ca\u0300 phe\u0302");
    expect(createHash("sha256").update(canonicalAudienceDigestInput(display)).digest("hex")).toBe(digest);
    const edit = AudienceEditSchema.parse({ base: 0, operations: display.operations });
    expect(edit.operations[1]).toMatchObject({ value: "Cà phê" });
  });

  it.each(["ệ", "🏠"])("bounds encoded Matrix evidence and multilingual receipts for %s", (character) => {
    const maxChars = Math.floor((AUDIENCE_SOURCE_JSON_BYTES - 2) / new TextEncoder().encode(character).length);
    expect(AudienceSourceBodySchema.safeParse(character.repeat(maxChars)).success).toBe(true);
    expect(AudienceSourceBodySchema.safeParse(character.repeat(maxChars + 1)).success).toBe(false);
    expect(AudienceSourceBodySchema.parse("Ca\u0300 phe\u0302")).toBe("Ca\u0300 phe\u0302");
    const large = { ...vectors.receipt, answer: "🏠".repeat(1980), intents: [] };
    expect(AudienceHostReceiptSchema.safeParse(large).success).toBe(true);
    expect(AudienceHostReceiptSchema.safeParse({ ...large, intents: [
      { kind: "relay", question: character.repeat(100) },
    ] }).success).toBe(false);
  });

  it("keeps raw share values and client-supplied rank outside the worker's scope", () => {
    expect(AudienceCompiledScopeSchema.safeParse(vectors.scope).success).toBe(true);
    expect(AudienceCompiledScopeSchema.safeParse({ ...vectors.scope, rank: 1 }).success).toBe(false);
    expect(AudienceCompiledScopeSchema.safeParse({ ...vectors.scope,
      shares: [{ ref: "s1", title: "Address", value: "private" }] }).success).toBe(false);
  });

  for (const vector of vectors.decisions) {
    it(vector.name, () => {
      expect(AudienceHostReceiptSchema.safeParse({ ...vectors.receipt, ...vector.patch }).success).toBe(vector.allowed);
    });
  }

  it("counts multilingual intent bytes and rejects invalid scalars", () => {
    expect(AudienceHostReceiptSchema.safeParse({ ...vectors.receipt, intents: [
      { kind: "message", text: "🍊".repeat(500) }, { kind: "relay", question: "cà phê" },
    ] }).success).toBe(false);
    expect(AudienceHostReceiptSchema.safeParse({ ...vectors.receipt, answer: "\uD800" }).success).toBe(false);
  });
});
