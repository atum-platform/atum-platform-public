import { test } from "node:test";
import assert from "node:assert/strict";
import { storeItem } from "./public-validators.ts";
// The Marketplace shelf publisher mirrors storeItem's listing rules (a Medusa build bundles
// packages/api on its own). This runs both over the same entries: a row the publisher
// writes must be one the Shell's catalog projection accepts, or every user's catalog 503s.
import { catalogItemParameters } from "../../../services/marketplace/packages/api/src/scripts/atum-store-shelf-entry.ts";

const entry = () => ({
  itemId: "pet/gigi",
  kind: "pet",
  title: { vi: "Gigi", en: "Gigi" },
  summary: { vi: "Một người bạn vui tươi", en: "A cheerful companion" },
  description: { vi: "Một người bạn vui tươi", en: "A cheerful companion" },
  tryPrompt: { vi: "Chọn thú cưng này.", en: "Choose this pet." },
  needs: ["Atum Matrix"],
  glyph: "🐾",
  accent: "#f3c969",
  featured: true,
  sortOrder: 100,
});

/** What the Shell reads back for a published entry: the stored row as repository.ts projects it. */
function storedRow(parameters: ReturnType<typeof catalogItemParameters>) {
  const [itemId, kind, title, summary, description, tryPrompt, needs, glyph, accent, featured, sortOrder, requires, install] =
    parameters;
  return {
    itemId, kind, title, summary, description, tryPrompt,
    needs: JSON.parse(needs), glyph, accent, featured, sortOrder,
    ...(JSON.parse(requires).length ? { requires: JSON.parse(requires) } : {}),
    ...(install ? { install: JSON.parse(install) } : {}),
    offer: null,
  };
}

/** The Shell's view of the manifest entry itself, with the publisher's documented defaults. */
const shellView = (value: Record<string, unknown>) => ({
  ...value,
  featured: value.featured ?? false,
  sortOrder: value.sortOrder ?? 0,
  offer: null,
});

const accepts = (parse: () => unknown) => {
  try {
    parse();
    return true;
  } catch {
    return false;
  }
};

const changes: Record<string, unknown>[] = [
  {},
  { featured: undefined, sortOrder: undefined },
  { itemId: "agent/gigi" },
  { itemId: "pet/Gigi" },
  { itemId: "pet/" },
  { itemId: `pet/${"a".repeat(120)}` },
  { itemId: `pet/${"a".repeat(121)}` },
  { itemId: "skill/a/b_c-d", kind: "skill" },
  { kind: "theme" },
  { glyph: "" },
  { glyph: "12345678" },
  { glyph: "123456789" },
  { glyph: "\u0007" },
  { accent: "#F3C969" },
  { accent: "#f3c96" },
  { accent: "red" },
  { accent: 7 },
  { featured: false },
  { featured: "yes" },
  { featured: null },
  { sortOrder: 0 },
  { sortOrder: -1 },
  { sortOrder: 1.5 },
  { sortOrder: "1" },
  { needs: [] },
  { needs: ["internet", "runs-scripts"] },
  { needs: Array(20).fill("internet") },
  { needs: Array(21).fill("internet") },
  { needs: [""] },
  { needs: ["x".repeat(128)] },
  { needs: ["x".repeat(129)] },
  { needs: [1] },
  { needs: "Atum Matrix" },
  { needs: '["Atum Matrix"]' },
  { needs: undefined },
  { needs: ["tab\tand\nnewline are allowed"] },
  { needs: ["Atum\u0001"] },
  { title: { en: "Gigi" } },
  { title: { vi: "" } },
  { title: ["Gigi"] },
  { title: null },
  { summary: { vi: "x".repeat(12000) } },
  { summary: { vi: "x".repeat(12001) } },
  { summary: { vi: "ok", en: "" } },
  { summary: { vi: "ok", en: 1 } },
  { description: { vi: "ok", "en-US": "fine", "zh-TW": "也可以" } },
  { description: { vi: "ok", "en-us-x": "bad locale" } },
  { description: { vi: "ok", EN: "bad locale" } },
  {
    description: Object.fromEntries(
      ["vi", "en", "ja", "zh", "ko", "fr", "de", "es", "it", "pt"].map((locale) => [locale, "ok"]),
    ),
  },
  {
    description: Object.fromEntries(
      ["vi", "en", "ja", "zh", "ko", "fr", "de", "es", "it", "pt", "ru"].map((locale) => [locale, "ok"]),
    ),
  },
  { tryPrompt: { vi: "Atum\u0001" } },
  { tryPrompt: { vi: "Atum\u001f" } },
];

test("the shelf publisher accepts exactly the listings the Shell's catalog accepts", () => {
  for (const change of changes) {
    const value = { ...entry(), ...change };
    const shell = accepts(() => storeItem(shellView(value)));
    const publisher = accepts(() => catalogItemParameters(value));
    assert.equal(publisher, shell, `publisher ${publisher} / Shell ${shell} for ${JSON.stringify(change)}`);
    if (publisher)
      assert.doesNotThrow(
        () => storeItem(storedRow(catalogItemParameters(value))),
        `the stored row for ${JSON.stringify(change)} is one the Shell reads`,
      );
  }
});

test("the publisher also refuses what the Shell accepts but the column cannot hold", () => {
  // catalog_item.sort_order is a PostgreSQL integer; storeItem only requires a safe integer.
  const value = { ...entry(), sortOrder: 2_147_483_648 };
  assert.doesNotThrow(() => storeItem(shellView(value)));
  assert.throws(() => catalogItemParameters(value), /sortOrder/);
  assert.doesNotThrow(() => catalogItemParameters({ ...entry(), sortOrder: 2_147_483_647 }));
});

test("the publisher and Shell agree on a free official Hub skill", () => {
  const value = {
    ...entry(),
    itemId: "skill/official/creative/concept-diagrams",
    kind: "skill",
    requires: ["skills.hub.1"],
    install: { source: "hermes_hub", id: "official/creative/concept-diagrams" },
  };
  assert.deepEqual(
    storeItem(storedRow(catalogItemParameters(value))).install,
    value.install,
  );
});
