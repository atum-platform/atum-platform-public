import { readFileSync } from "node:fs";
import path from "node:path";
import { describe, expect, test } from "vitest";
import { ManagedModelPolicySchema, ManagedMediaPolicySchema } from "@atum/protocol";

const media = JSON.parse(readFileSync(path.resolve(process.cwd(), "../../services/gateway/managed-media-policy.json"), "utf8"));
const policy = {
  profile: "atum.managed-model-policy/1", policyVersion: media.policyVersion,
  defaultModel: "image", mediaModels: media.mediaModels,
  models: media.models.map((row: Record<string, unknown>) => ({
    ...row, displayName: row.alias, providerCanonical: row.providerModel,
    providerContextBudget: 10000, providerOutputLimit: 1000, contextBudget: 8000,
    outputBudget: 1000, efforts: ["medium"], defaultEffort: "medium",
    inputUsdPerMtok: "0.5", outputUsdPerMtok: "3", maxTurnMicroProtons: 1,
    supportsTools: true,
  })),
};

describe("managed media policy metadata", () => {
  test("host policy JSON and SQL carry the same reviewed capabilities", () => {
    expect(ManagedMediaPolicySchema.parse(media)).toEqual(media);
    const sql = readFileSync(path.resolve(process.cwd(), "../../supabase/migrations/0509_s2_protected_media_fallback.sql"), "utf8");
    const serialized = sql.match(/select '(.*)'::jsonb;/)![1]!;
    expect(JSON.parse(serialized)).toEqual(media);
    expect(ManagedMediaPolicySchema.safeParse({ ...media, models: [] }).success).toBe(false);
  });
  test("accepts the pre-protected policy and rejects caller routing", () => {
    const { protectedRouting: _routing, ...legacy } = media;
    expect(ManagedMediaPolicySchema.parse(legacy)).toEqual(legacy);
    for (const protectedRouting of [
      { image: ["caller/provider"], gemini: ["google-vertex/global"] },
      { image: ["google-vertex/global"], gemini: [] },
      { image: ["google-vertex/global"], gemini: ["google-vertex/global"], extra: [] },
    ]) expect(ManagedMediaPolicySchema.safeParse({ ...media, protectedRouting }).success).toBe(false);
  });
  test("retains mappings and output capabilities through Shell's policy parser", () => {
    const parsed = ManagedModelPolicySchema.parse(policy);
    expect(parsed.mediaModels).toEqual({ image: "image", video: "gemini", video_generate: "video-gen" });
    expect(parsed.models[0]!.outputModalities).toEqual(["text", "image"]);
    expect(parsed.models[1]!.providerModel).toBe("google/gemini-3.8-flash");
  });
  test.each([
    { image: "caller/model", video: "gemini" },
    { image: "missing", video: "gemini" },
    { image: "gemini", video: "gemini" },
    { image: "image", video: "image" },
    { image: "image", video: "gemini", video_generate: "gemini" },
  ])("refuses incomplete or incompatible media mappings %j", (mediaModels) => {
    expect(ManagedModelPolicySchema.safeParse({ ...policy, mediaModels }).success).toBe(false);
  });
  test("does not advertise an unenforced dispatch ceiling", () => {
    const models = policy.models.map((row: Record<string, unknown>) => ({ ...row, dispatchCeilingMicroProtons: 1 }));
    expect(ManagedModelPolicySchema.safeParse({ ...policy, models }).success).toBe(false);
  });
  test("preserves policies written before media metadata", () => {
    const { mediaModels: _mapping, ...legacy } = policy;
    expect(ManagedModelPolicySchema.safeParse(legacy).success).toBe(true);
  });
});
