import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";
import { describe, expect, it } from "vitest";

import {
  LOOK_PACK_PROFILE,
  LOOK_PACK_LIMITS,
  LOOK_PACK_DEPRECATED_CATALOG_V2_FIELDS,
  LOOK_ROOM_ACCOUNT_DATA_TYPE,
  LookPackGallerySchema,
  LookPackPublishedSchema,
  LookPackSubmissionSchema,
  LookRoomAccountDataSchema,
  decodeLookPack,
  resolveLookPanelAppearance,
  decodeLookRoomAccountData,
  deriveLookGround,
  lookContrastRatio,
  lookPackCanonicalJson,
  lookPackDigest,
  sanitizeLookPackSvg,
  validateLookPackSubmission,
} from "../src/look-pack.js";

const root = fileURLToPath(new URL("../../../spec/look-pack/v1/", import.meta.url));
const json = (name: string) => JSON.parse(readFileSync(`${root}fixtures/${name}`, "utf8"));
const bytes = (name: string) => readFileSync(`${root}assets/${name}`);
const reason = (name: string, options: Parameters<typeof validateLookPackSubmission>[1] = {}) => {
  const result = validateLookPackSubmission(json(name), options);
  expect(result.success).toBe(false);
  return result.success ? [] : result.problems.map(problem => problem.reason);
};

