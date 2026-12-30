import { createHash } from "node:crypto";
import { crc32, gzipSync } from "node:zlib";
import sharp from "sharp";
import type { AppRegistration } from "../app-registration";
import {
  LOOK_PACK_LIMITS,
  LookPackPublishedSchema,
  LookPackSubmissionSchema,
  lookPackDigest,
  sanitizeLookPackSvg,
  validateLookPackSubmission,
  type LookPackPublished,
  type LookPackPublishedGround,
  type LookPackProblem,
  type LookPackSubmission,
} from "@atum/protocol";

const hex = (bytes: Uint8Array) => createHash("sha256").update(bytes).digest("hex");
const asBuffer = (bytes: Uint8Array) => Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes);
const position = { center: "centre", top: "north", bottom: "south", start: "west", end: "east" } as const;

export interface LookPackUpload {
  bytes: Uint8Array;
  declaredMime?: string;
}

export interface LookPackBlob {
  sha256: string;
  bytes: Uint8Array;
  mime: "image/svg+xml" | "image/webp" | "image/png";
  width: number;
  height: number;
  use: "full" | "thumb";
  canonicalSha256: string;
  kind: "vector" | "raster";
}

export interface BuildLookPackOptions {
  /** Server-selected registration, never taken from the submitted pack. */
  registration?: Pick<AppRegistration, "appId" | "surface"> | undefined;
  packId: string;
  version: number;
  publisher: { kind: "atum" } | { kind: "app"; app_id: string };
  assets: Readonly<Record<string, LookPackUpload>>;
}

export type BuildLookPackResult =
  | { success: true; published: LookPackPublished; blobs: readonly LookPackBlob[]; canonicalAssetDigests: readonly string[];
      contrast: { light_ratio?: number; dark_ratio?: number } }
  | { success: false; problems: LookPackProblem[] };

type SubmissionLayer = NonNullable<NonNullable<LookPackSubmission["chat"]>["background"]>["light"]["layers"][number];
type ProcessedAsset = {
  key: string;
  canonical: Uint8Array;
  canonicalMime: "image/svg+xml" | "image/png";
  kind: "vector" | "raster";
  width: number;
  height: number;
  animated: boolean;
  variants: LookPackBlob[];
};

function assetKey(layer: SubmissionLayer) { return "file" in layer.asset ? layer.asset.file : layer.asset.url; }
function sniff(bytes: Uint8Array): "svg" | "png" | "webp" | "jpeg" | null {
  const head = bytes.subarray(0, 64);
  const text = new TextDecoder().decode(head).replace(/^\uFEFF/u, "").trimStart();
  if (text.startsWith("<svg") || text.startsWith("<?xml")) return "svg";
  if (head.length >= 8 && head[0] === 0x89 && String.fromCharCode(...head.subarray(1, 4)) === "PNG") return "png";
  if (head.length >= 12 && String.fromCharCode(...head.subarray(0, 4)) === "RIFF"
    && String.fromCharCode(...head.subarray(8, 12)) === "WEBP") return "webp";
  if (head.length >= 3 && head[0] === 0xff && head[1] === 0xd8 && head[2] === 0xff) return "jpeg";
  return null;
}

function everyLayer(submission: LookPackSubmission): SubmissionLayer[] {
  return [
    ...(submission.chat?.background?.light.layers ?? []),
    ...(submission.chat?.background?.dark?.layers ?? []),
    ...(submission.start_card?.band?.layers ?? []),
    ...(submission.panel?.background?.light.layers ?? []),
    ...(submission.panel?.background?.dark?.layers ?? []),
    ...(submission.panel?.chrome?.light.layers ?? []),
    ...(submission.panel?.chrome?.dark?.layers ?? []),
  ];
}

