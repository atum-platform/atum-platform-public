// @vitest-environment node
/**
 * Plug-and-play Wave B, slice B0: the G8, G9 and glyph admission checks moved
 * from `app-registration.ts` to `app-registry-admission.ts`.
 *
 * The expected values below were captured from `app-registration.ts` as it was
 * before the move (`origin/main` f9831ef2f) and are asserted against both
 * import paths, so a behaviour change in either fails here.
 */
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import * as registration from "../app-registration";
import * as admission from "../app-registry-admission";
import type { AppRegistration } from "../app-registration";

const implementations = [
  ["app-registration.ts (public exports)", registration],
  ["app-registry-admission.ts", admission],
] as const;

const bundled = registration.appRegistrations({});
const withSurface = bundled.find(entry => entry.surface?.chat_chips === true)!;
const moon = bundled.find(entry => entry.specialist.id === "moon")!;

function withSpecialist(entry: AppRegistration, patch: Record<string, unknown>, drop: string[] = []): AppRegistration {
  const specialist: Record<string, unknown> = { ...entry.specialist, ...patch };
  for (const key of drop) delete specialist[key];
  return { ...entry, specialist } as unknown as AppRegistration;
}

describe("app-registration.ts keeps its public surface", () => {
  it("exports exactly the names it exported before the move", () => {
    expect(Object.keys(registration).sort()).toEqual([
      "AppRegistrationSchema",
      "I1A_SPECIALIST_CONFIG_FIELDS",
      "IOS_COMMERCE_ROUTE_IDS",
      "appRegistrationDigest",
      "appRegistrationGlyphIssues",
      "appRegistrations",
      "configuredAppRegistration",
      "configuredStagedAppRegistration",
      "hasAppRegistrationsOverride",
      "isIosCommerceRoute",
      "parseStagedAppRegistrations",
      "resolveAppRegistration",
      "stagedAppRegistrations",
      "stagedSpecialistConfigDiffs",
      "validateCompleteBundledRegistrations",
      "validateStagedAppRegistrations",
    ]);
  });

  it("re-exports the admission functions themselves, not copies", () => {
    expect(registration.appRegistrationGlyphIssues).toBe(admission.appRegistrationGlyphIssues);
    expect(registration.stagedSpecialistConfigDiffs).toBe(admission.stagedSpecialistConfigDiffs);
    expect(registration.I1A_SPECIALIST_CONFIG_FIELDS).toBe(admission.I1A_SPECIALIST_CONFIG_FIELDS);
  });
});