describe("atum.look-pack/1 producer contract", () => {
  it("preserves an own __proto__ property in canonical JSON", () => {
    expect(lookPackCanonicalJson(JSON.parse('{"__proto__":{"value":2}}')))
      .toBe('{"__proto__":{"value":2}}');
  });

  it("validates Moon's real pack and derives the specified legibility ramp", () => {
    const moon = json("moon.submission.json");
    const result = validateLookPackSubmission(moon, {
      assets: {
        "moon-gravity-well-atum.svg": { bytes: bytes("moon-gravity-well-atum.svg") },
      },
      groundWorst: { light: "#606A96" },
    });
    expect(result.success).toBe(true);
    if (!result.success) return;
    expect(result.report.light_ratio).toBe(5.25);
    expect(result.derived.light).toMatchObject({
      worst: "#606A96",
      ink: "#FFFFFFFF",
      ink_muted: "#FFFFFFE6",
      scrim: "#0E1D60",
    });
    expect(lookContrastRatio("#EFF0F4", "#606A96")).toBeCloseTo(4.61, 2);
  });

  it("keeps the Moon published fixture digest stable", () => {
    const moon = json("moon.published.json");
    expect(LookPackPublishedSchema.parse(moon).digest).toBe("0af489681150a7cc503fa8cd4e9e9413c573ae1ea0a04d0823f88e2dcb816d71");
    expect(lookPackDigest(moon)).toBe(moon.digest);
    expect(Buffer.byteLength(lookPackCanonicalJson(moon), "utf8")).toBeLessThanOrEqual(16 * 1024);
    expect(() => LookPackPublishedSchema.parse({ ...moon, digest: "0".repeat(64) })).toThrow();
  });

  it("keeps pack identity portable while every generated variant remains independently pinned", () => {
    const moon = json("moon.published.json");
    const platformVariant = structuredClone(moon);
    platformVariant.chat.background.light.layers[0].asset.variants[1].sha256 = "0".repeat(64);
    platformVariant.chat.background.light.layers[0].asset.variants[1].bytes += 17;
    platformVariant.start_card.band.layers[0].asset.variants[1].sha256 = "0".repeat(64);
    platformVariant.start_card.band.layers[0].asset.variants[1].bytes += 17;
    expect(lookPackDigest(platformVariant)).toBe(moon.digest);
    expect(LookPackPublishedSchema.parse(platformVariant).digest).toBe(moon.digest);

    const changedRecipe = structuredClone(moon);
    changedRecipe.chat.background.light.layers[0].asset.variants[1].width -= 1;
    changedRecipe.start_card.band.layers[0].asset.variants[1].width -= 1;
    expect(lookPackDigest(changedRecipe)).not.toBe(moon.digest);

    const changedSource = structuredClone(moon);
    changedSource.chat.background.light.layers[0].asset.sha256 = "1".repeat(64);
    changedSource.start_card.band.layers[0].asset.sha256 = "1".repeat(64);
    expect(lookPackDigest(changedSource)).not.toBe(moon.digest);
  });

  it("accepts an unknown app publisher without any slug-specific code", () => {
    const acme = json("acme.submission.json");
    expect(LookPackSubmissionSchema.parse(acme).name.en).toBe("Acme");
    const result = validateLookPackSubmission(acme, { groundWorst: { light: "#F1F5F4", dark: "#172421" } });
    expect(result.success).toBe(true);
  });

  it("uses the closed refusal vocabulary for every negative vector", () => {
    expect(reason("arbitrary-css.submission.json")).toContain("code_not_allowed");
    expect(reason("svg-script.submission.json", {
      assets: { "script.svg": { bytes: bytes("script.svg") } }, groundWorst: { light: "#101828" },
    })).toContain("svg_unsafe");
    expect(reason("svg-external-href.submission.json", {
      assets: { "external.svg": { bytes: bytes("external.svg") } }, groundWorst: { light: "#101828" },
    })).toContain("svg_unsafe");
    expect(reason("low-contrast.submission.json", { groundWorst: { light: "#777777" } })).toContain("contrast_ground");
    expect(reason("accent-dark-fail.submission.json")).toContain("contrast_accent");
    expect(reason("oversize.submission.json")).toContain("schema_invalid");
    expect(reason("unknown-region.submission.json")).toContain("schema_invalid");
    expect(reason("tone-mismatch.submission.json", { groundWorst: { light: "#FFFFFF" } })).toContain("tone_mismatch");
  });

  it("requires Skinexa's separate dark accent and accepts the specified fallback", () => {
    const invalid = json("accent-dark-fail.submission.json");
    expect(lookContrastRatio("#691AA5", "#17181C")).toBeCloseTo(1.94, 2);
    const valid = { ...invalid, accent: { light: "#691AA5", dark: "#8E51FF" } };
    expect(lookContrastRatio("#8E51FF", "#17181C")).toBeCloseTo(4.03, 2);
    expect(validateLookPackSubmission(valid).success).toBe(true);
  });

  it("classifies an unknown bundled font with font_unknown", () => {
    const moon = json("moon.submission.json");
    moon.chat.tokens.fonts.body = "remote-font";
    expect(reasonFromValue(moon)).toContain("font_unknown");
  });

  it("computes canonical SVG gzip size instead of trusting a caller-supplied value", () => {
    let state = 0x6d2b79f5;
    let entropy = "";
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    for (let index = 0; index < 120_000; index += 1) {
      state ^= state << 13; state ^= state >>> 17; state ^= state << 5;
      entropy += alphabet[state >>> 0 & 63];
    }
    const svg = new TextEncoder().encode(`<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><desc>${entropy}</desc></svg>`);
    expect(svg.byteLength).toBeLessThan(LOOK_PACK_LIMITS.vectorRawBytes);
    expect(gzipSync(svg).byteLength).toBeGreaterThan(LOOK_PACK_LIMITS.vectorGzipBytes);
    const moon = json("moon.submission.json");
    const untrusted = { bytes: svg, gzipBytes: 1 } as unknown as { bytes: Uint8Array };
    expect(reasonFromValidation(moon, {
      assets: { "moon-gravity-well-atum.svg": untrusted }, groundWorst: { light: "#606A96" },
    })).toContain("svg_unsafe");
  });

  it("refuses animated raster input even when its signature and dimensions are otherwise bounded", () => {
    const moon = json("moon.submission.json");
    const png = Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    expect(reasonFromValidation(moon, {
      assets: { "moon-gravity-well-atum.svg": { bytes: png, width: 16, height: 16, animated: true } },
      groundWorst: { light: "#606A96" },
    })).toContain("raster_invalid");
  });
});

function reasonFromValue(value: unknown) {
  const result = validateLookPackSubmission(value);
  expect(result.success).toBe(false);
  return result.success ? [] : result.problems.map(problem => problem.reason);
}

function reasonFromValidation(value: unknown, options: Parameters<typeof validateLookPackSubmission>[1]) {
  const result = validateLookPackSubmission(value, options);
  expect(result.success).toBe(false);
  return result.success ? [] : result.problems.map(problem => problem.reason);
}