async function webpVariant(source: Uint8Array, width: number, height: number, use: "full" | "thumb",
  canonicalSha256: string, kind: "vector" | "raster", fit: "contain" | "cover" = "contain"): Promise<LookPackBlob> {
  const bytes = await sharp(asBuffer(source), { density: 288, failOn: "warning" })
    .resize(width, height, { fit, position: "centre", withoutEnlargement: false })
    .webp({ quality: 84, effort: 6 })
    .toBuffer();
  return { sha256: hex(bytes), bytes, mime: "image/webp", width, height, use, canonicalSha256, kind };
}

async function processAsset(key: string, upload: LookPackUpload, layers: readonly SubmissionLayer[]): Promise<ProcessedAsset> {
  const kind = sniff(upload.bytes);
  if (!kind) throw new Error("asset_type");
  let canonical: Uint8Array;
  let canonicalMime: "image/svg+xml" | "image/png";
  let assetKind: "vector" | "raster";
  let width: number;
  let height: number;
  let animated = false;
  if (kind === "svg") {
    const sanitized = sanitizeLookPackSvg(upload.bytes);
    if (!sanitized.success) throw new Error(`svg_unsafe:${sanitized.detail}`);
    canonical = sanitized.bytes;
    canonicalMime = "image/svg+xml";
    assetKind = "vector";
    width = sanitized.width;
    height = sanitized.height;
    const gzipBytes = gzipSync(canonical).byteLength;
    if (gzipBytes > LOOK_PACK_LIMITS.vectorGzipBytes) throw new Error("svg_unsafe:SVG exceeds the gzip limit");
  } else {
    if (upload.bytes.byteLength > LOOK_PACK_LIMITS.rasterBytes) throw new Error("raster_invalid:raster exceeds byte limit");
    const image = sharp(asBuffer(upload.bytes), { animated: true, failOn: "warning", limitInputPixels: LOOK_PACK_LIMITS.rasterPixels });
    const metadata = await image.metadata();
    width = metadata.width ?? 0;
    height = metadata.height ?? 0;
    animated = (metadata.pages ?? 1) > 1;
    if (animated || width < 1 || height < 1 || width > LOOK_PACK_LIMITS.rasterSide || height > LOOK_PACK_LIMITS.rasterSide
      || width * height > LOOK_PACK_LIMITS.rasterPixels) throw new Error("raster_invalid:raster dimensions or animation are invalid");
    // Rotate from EXIF, convert to sRGB and encode a metadata-free canonical master.
    canonical = await sharp(asBuffer(upload.bytes), { failOn: "warning", limitInputPixels: LOOK_PACK_LIMITS.rasterPixels })
      .rotate().toColourspace("srgb").png({ compressionLevel: 9 }).toBuffer();
    canonicalMime = "image/png";
    assetKind = "raster";
    const canonicalMetadata = await sharp(asBuffer(canonical)).metadata();
    width = canonicalMetadata.width ?? width;
    height = canonicalMetadata.height ?? height;
  }
  const canonicalSha256 = hex(canonical);
  const variants: LookPackBlob[] = [{ sha256: canonicalSha256, bytes: canonical, mime: canonicalMime,
    width, height, use: "full", canonicalSha256, kind: assetKind }];
  const tileSizes = [...new Set(layers.filter(layer => layer.fit === "tile").map(layer => layer.tile_px!))];
  if (tileSizes.length > 0) {
    for (const tile of tileSizes) {
      for (const scale of [1, 2, 3]) {
        const long = tile * scale;
        const ratio = width / height;
        const targetWidth = ratio >= 1 ? long : Math.max(1, Math.round(long * ratio));
        const targetHeight = ratio >= 1 ? Math.max(1, Math.round(long / ratio)) : long;
        variants.push(await webpVariant(canonical, targetWidth, targetHeight, "full", canonicalSha256, assetKind));
      }
    }
  } else {
    for (const long of [1440, 2880]) {
      const ratio = width / height;
      const targetWidth = ratio >= 1 ? long : Math.max(1, Math.round(long * ratio));
      const targetHeight = ratio >= 1 ? Math.max(1, Math.round(long / ratio)) : long;
      variants.push(await webpVariant(canonical, targetWidth, targetHeight, "full", canonicalSha256, assetKind));
    }
  }
  variants.push(await webpVariant(canonical, 240, 160, "thumb", canonicalSha256, assetKind, "cover"));
  if (variants.length > LOOK_PACK_LIMITS.variants) throw new Error("schema_invalid:asset has too many generated variants");
  return { key, canonical, canonicalMime, kind: assetKind, width, height, animated, variants };
}

