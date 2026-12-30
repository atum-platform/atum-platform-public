import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { LookPackPublishedSchema, deriveLookGround, lookPackDigest } from "../packages/protocol/src/look-pack.ts";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const checking = process.argv.includes("--check");
const moon = JSON.parse(readFileSync(join(root, "spec/look-pack/v1/fixtures/moon.published.json"), "utf8"));
const moonSubmission = JSON.parse(readFileSync(join(root, "spec/look-pack/v1/fixtures/moon.submission.json"), "utf8"));

function published(seed) {
  const withoutDigest = { profile: "atum.look-pack/1", version: 1, regions: {}, ...seed };
  return LookPackPublishedSchema.parse({ ...withoutDigest, digest: lookPackDigest(withoutDigest) });
}
function plainGround(tone, base) { return { tone, base, layers: [] }; }
function gallery(pack_id, name, light, dark) {
  return published({
    pack_id,
    publisher: { kind: "atum" },
    name,
    accent: null,
    chat: { background: { light, dark }, tokens: null },
    start_card: null,
    derived: {
      light: deriveLookGround(light.tone, light.base, light.base),
      dark: deriveLookGround(dark.tone, dark.base, dark.base),
    },
  });
}
function submissionFromPublished(pack) {
  return { profile: "atum.look-pack/1", name: pack.name, accent: pack.accent, chat: pack.chat,
    start_card: pack.start_card, regions: {} };
}

const andy = published({
  pack_id: "9bf42c2e-7531-4439-b5e9-a39320ebef8d",
  publisher: { kind: "app", app_id: "00000000-0000-4000-8000-000000000003" },
  name: { vi: "Andy", en: "Andy" }, accent: { light: "#2C8078", dark: null },
  chat: null, start_card: null, derived: {},
});
const skinexa = published({
  pack_id: "bf1b33d4-54dc-4bcf-9759-dacf9c8fef6b",
  publisher: { kind: "app", app_id: "337ead93-5add-4977-b4c9-88a6cdc531bc" },
  name: { vi: "Skinexa", en: "Skinexa" }, accent: { light: "#691AA5", dark: "#8E51FF" },
  chat: null, start_card: null, derived: {},
});
const paper = gallery("5e952dad-5c95-4b93-b63d-8f3fb4b29616", { vi: "Giấy", en: "Paper" },
  plainGround("light", "#EEE8DC"), plainGround("dark", "#242321"));
const mist = gallery("1b70d3a3-687c-4d6d-b0d8-8ab58316d40a", { vi: "Sương", en: "Mist" },
  plainGround("light", "#E7EEF2"), plainGround("dark", "#20292F"));
const silk = gallery("6d9f0274-4499-4e95-a803-94849627ea43", { vi: "Lụa", en: "Silk" },
  plainGround("light", "#F0E7EC"), plainGround("dark", "#292127"));
const grain = gallery("777d5ae7-801e-49df-9634-1e5dca4dfe3d", { vi: "Hạt", en: "Grain" },
  plainGround("light", "#ECEBE7"), plainGround("dark", "#242526"));
const night = gallery("1eca254e-4590-4597-a156-2a25422bf335", { vi: "Đêm", en: "Night" },
  plainGround("dark", "#0C1526"), plainGround("dark", "#080E19"));
const forest = gallery("d47689b4-0389-46ca-ab2d-b4471db0db60", { vi: "Rừng", en: "Forest" },
  plainGround("light", "#E1E9E0"), plainGround("dark", "#1D2A20"));

const packs = [
  { key: "moon", gallery_order: null, replacement_pending: false, submission: moonSubmission, published: moon },
  { key: "andy", gallery_order: null, replacement_pending: false, submission: submissionFromPublished(andy), published: andy },
  { key: "skinexa", gallery_order: null, replacement_pending: false, submission: submissionFromPublished(skinexa), published: skinexa },
  { key: "paper", gallery_order: 1, replacement_pending: true, submission: submissionFromPublished(paper), published: paper },
  { key: "mist", gallery_order: 2, replacement_pending: true, submission: submissionFromPublished(mist), published: mist },
  { key: "silk", gallery_order: 3, replacement_pending: true, submission: submissionFromPublished(silk), published: silk },
  { key: "grain", gallery_order: 4, replacement_pending: true, submission: submissionFromPublished(grain), published: grain },
  { key: "night", gallery_order: 5, replacement_pending: true, submission: submissionFromPublished(night), published: night },
  { key: "forest", gallery_order: 6, replacement_pending: true, submission: submissionFromPublished(forest), published: forest },
];

const document = { profile: "atum.look-pack-seeds/1", packs };
const bytes = Buffer.from(`${JSON.stringify(document, null, 2)}\n`, "utf8");
const destination = join(root, "supabase/seeds/look-packs/seed-packs.json");
if (checking) {
  if (!readFileSync(destination).equals(bytes)) throw new Error("Look Pack seed document changed");
} else writeFileSync(destination, bytes);
process.stdout.write(`LOOK_PACK_SEEDS_OK packs=${packs.length} gallery=${packs.filter(pack => pack.gallery_order !== null).length}\n`);