describe.each(implementations)("G9 specialist config parity via %s", (_name, impl) => {
  it("pins the thirteen fields I1A-pinned config.ts reads", () => {
    expect([...impl.I1A_SPECIALIST_CONFIG_FIELDS]).toEqual([
      "id", "name", "subtitle", "status", "accent", "verified", "rosterOrder", "avatar", "avatarSrc",
      "intake", "protocolCapabilities", "sharedMemoryCategories", "bio",
    ]);
    expect(Object.isFrozen(impl.I1A_SPECIALIST_CONFIG_FIELDS)).toBe(true);
  });

  it("reports no difference for every bundled entry against itself and against a deep copy", () => {
    for (const entry of bundled) {
      expect(impl.stagedSpecialistConfigDiffs(entry, entry)).toEqual([]);
      expect(impl.stagedSpecialistConfigDiffs(entry, structuredClone(entry))).toEqual([]);
    }
  });

  it("ignores every field outside specialist", () => {
    const changed = { ...moon, connection: null, surface: null, history: null } as unknown as AppRegistration;
    expect(impl.stagedSpecialistConfigDiffs(moon, changed)).toEqual([]);
  });

  it.each([
    ["a changed scalar", { name: `${moon.specialist.name}!` }, [], ["specialist.name"]],
    ["a changed boolean", { verified: !moon.specialist.verified }, [], ["specialist.verified"]],
    ["a changed number", { rosterOrder: moon.specialist.rosterOrder + 1 }, [], ["specialist.rosterOrder"]],
    ["null in place of a value", { subtitle: null }, [], moon.specialist.subtitle === null ? [] : ["specialist.subtitle"]],
    ["a reordered array", { protocolCapabilities: [...moon.specialist.protocolCapabilities].reverse() }, [],
      moon.specialist.protocolCapabilities.length > 1 ? ["specialist.protocolCapabilities"] : []],
    ["an appended array member", { sharedMemoryCategories: [...moon.specialist.sharedMemoryCategories, "preferences"] }, [],
      ["specialist.sharedMemoryCategories"]],
    ["several fields, in field order", { status: "coming_soon", id: "other", accent: "#000000" }, [],
      ["specialist.id", "specialist.status", "specialist.accent"]],
    ["an unknown extra key", { extra: 1 }, [], ["specialist.extra"]],
    ["a removed key", {}, ["name"], ["specialist.name"]],
  ] as const)("reports %s", (_case, patch, drop, expected) => {
    expect(impl.stagedSpecialistConfigDiffs(moon, withSpecialist(moon, patch, [...drop]))).toEqual(expected);
  });

  it("distinguishes an omitted key from an explicit undefined and from null", () => {
    const omitted = withSpecialist(moon, {}, ["avatarSrc"]);
    const undefinedValue = withSpecialist(moon, { avatarSrc: undefined });
    const nullValue = withSpecialist(moon, { avatarSrc: null });
    expect(impl.stagedSpecialistConfigDiffs(omitted, undefinedValue)).toEqual(["specialist.avatarSrc"]);
    expect(impl.stagedSpecialistConfigDiffs(undefinedValue, omitted)).toEqual(["specialist.avatarSrc"]);
    expect(impl.stagedSpecialistConfigDiffs(undefinedValue, nullValue)).toEqual(["specialist.avatarSrc"]);
    expect(impl.stagedSpecialistConfigDiffs(undefinedValue, withSpecialist(moon, { avatarSrc: undefined }))).toEqual([]);
    expect(impl.stagedSpecialistConfigDiffs(omitted, withSpecialist(moon, {}, ["avatarSrc"]))).toEqual([]);
  });

  it("compares strings by exact code units, so NFC and NFD differ", () => {
    const nfc = withSpecialist(moon, { name: "Trợ lý" });
    const nfd = withSpecialist(moon, { name: "Trợ lý".normalize("NFD") });
    expect("Trợ lý".normalize("NFD")).not.toBe("Trợ lý");
    expect(impl.stagedSpecialistConfigDiffs(nfc, nfd)).toEqual(["specialist.name"]);
  });

  it("compares nested objects deeply, including nested key presence and undefined", () => {
    const base = withSpecialist(moon, { intake: { fields: [{ name: "dob", type: "date" }] } });
    const sameShape = withSpecialist(moon, { intake: { fields: [{ name: "dob", type: "date" }] } });
    const extraNested = withSpecialist(moon, { intake: { fields: [{ name: "dob", type: "date", options: undefined }] } });
    const changedNested = withSpecialist(moon, { intake: { fields: [{ name: "dob", type: "text" }] } });
    const arrayForObject = withSpecialist(moon, { intake: [] });
    expect(impl.stagedSpecialistConfigDiffs(base, sameShape)).toEqual([]);
    expect(impl.stagedSpecialistConfigDiffs(base, extraNested)).toEqual(["specialist.intake"]);
    expect(impl.stagedSpecialistConfigDiffs(base, changedNested)).toEqual(["specialist.intake"]);
    expect(impl.stagedSpecialistConfigDiffs(base, arrayForObject)).toEqual(["specialist.intake"]);
  });
});

describe.each(implementations)("glyph vocabulary via %s", (_name, impl) => {
  it("accepts every bundled entry and an entry with no surface", () => {
    expect(bundled.flatMap(entry => impl.appRegistrationGlyphIssues(entry))).toEqual([]);
    expect(impl.appRegistrationGlyphIssues({ ...withSurface, surface: null })).toEqual([]);
  });

  it("names the app, the path and the reason for an excluded and an unknown glyph", () => {
    const surface = withSurface.surface!;
    const entry: AppRegistration = {
      ...withSurface,
      surface: {
        ...surface,
        panel_menu: [{ ...surface.panel_menu[0]!, icon: "gift" }, ...surface.panel_menu.slice(1)],
        composer_actions: [{ ...surface.composer_actions[0]!, icon: "not-a-glyph" }, ...surface.composer_actions.slice(1)],
      },
    };
    expect(withSurface.specialist.id).toBe("moon");
    expect(impl.appRegistrationGlyphIssues(entry)).toEqual([
      "moon: surface.panel_menu.chat.icon \"gift\" is excluded from the iOS binary for App Review",
      "moon: surface.composer_actions.readings.icon \"not-a-glyph\" is not in the shared glyph vocabulary",
    ]);
  });
});