async function rgbaLayer(asset: ProcessedAsset, layer: SubmissionLayer, width: number, height: number): Promise<Buffer> {
  let rendered: Buffer;
  if (layer.fit === "tile") {
    const tileWidth = layer.tile_px!;
    const tileHeight = Math.max(1, Math.round(tileWidth * asset.height / asset.width));
    const tile = await sharp(asBuffer(asset.canonical), { density: 288 }).resize(tileWidth, tileHeight, { fit: "fill" }).png().toBuffer();
    rendered = await sharp({ create: { width, height, channels: 4, background: { r: 0, g: 0, b: 0, alpha: 0 } } })
      .composite([{ input: tile, tile: true, gravity: position[layer.position] }]).png().toBuffer();
  } else {
    rendered = await sharp(asBuffer(asset.canonical), { density: 288 })
      .resize(width, height, { fit: layer.fit, position: position[layer.position],
        background: { r: 0, g: 0, b: 0, alpha: 0 } }).png().toBuffer();
  }
  const { data, info } = await sharp(rendered).ensureAlpha().raw().toBuffer({ resolveWithObject: true });
  for (let index = 3; index < data.length; index += 4) data[index] = Math.round(data[index]! * layer.opacity);
  return sharp(data, { raw: info }).png().toBuffer();
}

const linear = Array.from({ length: 256 }, (_, channel) => {
  const value = channel / 255;
  return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
});
function pixelLuminance(r: number, g: number, b: number) { return 0.2126 * linear[r]! + 0.7152 * linear[g]! + 0.0722 * linear[b]!; }
function rgbHex(r: number, g: number, b: number) { return `#${[r, g, b].map(value => value.toString(16).padStart(2, "0")).join("")}`.toUpperCase(); }

export async function renderLookGroundWorst(ground: LookPackSubmission["chat"] extends infer C
  ? C extends { background: infer B } ? NonNullable<B> extends { light: infer G } ? G : never : never : never,
processed: ReadonlyMap<string, ProcessedAsset>, width: number, height: number): Promise<string> {
  const composites = [];
  for (const layer of ground.layers) {
    const asset = processed.get(assetKey(layer));
    if (!asset) throw new Error("asset_type:asset bytes are missing");
    composites.push({ input: await rgbaLayer(asset, layer, width, height), blend: "over" as const });
  }
  const base = await sharp({ create: { width, height, channels: 3, background: ground.base } })
    .composite(composites).removeAlpha().raw().toBuffer();
  // The reference algorithm samples the composite after a 2 px box-blur. Sharp
  // exposes a Gaussian kernel; a radius of 1 approximates the same anti-alias
  // suppression while preserving the centre of Moon's 2.6 px rendered stroke.
  const sampled = await sharp(base, { raw: { width, height, channels: 3 } }).blur(1).raw().toBuffer();
  let selected = ground.tone === "dark" ? -1 : Number.POSITIVE_INFINITY;
  let selectedRgb: [number, number, number] = [0, 0, 0];
  for (let index = 0; index < sampled.length; index += 3) {
    const rgb: [number, number, number] = [sampled[index]!, sampled[index + 1]!, sampled[index + 2]!];
    const luminance = pixelLuminance(...rgb);
    if (ground.tone === "dark" ? luminance > selected : luminance < selected) { selected = luminance; selectedRgb = rgb; }
  }
  return rgbHex(...selectedRgb);
}

