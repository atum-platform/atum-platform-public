import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import sharp from "sharp";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { decodeLookPack, lookPackCanonicalJson, lookPackDigest } from "@atum/protocol";
import { buildLookPackPublished } from "./pipeline";
import { importLookPack } from "./repository";

const spec = `${resolve(process.cwd(), "../../spec/look-pack/v1")}/`;
const json = (name: string) => JSON.parse(readFileSync(`${spec}fixtures/${name}`, "utf8"));

describe("Look Pack asset pipeline", () => {
  it("sanitises and variants Moon's real SVG, then computes platform legibility", async () => {
    const result = await buildLookPackPublished(json("moon.submission.json"), {
      packId: "18f735cb-b7d1-4d55-9a27-350522573426",
      version: 1,
      publisher: { kind: "app", app_id: "00000000-0000-4000-8000-000000000002" },
      assets: { "moon-gravity-well-atum.svg": { bytes: readFileSync(`${spec}assets/moon-gravity-well-atum.svg`) } },
    });
    if (!result.success) throw new Error(JSON.stringify(result.problems));
    expect(result.canonicalAssetDigests).toEqual(["7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc"]);
    expect(result.blobs).toHaveLength(4);
    expect(result.published.chat?.background?.light.layers[0]?.asset.variants.map(variant =>
      [variant.mime, variant.width, variant.height, variant.use])).toEqual([
      ["image/svg+xml", 600, 600, "full"],
      ["image/webp", 1440, 1440, "full"],
      ["image/webp", 2880, 2880, "full"],
      ["image/webp", 240, 160, "thumb"],
    ]);
    expect(result.published.derived.light?.worst).toBe("#606A96");
    expect(result.contrast.light_ratio).toBe(5.25);
    expect(result.published.digest).toBe(json("moon.published.json").digest);
  }, 180_000);

  it("re-encodes raster input to a metadata-free PNG master and WebP variants", async () => {
    const raster = await sharp({ create: { width: 64, height: 32, channels: 3, background: "#102030" } })
      .withMetadata({ orientation: 6, density: 144 }).jpeg().toBuffer();
    const submission = {
      profile: "atum.look-pack/1",
      name: { en: "Raster" },
      accent: null,
      chat: { background: { light: { tone: "dark", base: "#102030", layers: [{ asset: { file: "raster.jpg" },
        fit: "contain", tile_px: null, position: "center", opacity: 0.1 }] }, dark: null }, tokens: null },
      start_card: null,
      regions: {},
    };
    const result = await buildLookPackPublished(submission, {
      packId: "5901788f-d013-4ddc-8f04-00be3fe2237e", version: 1, publisher: { kind: "atum" },
      assets: { "raster.jpg": { bytes: raster } },
    });
    expect(result.success).toBe(true);
    if (!result.success) return;
    const master = result.blobs.find(blob => blob.mime === "image/png");
    expect(master).toBeDefined();
    const metadata = await sharp(master!.bytes).metadata();
    expect(metadata.format).toBe("png");
    expect(metadata.exif).toBeUndefined();
    expect(metadata.icc).toBeUndefined();
    expect(metadata.xmp).toBeUndefined();
    expect(metadata.orientation).toBeUndefined();
  }, 30_000);

  it("refuses an appearance whose selected 2x publication assets exceed 1 MiB", async () => {
    const side = 384;
    let state = 0x12345678;
    const pixels = Buffer.alloc(side * side * 3);
    for (let index = 0; index < pixels.length; index += 1) {
      state ^= state << 13; state ^= state >>> 17; state ^= state << 5;
      pixels[index] = state & 0xff;
    }
    const jpeg = await sharp(pixels, { raw: { width: side, height: side, channels: 3 } })
      .jpeg({ quality: 35 }).toBuffer();
    const submission = {
      profile: "atum.look-pack/1",
      name: { en: "Bounded" },
      accent: null,
      chat: { background: { light: { tone: "dark", base: "#102030", layers: [{ asset: { file: "noise.jpg" },
        fit: "contain", tile_px: null, position: "center", opacity: 0.1 }] }, dark: null }, tokens: null },
      start_card: null,
      regions: {},
    };
    const result = await buildLookPackPublished(submission, {
      packId: "5901788f-d013-4ddc-8f04-00be3fe2237e", version: 1, publisher: { kind: "atum" },
      assets: { "noise.jpg": { bytes: jpeg } },
    });
    expect(result).toEqual({ success: false, problems: [{ reason: "asset_type", path: "chat.background.light",
      detail: "appearance exceeds the 1 MiB 2x publication limit" }] });
  }, 30_000);

  it("refuses an animated raster before generating publication variants", async () => {
    const width = 16; const pageHeight = 16; const height = pageHeight * 2; const channels = 4;
    const frames = Buffer.alloc(width * height * channels);
    for (let y = 0; y < height; y += 1) {
      for (let x = 0; x < width; x += 1) {
        const offset = (y * width + x) * channels;
        frames[offset] = y < pageHeight ? 255 : 0;
        frames[offset + 2] = y < pageHeight ? 0 : 255;
        frames[offset + 3] = 255;
      }
    }
    const animated = await sharp(frames, { raw: { width, height, pageHeight, channels } })
      .webp({ loop: 0, delay: [100, 100] }).toBuffer();
    const submission = {
      profile: "atum.look-pack/1",
      name: { en: "Animated" },
      accent: null,
      chat: { background: { light: { tone: "dark", base: "#102030", layers: [{ asset: { file: "animated.webp" },
        fit: "contain", tile_px: null, position: "center", opacity: 0.1 }] }, dark: null }, tokens: null },
      start_card: null,
      regions: {},
    };
    const result = await buildLookPackPublished(submission, {
      packId: "5901788f-d013-4ddc-8f04-00be3fe2237e", version: 1, publisher: { kind: "atum" },
      assets: { "animated.webp": { bytes: animated } },
    });
    expect(result).toEqual({ success: false, problems: [{ reason: "raster_invalid", path: "assets",
      detail: "raster dimensions or animation are invalid" }] });
  }, 30_000);
});