describe("G8 private agent sources", () => {
  it.each([
    ["an own key with sources", { agentSources: [{}] }, true],
    ["an own key with an empty array", { agentSources: [] }, true],
    ["an own key set to undefined", { agentSources: undefined }, true],
    ["an own key set to null", { agentSources: null }, true],
    ["no key", { appId: "x" }, false],
    ["an inherited key", Object.create({ agentSources: [] }), false],
    ["an array", [{ agentSources: [] }], false],
    ["null", null, false],
    ["undefined", undefined, false],
    ["a string", "agentSources", false],
  ])("%s", (_case, raw, expected) => {
    expect(admission.hasPrivateAgentSources(raw)).toBe(expected);
  });

  it("is the staged validator's G8 refusal, with its message unchanged", () => {
    const { agentSources: _private, ...publicMoon } = moon;
    const staged = { ...publicMoon, presentation: { ...publicMoon.presentation, roster_default: true } };
    const refused = registration.validateStagedAppRegistrations(bundled, [{ ...staged, agentSources: [] }]);
    expect(refused).toEqual({
      entries: [],
      issues: [{
        slug: "moon",
        code: "staged_agent_sources_forbidden",
        message: "moon: staged registrations must not include private agentSources (Guardrail G8)",
      }],
    });
    // G8 is decided on the raw value, before the schema: an unparsable entry that carries the key is still G8.
    expect(registration.validateStagedAppRegistrations(bundled, [{ specialist: { id: "moon" }, agentSources: 1 }]).issues)
      .toEqual([expect.objectContaining({ slug: "moon", code: "staged_agent_sources_forbidden" })]);
  });
});

describe("G9 through the staged validator", () => {
  it("keeps the refusal code and message", () => {
    const { agentSources: _private, ...publicMoon } = moon;
    const staged = withSpecialist(publicMoon as AppRegistration, { name: `${moon.specialist.name} 2`, verified: !moon.specialist.verified });
    expect(registration.validateStagedAppRegistrations(bundled, [staged])).toEqual({
      entries: [],
      issues: [{
        slug: "moon",
        code: "staged_specialist_config_mismatch",
        message: "moon: staged entry differs from active entry on I1A-pinned specialist config fields "
          + "(specialist.name, specialist.verified); promote via a separately reviewed lock change, not P3 staging (Guardrail G9)",
      }],
    });
  });
});

describe("appRegistryAdmissionIssues", () => {
  const { agentSources: _private, ...publicMoonFields } = moon;
  const publicMoon = publicMoonFields as AppRegistration;

  it("admits each bundled public projection against its own bundled entry", () => {
    for (const entry of bundled) {
      const { agentSources: _sources, ...projection } = entry;
      expect(admission.appRegistryAdmissionIssues({ raw: projection, entry: projection as AppRegistration, bundled: entry }))
        .toEqual([]);
    }
  });

  it("refuses a document that carries agentSources", () => {
    expect(admission.appRegistryAdmissionIssues({ raw: { ...publicMoon, agentSources: [] }, entry: publicMoon, bundled: moon }))
      .toEqual([{
        code: "agent_sources_forbidden",
        message: "moon: a registry document must not include private agentSources (Guardrail G8)",
      }]);
  });

  it("holds a legacy slug to its bundled specialist block and leaves a database-only app free", () => {
    const changed = withSpecialist(publicMoon, { accent: "#123456" });
    expect(admission.appRegistryAdmissionIssues({ raw: changed, entry: changed, bundled: moon })).toEqual([{
      code: "specialist_config_mismatch",
      message: "moon: document differs from the bundled entry on I1A-pinned specialist config fields (specialist.accent) (Guardrail G9)",
    }]);
    expect(admission.appRegistryAdmissionIssues({ raw: changed, entry: changed, bundled: null })).toEqual([]);
  });

  it("reports every failing check, in G8, G9, glyph order", () => {
    const surface = withSurface.surface!;
    const { agentSources: _sources, ...projection } = withSurface;
    const entry = withSpecialist({
      ...projection,
      surface: { ...surface, panel_menu: [{ ...surface.panel_menu[0]!, icon: "not-a-glyph" }, ...surface.panel_menu.slice(1)] },
    } as AppRegistration, { verified: !withSurface.specialist.verified });
    const issues = admission.appRegistryAdmissionIssues({ raw: { ...entry, agentSources: [] }, entry, bundled: withSurface });
    expect(issues.map(issue => issue.code)).toEqual(["agent_sources_forbidden", "specialist_config_mismatch", "glyph_invalid"]);
    expect(issues[2]!.message).toBe(admission.appRegistrationGlyphIssues(entry)[0]);
  });
});