function publishedGround(ground: NonNullable<NonNullable<LookPackSubmission["chat"]>["background"]>["light"],
  processed: ReadonlyMap<string, ProcessedAsset>): LookPackPublishedGround {
  return {
    ...ground,
    layers: ground.layers.map(layer => {
      const asset = processed.get(assetKey(layer));
      if (!asset) throw new Error("asset_type");
      return { ...layer, asset: { sha256: hex(asset.canonical), kind: asset.kind, width: asset.width, height: asset.height,
        variants: asset.variants.map(({ mime, sha256, bytes, width, height, use }) => ({
          mime, sha256, bytes: bytes.byteLength, width, height, use,
        })) } };
    }),
  };
}

function appearanceBytesAt2x(ground: NonNullable<NonNullable<LookPackSubmission["chat"]>["background"]>["light"],
  processed: ReadonlyMap<string, ProcessedAsset>) {
  return ground.layers.reduce((total, layer) => {
    const asset = processed.get(assetKey(layer));
    if (!asset) return Number.POSITIVE_INFINITY;
    const webp = asset.variants.filter(variant => variant.mime === "image/webp" && variant.use === "full");
    const target = layer.fit === "tile" ? layer.tile_px! * 2 : 2_880;
    const selected = webp.sort((left, right) =>
      Math.abs(Math.max(left.width, left.height) - target) - Math.abs(Math.max(right.width, right.height) - target))[0];
    return total + (selected?.bytes.byteLength ?? asset.canonical.byteLength);
  }, 0);
}

