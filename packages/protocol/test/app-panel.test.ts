import { readFileSync, existsSync } from "node:fs";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { expect, it } from "vitest";
import { AppPanelSchema, appPanelSchemaForRoutes, APP_PANEL_GLYPHS } from "../src/index.js";
import type { RemoteAppRoute } from "../src/app-manifest.js";
const root = new URL("../../../spec/app-panel/v1/", import.meta.url);
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}.json`, root), "utf8"));
const routes = ["library", "readings", "top-up", "chat"].map(id => ({ id, label: { vi: id, en: id }, icon: "article", path: `/${id}`,
  placements: id === "top-up" ? ["composer"] : ["menu"], session: "none" })) as RemoteAppRoute[];
for (const name of ["valid", "unknown-route", "composer-only-route", "duplicate", "default-not-in-pages", "bad-glyph"]) {
  it(`validates the ${name} fixture against declared routes`, () => {
    if (["unknown-route", "composer-only-route"].includes(name)) expect(AppPanelSchema.safeParse(fixture(name)).success).toBe(true);
    expect(appPanelSchemaForRoutes(routes, "chat").safeParse(fixture(name)).success).toBe(name === "valid");
  });
}
it("rejects unknown producer fields and the room's chat default", () => {
  expect(AppPanelSchema.safeParse({ ...fixture("valid"), layout: "sidebar" }).success).toBe(false);
  expect(appPanelSchemaForRoutes(routes, "chat").safeParse({ profile: "atum.app-panel/1", default_page: "chat",
    pages: [{ route_id: "chat", glyph: "chat-circle" }] }).success).toBe(false);
});
it("enforces page and localized tag limits", () => {
  for (const tag of [{ vi: "😀", en: "Beta" }, { vi: "Beta", en: "longer than ten" }, { vi: "", en: "Beta" }, { vi: "Beta", en: "Beta", extra: "x" }])
    expect(AppPanelSchema.safeParse({ profile: "atum.app-panel/1", pages: [{ route_id: "library", glyph: "article", tag }] }).success).toBe(false);
  expect(AppPanelSchema.safeParse({ profile: "atum.app-panel/1", pages: [] }).success).toBe(false);
  expect(AppPanelSchema.safeParse({ profile: "atum.app-panel/1", pages: Array.from({ length: 13 }, (_, i) => ({ route_id: `page-${i}`, glyph: "article" })) }).success).toBe(false);
});
it("every curated glyph has Light and Fill in pinned Phosphor core", () => {
  const require = createRequire(import.meta.url);
  // The package's "exports" does not expose ./package.json: resolve its entry and walk up to the package root.
  const packageRoot = (entry: string) => {
    let dir = resolve(entry, "..");
    while (!existsSync(resolve(dir, "package.json")) || JSON.parse(readFileSync(resolve(dir, "package.json"), "utf8")).name !== "@phosphor-icons/core") {
      const parent = resolve(dir, "..");
      if (parent === dir) throw new Error("@phosphor-icons/core package root not found");
      dir = parent;
    }
    return dir;
  };
  const core = process.env.PHOSPHOR_CORE_ROOT ?? packageRoot(require.resolve("@phosphor-icons/core"));
  const spec = JSON.parse(readFileSync(new URL("glyphs.json", root), "utf8"));
  expect(JSON.parse(readFileSync(resolve(core, "package.json"), "utf8")).version).toBe(spec.phosphor_core);
  expect(new Set(APP_PANEL_GLYPHS)).toEqual(new Set(spec.names));
  for (const glyph of APP_PANEL_GLYPHS) for (const weight of spec.weights)
    expect(existsSync(resolve(core, `assets/${weight}/${glyph}-${weight}.svg`)), `${glyph} ${weight}`).toBe(true);
  const sql = readFileSync(new URL("../../../supabase/migrations/0415_app_panel.sql", import.meta.url), "utf8");
  const sqlGlyphArray = sql.match(/page->>'glyph' = any\(array\[([^\]]+)\]/u);
  expect(sqlGlyphArray).not.toBeNull();
  const sqlGlyphs = [...sqlGlyphArray![1]!.matchAll(/'([^']+)'/gu)].map(match => match[1]!);
  expect(new Set(sqlGlyphs)).toEqual(new Set(spec.names));
  expect(new Set(sqlGlyphs)).toEqual(new Set(APP_PANEL_GLYPHS));
});