describe("shared SVG allowlist", () => {
  it("preserves the already-canonical Moon asset and its pinned digest", () => {
    const source = bytes("moon-gravity-well-atum.svg");
    const result = sanitizeLookPackSvg(source);
    expect(result.success).toBe(true);
    if (!result.success) return;
    expect(Buffer.from(result.bytes)).toEqual(source);
    expect(result.sha256).toBe("7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc");
    expect(result).toMatchObject({ width: 600, height: 600 });
  });

  it("strips the original design metadata rather than refusing it", () => {
    const result = sanitizeLookPackSvg(bytes("moon-gravity-well-white.original.svg"));
    expect(result.success).toBe(true);
    if (!result.success) return;
    const text = Buffer.from(result.bytes).toString("utf8");
    expect(text).not.toMatch(/metadata|c2pa|rdf:/iu);
  });

  it("refuses script and external image elements", () => {
    expect(sanitizeLookPackSvg(bytes("script.svg"))).toMatchObject({ success: false });
    expect(sanitizeLookPackSvg(bytes("external.svg"))).toMatchObject({ success: false });
  });

  it.each(json("svg-unsafe-cases.json") as Array<{ name: string; svg: string }>)("refuses $name", ({ svg }) => {
    expect(sanitizeLookPackSvg(svg)).toMatchObject({ success: false });
  });

  it("accepts a local clip-path url reference", () => {
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"16\" height=\"16\"><defs><clipPath id=\"cut\"><rect width=\"8\" height=\"8\"/></clipPath></defs><rect width=\"16\" height=\"16\" clip-path=\"url(#cut)\"/></svg>";
    const result = sanitizeLookPackSvg(svg);
    expect(result.success).toBe(true);
    if (result.success) expect(new TextDecoder().decode(result.bytes)).toBe(svg);
  });
});

describe("look consumer degradation and room account data", () => {
  it("strips unknown fields while preserving otherwise valid tokens", () => {
    const future = structuredClone(json("moon.published.json"));
    future.future_root = true;
    future.regions.side_panel = { future: true };
    future.chat.tokens.future_token = "ignored";
    future.accent.future_token = true;
    future.chat.background.light.layers[0].asset.future_token = true;
    future.chat.background.light.layers[0].asset.variants[0].future_token = true;
    future.derived.light.future_token = true;
    const decoded = decodeLookPack(future);
    expect(decoded).not.toBeNull();
    expect(decoded?.regions).toEqual({});
    expect(decoded?.chat?.tokens).toEqual(json("moon.published.json").chat.tokens);
    expect(decoded?.chat?.background?.light.base).toBe("#0E1D60");
    expect(decoded?.chat?.background?.light.layers).toHaveLength(1);
  });

  it("falls an invalid layer back to the whole appearance's plain base", () => {
    const future = structuredClone(json("moon.published.json"));
    future.chat.background.light.layers[0].fit = "future-fit";
    expect(decodeLookPack(future)?.chat?.background?.light).toEqual({ tone: "dark", base: "#0E1D60", layers: [] });
  });

  it("drops an invalid profile and accepts a bounded gallery", () => {
    const moon = json("moon.published.json");
    expect(decodeLookPack({ ...moon, profile: "atum.look-pack/2" })).toBeNull();
    expect(LookPackGallerySchema.parse({ profile: "atum.look-gallery/1", items: [moon] }).items).toHaveLength(1);
  });

  it("freezes the personal Matrix room account-data record", () => {
    const packId = "18f735cb-b7d1-4d55-9a27-350522573426";
    for (const value of [
      { v: 1, background: { kind: "default" } },
      { v: 1, background: { kind: "pack", pack_id: packId } },
      { v: 1, background: { kind: "none" } },
    ]) expect(LookRoomAccountDataSchema.safeParse(value).success).toBe(true);
    expect(LOOK_ROOM_ACCOUNT_DATA_TYPE).toBe("io.atum.chat.look");
    expect(decodeLookRoomAccountData({ v: 2, background: { kind: "pack", pack_id: packId } }))
      .toEqual({ v: 1, background: { kind: "default" } });
  });

  it("derives light-tone ink against the darkest sampled pixel", () => {
    expect(deriveLookGround("light", "#F4F5F7", "#D9DCE2")).toMatchObject({ ink: "#151515FF", scrim: "#F4F5F7" });
  });

  it("exports the frozen profile", () => expect(LOOK_PACK_PROFILE).toBe("atum.look-pack/1"));
  it("marks catalog v2's app-named background literal deprecated", () => {
    expect(LOOK_PACK_DEPRECATED_CATALOG_V2_FIELDS).toEqual(["presentation.background_pattern"]);
  });
});