it("publishes panel assets and contrast independently from chat", async () => {
  const bytes = await sharp({ create: { width: 8, height: 8, channels: 3, background: "#0E1D60" } }).webp().toBuffer();
  const result = await buildLookPackPublished({ profile: "atum.look-pack/1", name: { vi: "Panel", en: "Panel" },
    accent: null, chat: null, start_card: null, regions: {}, panel: { background: { light: {
      tone: "dark", base: "#0E1D60", layers: [{ asset: { file: "panel.webp" }, fit: "cover", tile_px: null, position: "center", opacity: .30 }],
    }, dark: null } } }, {
    packId: "18f735cb-b7d1-4d55-9a27-350522573426", version: 2, publisher: { kind: "atum" }, assets: { "panel.webp": { bytes } },
  });
  if (!result.success) throw new Error(JSON.stringify(result.problems));
  expect(result.published.chat).toBe(null);
  expect(result.published.derived).toEqual({});
  expect(result.published.panel?.derived.light?.ink).toBe("#FFFFFFFF");
  expect(result.published.panel?.background?.light.layers[0]?.asset.variants.length).toBeGreaterThan(1);
  expect(result.blobs.length).toBeGreaterThan(1);
});

it("publishes clamped chrome and its measured ramp without mutating the submission", async () => {
  const input = JSON.parse(readFileSync(resolve(process.cwd(), "../../spec/look-pack/v1.2/fixtures/moon-panel-chrome.submission.json"), "utf8"));
  input.panel.chrome.dark.layers[0].opacity = 0.9;
  const bytes = await sharp({ create: { width: 8, height: 8, channels: 3, background: "#0E1D60" } }).webp().toBuffer();
  const result = await buildLookPackPublished(input, { packId: "18f735cb-b7d1-4d55-9a27-350522573426", version: 3,
    publisher: { kind: "atum" }, assets: { "web-lattice-navy@1440.webp": { bytes } } });
  if (!result.success) throw new Error(JSON.stringify(result.problems));
  expect(result.published.panel?.chrome?.dark?.layers[0]?.opacity).toBe(0.35);
  expect(result.published.panel?.chrome_derived?.light?.ink).toBe("#151515FF");
  expect(result.published.panel?.chrome_derived?.dark?.ink).toBe("#FFFFFFFF");
  expect(result.published.panel?.page_base).toEqual(input.panel.page_base);
  expect(input.panel.chrome.dark.layers[0].opacity).toBe(0.9);
  expect(result.published.digest).toBe(lookPackDigest(result.published));
  const changed = structuredClone(result.published);
  changed.panel!.chrome!.dark!.layers[0]!.asset.variants[0]!.sha256 = "f".repeat(64);
  expect(lookPackDigest(changed)).toBe(result.published.digest);
  changed.panel!.page_base!.light = "#FFFFFF";
  expect(lookPackDigest(changed)).not.toBe(result.published.digest);
});
it("keeps legacy publication and digest identical when new fields are absent", async () => {
  const input = { profile: "atum.look-pack/1", name: { vi: "Old", en: "Old" }, accent: null, chat: null, start_card: null, regions: {},
    panel: { background: { light: { tone: "light", base: "#FFFFFF", layers: [] }, dark: null } } };
  const result = await buildLookPackPublished(input, { packId: "18f735cb-b7d1-4d55-9a27-350522573426", version: 2, publisher: { kind: "atum" }, assets: {} });
  if (!result.success) throw new Error(JSON.stringify(result.problems));
  const legacy = structuredClone(result.published);
  delete legacy.panel!.chrome; delete legacy.panel!.chrome_derived; delete legacy.panel!.page_base;
  expect(lookPackCanonicalJson(result.published)).toBe(lookPackCanonicalJson(legacy));
  expect(result.published.digest).toBe(lookPackDigest(legacy));
});

