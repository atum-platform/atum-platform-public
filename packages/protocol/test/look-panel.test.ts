import { readFileSync } from "node:fs";
import { it, expect } from "vitest";
import { LookPackSubmissionSchema, LookPackPublishedSchema, decodeLookPack, lookPackDigest } from "../src/look-pack.js";
const read = (path: string) => JSON.parse(readFileSync(new URL(`../../../spec/${path}`, import.meta.url), "utf8"));
it("keeps independent panel art beside unchanged chat composer tokens", () => {
 const old = read("look-pack/v1/fixtures/moon.submission.json");
 const current = LookPackSubmissionSchema.parse(read("look-pack/v1.1/fixtures/moon-panel.submission.json"));
 expect(current.chat).toEqual(old.chat);
 expect(current.panel?.background?.light.base).toBe("#0E1D60");
 expect(current.panel?.background?.light.layers[0]?.opacity).toBe(.30);
});
it("preserves old digests and covers panel in new digests", () => {
 const old = read("look-pack/v1/fixtures/moon.published.json");
 expect(LookPackPublishedSchema.parse(old).digest).toBe(old.digest);
 const panel = { background: { light: { tone: "dark", base: "#0E1D60", layers: [] }, dark: null }, derived: {} };
 const current = { ...old, panel }; current.digest = lookPackDigest(current);
 expect(current.digest).not.toBe(old.digest);
 expect(decodeLookPack(LookPackPublishedSchema.parse(current))?.panel).toEqual(panel);
});
