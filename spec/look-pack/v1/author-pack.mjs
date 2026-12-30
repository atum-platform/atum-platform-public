import { createHash } from "node:crypto";
import { createRequire } from "node:module";
import { gzipSync } from "node:zlib";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import {
  LookPackPublishedSchema,
  lookPackDigest,
  sanitizeLookPackSvg,
  validateLookPackSubmission,
} from "../../../packages/protocol/src/look-pack.ts";

const here = dirname(fileURLToPath(import.meta.url));
const requireFromShell = createRequire(new URL("../../../apps/shell/package.json", import.meta.url));
const sharp = requireFromShell("sharp");
const checking = process.argv.includes("--check");
const hex = (bytes) => createHash("sha256").update(bytes).digest("hex");
const readJson = (name) => JSON.parse(readFileSync(join(here, "fixtures", name), "utf8"));

const sourcePath = join(here, "assets", "moon-gravity-well-atum.svg");
const source = readFileSync(sourcePath);
const sanitized = sanitizeLookPackSvg(source);
if (!sanitized.success) throw new Error(sanitized.detail);
if (!Buffer.from(sanitized.bytes).equals(source)) throw new Error("Moon's checked-in SVG is not the canonical sanitiser output");
if (sanitized.sha256 !== "7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc") {
  throw new Error(`Moon SVG digest changed: ${sanitized.sha256}`);
}
if (gzipSync(source).byteLength > 65_536) throw new Error("Moon SVG exceeds the gzip limit");

const variants = [
  { name: "moon-gravity-well-1440.webp", width: 1440, height: 1440, use: "full" },
  { name: "moon-gravity-well-2880.webp", width: 2880, height: 2880, use: "full" },
  { name: "moon-gravity-well-thumb.webp", width: 240, height: 160, use: "thumb" },
];
const generated = [];
for (const variant of variants) {
  // A check validates the exact variants recorded at publication time. Native
  // libvips encoders are not byte-reproducible across operating systems, so a
  // verifier must not silently replace those integrity anchors with local
  // re-encodes. Authoring mode remains the sole path that writes new variants.
  const bytes = checking
    ? readFileSync(join(here, "assets", variant.name))
    : await sharp(source, { density: 288 })
      .resize(variant.width, variant.height, { fit: variant.use === "thumb" ? "cover" : "contain", position: "centre" })
      .webp({ quality: 84, effort: 6 })
      .toBuffer();
  generated.push({ ...variant, bytes });
}

const submission = readJson("moon.submission.json");
const validation = validateLookPackSubmission(submission, {
  assets: {
    "moon-gravity-well-atum.svg": {
      bytes: source,
      mime: "image/svg+xml",
    },
  },
  groundWorst: { light: "#606A96" },
});
if (!validation.success) throw new Error(JSON.stringify(validation.problems));

const asset = {
  sha256: sanitized.sha256,
  kind: "vector",
  width: sanitized.width,
  height: sanitized.height,
  variants: [
    { mime: "image/svg+xml", sha256: sanitized.sha256, bytes: source.byteLength,
      width: sanitized.width, height: sanitized.height, use: "full" },
    ...generated.map(({ bytes, width, height, use }) => ({ mime: "image/webp", sha256: hex(bytes),
      bytes: bytes.byteLength, width, height, use })),
  ],
};
const publishGround = (ground) => ({ ...ground,
  layers: ground.layers.map((layer) => ({ ...layer, asset })),
});
const withoutDigest = {
  profile: "atum.look-pack/1",
  pack_id: "18f735cb-b7d1-4d55-9a27-350522573426",
  version: 1,
  publisher: { kind: "app", app_id: "00000000-0000-4000-8000-000000000002" },
  name: submission.name,
  accent: submission.accent,
  chat: {
    background: {
      light: publishGround(submission.chat.background.light),
      dark: null,
    },
    tokens: submission.chat.tokens,
  },
  start_card: { band: publishGround(submission.start_card.band) },
  regions: {},
  derived: { light: validation.derived.light },
};
const published = { ...withoutDigest, digest: lookPackDigest(withoutDigest) };
LookPackPublishedSchema.parse(published);
const publishedBytes = Buffer.from(`${JSON.stringify(published, null, 2)}\n`, "utf8");

function checkOrWrite(path, bytes) {
  if (checking) {
    const current = readFileSync(path);
    if (!current.equals(bytes)) throw new Error(`generated fixture changed: ${path}`);
  } else writeFileSync(path, bytes);
}
for (const variant of generated) checkOrWrite(join(here, "assets", variant.name), variant.bytes);
checkOrWrite(join(here, "fixtures", "moon.published.json"), publishedBytes);
const contract = readFileSync(join(here, "contract.json"));
checkOrWrite(join(here, "PINNED-SHA256"), Buffer.from(`${hex(contract)}\n`, "utf8"));

process.stdout.write(`LOOK_PACK_V1_OK digest=${published.digest} variants=${asset.variants.length}\n`);
