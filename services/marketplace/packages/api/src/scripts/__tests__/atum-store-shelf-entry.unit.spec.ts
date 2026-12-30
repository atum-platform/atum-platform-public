import { prepareValue } from "pg/lib/utils";
import {
  catalogItemParameters,
  catalogNeedsParameter,
} from "../atum-store-shelf-entry";
import { isFreeHubInstallListing } from "../publish-atum-store-shelf";

// What node-postgres actually sends for the parameter must be JSON that parses back to the
// listed needs: a bare array is sent as a PostgreSQL array literal, which jsonb rejects.
describe("catalog needs parameter", () => {
  it("reaches PostgreSQL as the JSON array it lists", () => {
    for (const needs of [["Atum Matrix"], [], ["internet", "Trình duyệt"]]) {
      const sent = prepareValue(catalogNeedsParameter(needs));
      expect(typeof sent).toBe("string");
      expect(JSON.parse(sent as string)).toEqual(needs);
    }
  });

  it("refuses needs the Shell's catalog projection would drop", () => {
    for (const needs of [
      undefined,
      "Atum Matrix",
      '["Atum Matrix"]',
      [""],
      [1],
      Array(21).fill("internet"),
      ["x".repeat(129)],
      ["Atum\u0001"],
    ])
      expect(() => catalogNeedsParameter(needs)).toThrow(
        "catalog needs must be at most 20 non-empty strings",
      );
  });
});

describe("free Hermes Hub listings", () => {
  const hub = () => ({
    kind: "skill" as const,
    requires: ["skills.hub.1"],
    install: { source: "hermes_hub" as const, id: "official/creative/concept-diagrams" },
  });

  it("has no offer and exactly the Hub capability", () => {
    expect(isFreeHubInstallListing(hub())).toBe(true);
    expect(isFreeHubInstallListing({ ...hub(), offer: null })).toBe(true);
    expect(() => isFreeHubInstallListing({ ...hub(), offer: {} as any })).toThrow(/must not carry an offer/);
    expect(() => isFreeHubInstallListing({ ...hub(), requires: [] })).toThrow(/requires skills.hub.1/);
    expect(() => isFreeHubInstallListing({ ...hub(), requires: ["skills.hub.1", "skills.prefix.1"] })).toThrow(/may require only/);
    expect(() => isFreeHubInstallListing({ ...hub(), kind: "agent" })).toThrow(/only skills/);
  });
});

const listing = () => ({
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
  offer: { id: "not checked here" },
});

describe("catalog item parameters", () => {
  it("binds the listing columns in INSERT order, needs as JSON text", () => {
    const entry = listing();
    expect(catalogItemParameters(entry)).toEqual([
      "pet/gigi",
      "pet",
      entry.title,
      entry.summary,
      entry.description,
      entry.tryPrompt,
      '["Atum Matrix"]',
      "🐾",
      "#f3c969",
      true,
      100,
      "[]",
      null,
      '["personal"]',
    ]);
  });

  it("writes featured false and sortOrder 0 when the manifest omits them", () => {
    const { featured: _featured, sortOrder: _sortOrder, ...entry } = listing();
    const parameters = catalogItemParameters(entry);
    expect(parameters[9]).toBe(false);
    expect(parameters[10]).toBe(0);
  });

  it("refuses, before any write, a listing the Shell's catalog projection would refuse", () => {
    const changes: Record<string, unknown>[] = [
      { itemId: "agent/gigi" },
      { itemId: "pet/Gigi" },
      { kind: "theme" },
      { glyph: "123456789" },
      { glyph: "" },
      { accent: "#f3c96" },
      { accent: "red" },
      { featured: "yes" },
      { sortOrder: -1 },
      { sortOrder: 1.5 },
      { sortOrder: 2_147_483_648 },
      { title: { en: "Gigi" } },
      { summary: { vi: "x".repeat(12001) } },
      { description: { vi: "ok", "en-us-x": "bad locale" } },
      { tryPrompt: { vi: "Atum\u0001" } },
      { title: ["Gigi"] },
      { needs: '["Atum Matrix"]' },
      { requires: ["not a capability"] },
      { install: { source: "hermes_hub", id: "not-official" } },
      { install: { source: "not_hub", id: "official/creative/concept-diagrams" } },
    ];
    for (const change of changes)
      expect(() => catalogItemParameters({ ...listing(), ...change })).toThrow(
        /^catalog /,
      );
    expect(() => catalogItemParameters(null)).toThrow(/^catalog /);
  });

  it("binds an official Hub install only for its matching gated skill", () => {
    const entry = {
      ...listing(),
      itemId: "skill/official/creative/concept-diagrams",
      kind: "skill" as const,
      requires: ["skills.hub.1"],
      install: { source: "hermes_hub" as const, id: "official/creative/concept-diagrams" },
    };
    const parameters = catalogItemParameters(entry);
    expect(parameters[11]).toBe('["skills.hub.1"]');
    expect(parameters[12]).toBe('{"source":"hermes_hub","id":"official/creative/concept-diagrams"}');
  });
});


describe("catalog audiences", () => {
  it("defaults old manifests to personal and preserves explicit company", () => {
    expect(catalogItemParameters(listing())[13]).toBe('["personal"]');
    expect(catalogItemParameters({...listing(), audiences:["company"]})[13]).toBe('["company"]');
  });
  it("refuses malformed or ambiguous audience input before writing", () => {
    for (const audiences of [null, [], "company", ["public"], ["company","company"]])
      expect(() => catalogItemParameters({...listing(), audiences})).toThrow(/audiences/);
  });
});
