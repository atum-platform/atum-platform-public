import { describe, expect, it } from "vitest";
import {
  ASSISTANT_NAME_ERROR_CODES,
  ASSISTANT_NAME_RULES,
  AssistantNameErrorResponseSchema,
  isAssistantNameErrorCode,
} from "../src/index.js";

describe("assistant name contract", () => {
  it("answers a refused name with exactly one known code", () => {
    for (const code of ASSISTANT_NAME_ERROR_CODES) {
      expect(AssistantNameErrorResponseSchema.parse({ error: code })).toEqual({ error: code });
      expect(isAssistantNameErrorCode(code)).toBe(true);
    }
    expect(new Set(ASSISTANT_NAME_ERROR_CODES).size).toBe(ASSISTANT_NAME_ERROR_CODES.length);
    expect(AssistantNameErrorResponseSchema.safeParse({ error: "assistant_name_locked" }).success).toBe(false);
    expect(AssistantNameErrorResponseSchema.safeParse({ error: "assistant_name_taken", detail: "x" }).success).toBe(false);
    expect(isAssistantNameErrorCode("matrix_400")).toBe(false);
  });

  it("keeps the rule set's own relations", () => {
    const { reserved, skeleton, allowed } = ASSISTANT_NAME_RULES;
    // One exact key per reserved name; every look-alike-checked name is also reserved exactly.
    expect(reserved.exactKeys).toHaveLength(reserved.exactNames.length);
    expect(reserved.foldSkeletons).toHaveLength(reserved.foldNames.length);
    for (const name of reserved.foldNames) expect(reserved.exactNames).toContain(name);
    expect(reserved.exactNames).toContain(reserved.prefix);
    // The fold merges are the sound merges followed by the look merges.
    expect(skeleton.foldMerges).toEqual([...skeleton.soundMerges, ...skeleton.lookMerges]);
    // Ranges are well-formed code points.
    for (const ranges of [allowed.latin, allowed.han, allowed.kana, allowed.hangul, allowed.digits, allowed.serverEmojiPictographs]) {
      expect(ranges.length).toBeGreaterThan(0);
      for (const range of ranges) expect(range).toMatch(/^U\+[0-9A-F]{4,6}(\.\.U\+[0-9A-F]{4,6})?$/);
    }
    expect(Object.isFrozen(ASSISTANT_NAME_RULES.reserved.exactNames)).toBe(true);
    // Every word name is reserved by its own key; a pair is two joinable skeletons joined, or a
    // joinable skeleton and a role word's skeleton joined either way.
    expect(reserved.wordKeys).toHaveLength(reserved.wordNames.length);
    // v5: Moon, Ben, Andy and Taylor are people's names too; the look-alike-checked names split
    // into people's names and the rest (Atum's brand words), and Ben is no longer a word name.
    const people: readonly string[] = reserved.personNames;
    expect(reserved.wordNames).not.toContain("ben");
    expect(people).toContain("ben");
    for (const name of people) expect(reserved.exactNames).toContain(name);
    expect(new Set([...reserved.personSkeletons, ...reserved.brandSkeletons])).toEqual(new Set(reserved.foldSkeletons));
    for (const skeleton of reserved.personSkeletons) expect(reserved.brandSkeletons).not.toContain(skeleton);
    expect(reserved.brandSkeletons).toContain(reserved.prefix);
    // A role affix is a role word, or a reserved name that is not a person's.
    expect(reserved.roleAffixSkeletons).toHaveLength(reserved.roleAffixes.length);
    const roleWords: readonly string[] = reserved.roleWords;
    const exactNames: readonly string[] = reserved.exactNames;
    for (const affix of reserved.roleAffixes) {
      expect(roleWords.includes(affix) || (exactNames.includes(affix) && !people.includes(affix))).toBe(true);
    }
    const joinable: readonly string[] = reserved.joinable;
    const roles: readonly string[] = reserved.roleSkeletons;
    expect(roles).toHaveLength(reserved.roleWords.length);
    for (const skeleton of [...reserved.foldSkeletons, reserved.prefix]) expect(joinable).toContain(skeleton);
    const splits = (pair: string, firsts: readonly string[], seconds: readonly string[]) =>
      firsts.some((first) => pair.startsWith(first) && seconds.includes(pair.slice(first.length)));
    for (const pair of reserved.pairs) {
      expect(splits(pair, joinable, joinable) || splits(pair, joinable, roles) || splits(pair, roles, joinable)).toBe(true);
    }
    for (const ranges of [reserved.letterCase.upper, reserved.letterCase.lower]) {
      expect(ranges.length).toBeGreaterThan(0);
      for (const range of ranges) expect(range).toMatch(/^U\+[0-9A-F]{4,6}(\.\.U\+[0-9A-F]{4,6})?$/);
    }
  });

  it("publishes the primary-only Atum Bot exception as rule set v6", () => {
    expect(ASSISTANT_NAME_RULES.version).toBe(6);
    expect(ASSISTANT_NAME_RULES.reserved.primary).toContain('"atum bot"');
    expect(ASSISTANT_NAME_RULES.reserved.primary).toContain('"atumbot"');
    // Atum Bot is an allowed primary key, not a new globally available brand name.
    expect(ASSISTANT_NAME_RULES.reserved.exactNames).not.toContain("atum bot");
    expect(ASSISTANT_NAME_RULES.reserved.prefix).toBe("atum");
  });

  it("accepts only recommended flags: two letters each, no duplicates", () => {
    const { flags, tagFlags } = ASSISTANT_NAME_RULES.allowed;
    expect(flags.length).toBeGreaterThan(0);
    for (const flag of flags) expect(flag).toMatch(/^[a-z]{2}$/);
    expect(new Set(flags).size).toBe(flags.length);
    expect(flags).toContain("vn");
    expect(flags).not.toContain("tu");
    expect(flags).not.toContain("aa");
    expect(tagFlags.length).toBeGreaterThan(0);
  });
});