export async function buildLookPackPublished(input: unknown, options: BuildLookPackOptions): Promise<BuildLookPackResult> {
  const shape = LookPackSubmissionSchema.safeParse(input);
  if (!shape.success) return validateLookPackSubmission(input) as BuildLookPackResult;
  const submission = shape.data;
  if (submission.panel_appearance) {
    const registration = options.registration;
    if (options.publisher.kind !== "app" || registration?.appId !== options.publisher.app_id || !registration.surface) {
      return { success: false, problems: [{ reason: "schema_invalid", path: "panel_appearance",
        detail: "requires a matching app surface" }] };
    }
    const { panel_menu, composer_actions } = registration.surface;
    const declared = new Set([...panel_menu, ...composer_actions].flatMap(item =>
      item.ios_route ? [item.id, item.ios_route.id] : [item.id]));
    for (const id of Object.keys(submission.panel_appearance.routes ?? {})) {
      if (!declared.has(id)) return { success: false, problems: [{ reason: "schema_invalid",
        path: `panel_appearance.routes.${id}`, detail: "undeclared app route" }] };
    }
  }
  // Clamp before sampling so the derived ramp describes the exact published ground.
  for (const ground of [submission.panel?.chrome?.light, submission.panel?.chrome?.dark]) {
    if (ground) ground.layers = ground.layers.map(layer => ({ ...layer, opacity: Math.min(0.35, layer.opacity) }));
  }
  const grouped = new Map<string, SubmissionLayer[]>();
  for (const layer of everyLayer(submission)) grouped.set(assetKey(layer), [...(grouped.get(assetKey(layer)) ?? []), layer]);
  const processed = new Map<string, ProcessedAsset>();
  try {
    for (const [key, layers] of grouped) {
      const upload = options.assets[key];
      if (!upload) throw new Error("asset_type:asset bytes are missing");
      processed.set(key, await processAsset(key, upload, layers));
    }
  } catch (error) {
    const message = error instanceof Error ? error.message : "asset_type";
    const [rawReason, scopedDetail] = message.split(":", 2);
    const reason = ["schema_invalid", "svg_unsafe", "raster_invalid", "asset_type"].includes(rawReason!)
      ? rawReason as "schema_invalid" | "svg_unsafe" | "raster_invalid" | "asset_type" : "asset_type";
    const detail = scopedDetail ?? (reason === "asset_type" && rawReason !== "asset_type" ? message : undefined);
    return { success: false, problems: [{ reason, path: "assets", ...(detail ? { detail } : {}) }] };
  }
  for (const [path, ground] of [["chat.background.light", submission.chat?.background?.light],
    ["chat.background.dark", submission.chat?.background?.dark], ["panel.background.light", submission.panel?.background?.light],
    ["panel.background.dark", submission.panel?.background?.dark],
    ["panel.chrome.light", submission.panel?.chrome?.light], ["panel.chrome.dark", submission.panel?.chrome?.dark]] as const) {
    if (ground && appearanceBytesAt2x(ground, processed) > 1024 * 1024) {
      return { success: false, problems: [{ reason: "asset_type", path,
        detail: "appearance exceeds the 1 MiB 2x publication limit" }] };
    }
  }
  const groundWorst: { light?: string; dark?: string } = {};
  const background = submission.chat?.background;
  const chromeGroundWorst: { light?: string; dark?: string } = {};
  const panelGroundWorst: { light?: string; dark?: string } = {};
  for (const [background, renderedWorst] of [[submission.chat?.background, groundWorst], [submission.panel?.background, panelGroundWorst], [submission.panel?.chrome, chromeGroundWorst]] as const) {
    if (background) {
      for (const appearance of ["light", "dark"] as const) {
        const ground = appearance === "light" ? background.light : background.dark;
        if (!ground) continue;
        const samples = await Promise.all([[1440, 900], [390, 844]].map(([width, height]) =>
          renderLookGroundWorst(ground, processed, width!, height!)));
        const worst = samples.sort((left, right) => {
          const leftLum = pixelLuminance(...([1, 3, 5].map(offset => Number.parseInt(left.slice(offset, offset + 2), 16)) as [number, number, number]));
          const rightLum = pixelLuminance(...([1, 3, 5].map(offset => Number.parseInt(right.slice(offset, offset + 2), 16)) as [number, number, number]));
          return ground.tone === "dark" ? rightLum - leftLum : leftLum - rightLum;
        })[0];
        if (!worst) throw new Error("contrast_ground:no reference sample rendered");
        renderedWorst[appearance] = worst;
      }
    }
  }
  const validated = validateLookPackSubmission(submission, {
    assets: Object.fromEntries([...processed].map(([key, asset]) => [key, { bytes: asset.canonical, mime: asset.canonicalMime,
      width: asset.width, height: asset.height, animated: asset.animated }])),
    groundWorst, panelGroundWorst, chromeGroundWorst,
  });
  if (!validated.success) return validated;
  const withoutDigest: Omit<LookPackPublished, "digest"> = {
    profile: "atum.look-pack/1",
    pack_id: options.packId,
    version: options.version,
    publisher: options.publisher,
    name: submission.name,
    accent: submission.accent,
    chat: submission.chat ? {
      background: background ? { light: publishedGround(background.light, processed),
        dark: background.dark ? publishedGround(background.dark, processed) : null } : null,
      tokens: submission.chat.tokens,
      // Null and absent both stay out of the published JSON, so pre-existing digests are unchanged.
      ...(submission.chat.tokens_dark ? { tokens_dark: submission.chat.tokens_dark } : {}),
    } : null,
    ...(submission.panel_appearance ? { panel_appearance: submission.panel_appearance } : {}),
    ...(submission.panel === undefined ? {} : { panel: submission.panel === null ? null : {
      background: submission.panel.background ? { light: publishedGround(submission.panel.background.light, processed),
        dark: submission.panel.background.dark ? publishedGround(submission.panel.background.dark, processed) : null } : null,
      derived: validated.panelDerived ?? {},
      ...(submission.panel.chrome === undefined ? {} : {
        chrome: { light: publishedGround(submission.panel.chrome.light, processed),
          dark: submission.panel.chrome.dark ? publishedGround(submission.panel.chrome.dark, processed) : null },
        chrome_derived: validated.chromeDerived ?? {},
      }),
      ...(submission.panel.page_base === undefined ? {} : { page_base: submission.panel.page_base }),
    } }),
    start_card: submission.start_card ? { band: submission.start_card.band
      ? publishedGround(submission.start_card.band, processed) : null } : null,
    regions: {},
    derived: {
      ...(background && validated.derived.light ? { light: validated.derived.light } : {}),
      ...(background?.dark && validated.derived.dark ? { dark: validated.derived.dark } : {}),
    },
  };
  const published = LookPackPublishedSchema.parse({ ...withoutDigest, digest: lookPackDigest(withoutDigest) });
  const blobs = [...processed.values()].flatMap(asset => asset.variants);
  const uniqueBlobs = [...new Map(blobs.map(blob => [blob.sha256, blob])).values()];
  return { success: true, published, blobs: uniqueBlobs,
    canonicalAssetDigests: [...processed.values()].map(asset => hex(asset.canonical)).sort(),
    contrast: validated.report };
}