describe("app control appearance publication", () => {
  const fixture = (name: string) => JSON.parse(readFileSync(`${spec}../v1.3/fixtures/${name}.json`, "utf8"));
  const route = (id: string) => ({ id, path: "/" + id, label_en: id, label_vi: id, icon: "book" });
  const registration = {
    appId: "13800000-0000-4000-8000-000000000010",
    surface: {
      web_origin: "https://river.example",
      panel_menu: [route("home"), { ...route("reports"), ios_route: { id: "reports-reader", path: "/reader/reports" } }],
      composer_actions: [route("chat")],
    },
  };
  const options = { packId: "13800000-0000-4000-8000-000000000030", version: 1, assets: {}, registration,
    publisher: { kind: "app" as const, app_id: registration.appId } };
  it.each(["no-art", "page-base", "legacy"])("reproduces the exact %s publication", async name => {
    const expected = fixture(name + ".published");
    const result = await buildLookPackPublished(fixture(name + ".submission"), { ...options, version: expected.version });
    expect(result).toMatchObject({ success: true, blobs: [] });
    if (result.success) expect(result.published).toStrictEqual(expected);
  });
  it("passes the exact appearance through operator import without any asset operations", async () => {
    const published = fixture("no-art.published");
    const submission = fixture("no-art.submission");
    const rpc = vi.fn().mockResolvedValueOnce({
      data: { pack_id: options.packId, next_version: 1, published: null }, error: null,
    }).mockResolvedValueOnce({ data: { state: "published" }, error: null });
    const client = { schema: () => ({ rpc }) } as never;
    const input = { ...options, actor: "operator-cli", key: "river", submission };
    expect(await importLookPack(null, input)).toMatchObject({ success: true });
    expect(await importLookPack(client, { ...input, apply: true })).toMatchObject({ success: true, published });
    expect(rpc).toHaveBeenCalledTimes(2);
    expect(rpc).toHaveBeenLastCalledWith("look_pack_submit", expect.objectContaining({
      p_submission: submission, p_published: published, p_asset_digests: [], p_blob_digests: [],
    }));
  });
  it("requires an app's own declared routes and a matching registration before publishing", async () => {
    const submission = fixture("no-art.submission");
    for (const override of [{ registration: undefined }, { publisher: { kind: "atum" as const } },
      { registration: { ...registration, appId: options.packId } }, { registration: { ...registration, surface: null } }]) {
      expect(await buildLookPackPublished(submission, { ...options, ...override })).toMatchObject({
        success: false, problems: [{ reason: "schema_invalid", path: "panel_appearance" }],
      });
    }
    const unknown = { ...submission, panel_appearance: { routes: { missing: "light" } } };
    expect(await buildLookPackPublished(unknown, options)).toMatchObject({
      success: false, problems: [{ reason: "schema_invalid", path: "panel_appearance.routes.missing" }],
    });
  });
});