describe("look-pack v1.2 producer fixtures", () => {
  const chromeFixture = (name: string) => JSON.parse(readFileSync(new URL(`../../../spec/look-pack/v1.2/fixtures/${name}.submission.json`, import.meta.url), "utf8"));
  it("accepts the chrome and opaque page base amendment", () => {
    expect(LookPackSubmissionSchema.safeParse(chromeFixture("moon-panel-chrome")).success).toBe(true);
  });
  for (const name of ["two-layers", "bad-page-base", "bad-opacity", "unknown-chrome-field"]) {
    it(`refuses ${name}`, () => expect(LookPackSubmissionSchema.safeParse(chromeFixture(name)).success).toBe(false));
  }
  it("refuses contradictory chrome tone through the existing ground validator", () => {
    const fixture = chromeFixture("tone-mismatch");
    fixture.panel.chrome.dark.layers = [];
    const result = validateLookPackSubmission(fixture);
    expect(result.success).toBe(false);
    if (!result.success) expect(result.problems).toEqual(expect.arrayContaining([expect.objectContaining({ reason: "tone_mismatch", path: "panel.chrome.light" })]));
  });
});

describe("v1.3 integrated app controls", () => {
  const fixture = (name: string) => JSON.parse(readFileSync(`${root}../v1.3/fixtures/${name}.json`, "utf8"));
  const look = fixture("no-art.published");
  it("binds the preference to the app pack digest and leaves legacy fields absent", () => {
    for (const name of ["no-art", "page-base", "legacy"]) {
      const published = fixture(name + ".published");
      expect(LookPackPublishedSchema.parse(published)).toStrictEqual(published);
      expect(decodeLookPack(published)).toStrictEqual(published);
    }
    expect(LookPackPublishedSchema.safeParse({ ...look, panel_appearance: { default: "light" } }).success).toBe(false);
    const gallery = { ...look, publisher: { kind: "atum" } };
    expect(LookPackPublishedSchema.safeParse({ ...gallery, digest: lookPackDigest(gallery) }).success).toBe(false);
    expect(decodeLookPack(gallery)).not.toHaveProperty("panel_appearance");
  });
  it("rejects empty, malformed, oversized or unknown producer preferences", () => {
    const submission = fixture("no-art.submission");
    const many = Object.fromEntries(Array.from({ length: 129 }, (_, i) => ["r" + i, "dark"]));
    for (const panel_appearance of [null, {}, { default: "auto" }, { default: "light", ink: "red" },
      { routes: {} }, { routes: { "/home": "dark" } }, { routes: { home: "Light" } }, { routes: many }]) {
      expect(LookPackSubmissionSchema.safeParse({ ...submission, panel_appearance }).success).toBe(false);
    }
    expect(decodeLookPack({ ...look, panel_appearance: { default: "dark", routes: many } })?.panel_appearance)
      .toStrictEqual({ default: "dark" });
  });
  it("matches the shared navigation and fallback vectors", () => {
    for (const step of fixture("navigation")) {
      const pack = step.pack && decodeLookPack(fixture(step.pack + ".published"));
      expect(resolveLookPanelAppearance(pack?.panel_appearance, step.route, step.outer), step.event).toBe(step.expected);
    }
    for (const step of fixture("fallback")) {
      const pack = decodeLookPack({ ...look, panel_appearance: step.preference });
      expect(pack).not.toBeNull();
      expect(resolveLookPanelAppearance(pack?.panel_appearance, step.route, step.outer)).toBe(step.expected);
    }
  });
});