/**
 * The one app-icon rendition (plug-and-play §2.7). The budget is the smallest of
 * the three native loaders': the desktop accepts PNG, JPEG or WebP up to 131,072
 * bytes, the bot runtime and `app_icon_approve` accept `image/png` only.
 */
export const APP_ICON_LIMITS = Object.freeze({
  bytes: 131_072,
  side: 512,
  /** Re-encode sizes, palette-quantized, tried in order when the full-size encode is over budget. */
  fallbackSides: [384, 256],
  minimumSourceSide: 256,
} as const);

export const APP_ICON_REFUSALS = ["icon_type", "icon_svg_unsafe", "icon_source_too_large", "icon_invalid",
  "icon_animated", "icon_not_square", "icon_too_small", "icon_too_large"] as const;
export type AppIconRefusal = (typeof APP_ICON_REFUSALS)[number];

export interface CanonicalAppIcon {
  /** Digest of exactly `bytes`: the registration's `avatarSrc` digest and the bot's `avatar_sha256`. */
  sha256: string;
  bytes: Uint8Array;
  mime: "image/png";
  width: number;
  height: number;
  /** True when the full-size encode was over budget and a smaller palette encode was used. */
  quantized: boolean;
}

export type CanonicalAppIconResult =
  | { success: true; icon: CanonicalAppIcon }
  | { success: false; reason: AppIconRefusal; detail?: string };

/** Sharp can finish decoding the pixels without reading IEND and ignores APNG animation. */
function pngRefusal(bytes: Uint8Array): AppIconRefusal | null {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  for (let offset = 8; offset + 12 <= bytes.byteLength;) {
    const type = String.fromCharCode(...bytes.subarray(offset + 4, offset + 8));
    if (type === "acTL") return "icon_animated";
    const length = view.getUint32(offset);
    const end = offset + 8 + length;
    if (end + 4 > bytes.byteLength || crc32(bytes.subarray(offset + 4, end)) !== view.getUint32(end)) return "icon_invalid";
    offset = end + 4;
    if (type === "IEND") return length === 0 && offset === bytes.byteLength ? null : "icon_invalid";
  }
  return "icon_invalid";
}

/**
 * Render any accepted source to the canonical icon: a square, single-frame,
 * metadata-free sRGB PNG within the byte budget, with the digest of those
 * exact bytes. It reads and writes nothing; publication is a separate,
 * explicit `app-promote` step.
 */