describe("optional dark chat tokens", () => {
  const tokens = {
    colors: { foreground: "#151515", background: "#F7F6F2", owner_bubble: "#F0F1F5", app_bubble: "#FFFFFF",
      bubble_foreground: "#151515", border: "#DDDFE7" },
    radii: { owner_bubble: "xl-tail-end", app_bubble: "xl-tail-start", composer: "pill" },
    fonts: { ui: "be-vietnam-pro", body: "literata" },
    composer: { fill: "#FFFFFF", ink: "#151515", action: "#0E1D60", action_ink: "#FFFFFF" },
  };
  const tokensDark = {
    colors: { foreground: "#F2F2F2", background: "#121318", owner_bubble: "#2A2D36", app_bubble: "#1E2028",
      bubble_foreground: "#F2F2F2", border: "#30333C" },
    radii: { owner_bubble: "xl-tail-end", app_bubble: "xl-tail-start", composer: "pill" },
    fonts: { ui: "be-vietnam-pro", body: "literata" },
    composer: { fill: "#1E2028", ink: "#F2F2F2", action: "#8AB4F8", action_ink: "#0B0C10" },
  };
  const submission = (chat: Record<string, unknown>) => ({ profile: "atum.look-pack/1", name: { vi: "Tối", en: "Dusk" },
    accent: null, chat: { background: null, tokens, ...chat }, start_card: null, regions: {} });
  const options = { packId: "13800000-0000-4000-8000-0000000000d1", version: 1, publisher: { kind: "atum" as const }, assets: {} };

  it("publishes tokens_dark and covers it with the digest", async () => {
    const result = await buildLookPackPublished(submission({ tokens_dark: tokensDark }), options);
    if (!result.success) throw new Error(JSON.stringify(result.problems));
    expect(result.published.chat).toEqual({ background: null, tokens, tokens_dark: tokensDark });
    expect(result.published.digest).toBe(lookPackDigest(result.published));
    const lightOnly = await buildLookPackPublished(submission({}), options);
    if (!lightOnly.success) throw new Error(JSON.stringify(lightOnly.problems));
    expect(result.published.digest).not.toBe(lightOnly.published.digest);
    expect(decodeLookPack(result.published)?.chat?.tokens_dark).toEqual(tokensDark);
  });

  // Absent tokens_dark is pinned to the pre-change Moon digest by the first test in this file.
  it("omits null and absent tokens_dark from the published JSON", async () => {
    const absent = await buildLookPackPublished(submission({}), options);
    const nulled = await buildLookPackPublished(submission({ tokens_dark: null }), options);
    if (!absent.success || !nulled.success) throw new Error("expected both looks to publish");
    expect(Object.hasOwn(absent.published.chat!, "tokens_dark")).toBe(false);
    expect(nulled.published).toStrictEqual(absent.published);
    expect(lookPackCanonicalJson(nulled.published)).not.toContain("tokens_dark");
  });

  it("refuses low-contrast dark tokens and dark tokens without a light set", async () => {
    const failing = { ...tokensDark, colors: { ...tokensDark.colors, bubble_foreground: "#5A5C66" } };
    expect(await buildLookPackPublished(submission({ tokens_dark: failing }), options)).toMatchObject({ success: false, problems: [
      { reason: "contrast_tokens", path: "chat.tokens_dark.colors.owner_bubble" },
      { reason: "contrast_tokens", path: "chat.tokens_dark.colors.app_bubble" },
    ] });
    expect(await buildLookPackPublished(submission({ tokens: null, tokens_dark: tokensDark }), options)).toEqual({
      success: false, problems: [{ reason: "schema_invalid", path: "chat.tokens_dark", detail: "dark chat tokens require chat.tokens" }],
    });
  });
});