export async function canonicalAppIcon(input: Uint8Array): Promise<CanonicalAppIconResult> {
  const refuse = (reason: AppIconRefusal, detail?: string): CanonicalAppIconResult =>
    ({ success: false, reason, ...(detail ? { detail } : {}) });
  const kind = sniff(input);
  if (!kind) return refuse("icon_type", "accepted types are PNG, JPEG, WebP and SVG");
  let source: Uint8Array = input;
  let density: number | undefined;
  if (kind === "svg") {
    // The sanitizer limits its output, but a huge comment or metadata block disappears from that output.
    if (input.byteLength > LOOK_PACK_LIMITS.vectorRawBytes) return refuse("icon_source_too_large", "SVG exceeds byte limit");
    // Only the re-serialised allowlist output is ever rendered, never the submitted markup.
    const sanitized = sanitizeLookPackSvg(input);
    if (!sanitized.success) return refuse("icon_svg_unsafe", sanitized.detail);
    if (gzipSync(sanitized.bytes).byteLength > LOOK_PACK_LIMITS.vectorGzipBytes) {
      return refuse("icon_source_too_large", "SVG exceeds the gzip limit");
    }
    if (sanitized.width !== sanitized.height) return refuse("icon_not_square");
    source = sanitized.bytes;
    // A vector has no pixel size of its own: rasterise it at the target instead of enlarging a small render.
    density = Math.min(2_400, Math.max(1, Math.ceil(72 * APP_ICON_LIMITS.side / sanitized.width)));
  } else {
    if (input.byteLength > LOOK_PACK_LIMITS.rasterBytes) return refuse("icon_source_too_large", "raster exceeds byte limit");
    if (kind === "png") {
      const reason = pngRefusal(input);
      if (reason) return refuse(reason);
    }
    // A missing EOI can be silently repaired by the JPEG decoder.
    if (kind === "jpeg" && (input.at(-2) !== 0xff || input.at(-1) !== 0xd9)) return refuse("icon_invalid");
  }
  const options = { failOn: "warning" as const, limitInputPixels: LOOK_PACK_LIMITS.rasterPixels,
    ...(density === undefined ? {} : { density }) };
  let metadata: Awaited<ReturnType<ReturnType<typeof sharp>["metadata"]>>;
  try { metadata = await sharp(asBuffer(source), { ...options, animated: true }).metadata(); }
  catch (error) {
    return error instanceof Error && error.message.includes("exceeds pixel limit")
      ? refuse("icon_source_too_large", "image exceeds pixel limit") : refuse("icon_invalid");
  }
  if (metadata.format !== kind) return refuse("icon_invalid");
  if ((metadata.pages ?? 1) > 1) return refuse("icon_animated");
  const { width, height } = metadata;
  if (width < 1 || height < 1) return refuse("icon_invalid");
  if (width > LOOK_PACK_LIMITS.rasterSide || height > LOOK_PACK_LIMITS.rasterSide)
    return refuse("icon_source_too_large", "image exceeds dimension limit");
  // Unit-bearing SVG width/height can override a square viewBox in the actual renderer.
  if (width !== height) return refuse("icon_not_square");
  if (kind !== "svg" && width < APP_ICON_LIMITS.minimumSourceSide) return refuse("icon_too_small");
  const encode = (side: number, palette: boolean) =>
    sharp(asBuffer(source), options)
      // Rotate from EXIF, convert to sRGB; sharp writes no metadata unless asked to.
      .rotate().resize(side, side, { fit: "fill" }).toColourspace("srgb")
      .png(palette ? { palette: true, colours: 256, compressionLevel: 9, effort: 10 } : { compressionLevel: 9 })
      .toBuffer();
  try {
    for (const [side, palette] of [[APP_ICON_LIMITS.side, false],
      ...APP_ICON_LIMITS.fallbackSides.map(fallback => [fallback, true] as const)] as const) {
      const bytes = await encode(side, palette);
      if (bytes.byteLength > APP_ICON_LIMITS.bytes) continue;
      // Postcondition on the emitted bytes, not on the request: what was written is what is described.
      const emitted = await sharp(bytes, { animated: true }).metadata();
      if (emitted.format !== "png" || emitted.width !== side || emitted.height !== side || (emitted.pages ?? 1) !== 1
        || emitted.exif || emitted.icc || emitted.xmp) return refuse("icon_invalid", "canonical encode failed its own check");
      return { success: true, icon: { sha256: hex(bytes), bytes, mime: "image/png", width: side, height: side, quantized: palette } };
    }
  } catch { return refuse("icon_invalid"); }
  return refuse("icon_too_large");
}
