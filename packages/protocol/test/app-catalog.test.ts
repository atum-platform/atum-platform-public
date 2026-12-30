import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { APP_CATALOG_PROFILE, APP_PUBLIC_URL_PATTERN_SOURCE, APP_WORKSPACE_PROFILE, AppAboutSchema, AppBotSchema, AppCatalogSchema, AppDescriptorSchema, AppPublicUrlSchema, AppWorkspaceSchema, MatrixAppLaunchRequestSchema, appLocalizedCopy } from "../src/app-catalog.js";

const descriptor = {
  app: "river", app_id: "13800000-0000-4000-8000-000000000010", app_version_id: "13800000-0000-4000-8000-000000000011",
  name: { en: "River", vi: "Dòng sông", fr: "Rivière" }, subtitle: null, description: null,
  icon: null, accent: "#1a2b3c", affiliation: "partner", verified: true, availability: "available",
  roster_default: false, roster_order: 0, has_surface: true, supported_modes: [], link: { mode: "external_account", state: "never_linked" },
};
describe("shared app presentation contract", () => {
  it("preserves older descriptors and requires published keys for an active bot", () => {
    expect(AppDescriptorSchema.parse(descriptor).bot).toBeNull();
    const bot = {v: 1, user_id: "@app-moon:atumplatform.com", handle: "moon_bot", display_name: "Moon",
      avatar: {url: "https://api.atumplatform.com/specialists/moon-bot.png", sha256: "a".repeat(64)},
      device_generation: 1, device: null, state: "starting", groups: true, consent: "required",
      disclosure_version: 1, open_route_id: "chat", open_shared_memory: true, purchase_route_id: "chat"};
    expect(AppBotSchema.parse(bot)).toMatchObject({ device: null, transport_mode: "legacy_turn", guest_enabled: false, direct_profile: "atum.turn-memory/1" });
    expect(AppBotSchema.safeParse({...bot, state: "active"}).success).toBe(false);
    const published = {...bot, state: "active", device: {device_id: "ATUM_APP_BOT_MOON_1", ed25519: "A".repeat(43), curve25519: "B".repeat(43)}};
    expect(AppDescriptorSchema.parse({...descriptor, bot: published}).bot).toEqual({
      ...published, transport_mode: "legacy_turn", guest_enabled: false, direct_profile: "atum.turn-memory/1",
    });
    expect(AppBotSchema.safeParse({...published, device: {...published.device, ed25519: "A".repeat(43)+"="}}).success).toBe(false);
  });
  it("carries the signed transport authority and defaults older catalogs to legacy", () => {
    const bot = {v: 1, user_id: "@app-moon:atumplatform.com", handle: "moon_bot", display_name: "Moon",
      avatar: {url: "https://api.atumplatform.com/specialists/moon-bot.png", sha256: "a".repeat(64)},
      device_generation: 1, device: null, state: "paused", groups: false, consent: "required",
      disclosure_version: 1, open_route_id: "chat", open_shared_memory: false, purchase_route_id: "chat"};
    expect(AppBotSchema.parse(bot).transport_mode).toBe("legacy_turn");
    expect(AppBotSchema.parse({ ...bot, transport_mode: "bot_api" }).transport_mode).toBe("bot_api");
    expect(AppBotSchema.safeParse({ ...bot, transport_mode: "future_transport" }).success).toBe(false);
  });
  it("makes guest direct capability explicit and default-dark", () => {
    const legacy = {v: 1, user_id: "@app-moon:atumplatform.com", handle: "moon_bot", display_name: "Moon",
      avatar: {url: "https://api.atumplatform.com/specialists/moon-bot.png", sha256: "a".repeat(64)},
      device_generation: 1, device: null, state: "paused", groups: false, consent: "required",
      disclosure_version: 1, open_route_id: "chat", open_shared_memory: false, purchase_route_id: "chat"};
    expect(AppBotSchema.parse(legacy)).toMatchObject({ guest_enabled: false, direct_profile: "atum.turn-memory/1" });
    expect(AppBotSchema.safeParse({ ...legacy, guest_enabled: true, direct_profile: "atum.turn-memory/2" }).success).toBe(true);
    expect(AppBotSchema.safeParse({ ...legacy, guest_enabled: true }).success).toBe(false);
    expect(AppBotSchema.safeParse({ ...legacy, direct_profile: "atum.turn-memory/2" }).success).toBe(false);
  });
  it("keeps Matrix addressed-only support independent of legacy chat placements", () => {
    expect(AppDescriptorSchema.parse(descriptor).matrix_room_context).toBeNull();
    expect(AppDescriptorSchema.parse({ ...descriptor, matrix_room_context: "addressed_only" }))
      .toMatchObject({ matrix_room_context: "addressed_only", supported_modes: [] });
    expect(AppDescriptorSchema.safeParse({ ...descriptor, matrix_room_context: "shared_group" }).success).toBe(false);
  });
  it("separates verified partner, surface eligibility and default placement", () => {
    const app = AppDescriptorSchema.parse(descriptor);
    expect(app).toMatchObject({ affiliation: "partner", verified: true, has_surface: true, supported_modes: [], roster_default: false });
  });
  it("carries the platform's verification tier, null unless official or verified", () => {
    for (const verification of ["official", "verified"] as const)
      expect(AppDescriptorSchema.parse({ ...descriptor, verification }).verification).toBe(verification);
    expect(AppDescriptorSchema.parse({ ...descriptor, verification: null }).verification).toBeNull();
    // An older producer sends no tier: no mark, never a guess from `verified` or `affiliation`.
    expect(AppDescriptorSchema.parse({ ...descriptor, verified: true, affiliation: "first_party" }).verification).toBeNull();
    for (const verification of ["unverified", "partner", "Official", true, 1, ""])
      expect(AppDescriptorSchema.safeParse({ ...descriptor, verification }).success).toBe(false);
    const catalog = AppCatalogSchema.parse({ profile: APP_CATALOG_PROFILE, apps: [{ ...descriptor, verification: "official" }] });
    expect(catalog.apps[0]!.verification).toBe("official");
  });
  it("keeps the tier beside the manifest without making it part of the manifest agreement", () => {
    const parsed = AppDescriptorSchema.parse({ ...descriptor, verification: "official" });
    const manifest = {
      profile: "atum.remote-app-manifest/1", manifest_version: "1.0.0",
      app: { id: parsed.app_id, slug: parsed.app, app_version_id: parsed.app_version_id, name: { vi: "Dòng sông", en: "River" },
        icon: null, verified: parsed.verified, availability: parsed.availability },
      compatibility: { desktop: { minimum: "0.0.0", maximum_exclusive: null }, provider_protocol_header: "0", provider_profiles: [] },
      link: parsed.link, agent: { mode: "remote_turn", profile: "river", context_profile: "app-thread/1", capabilities: [] },
      launch: null, routes: [], artifacts: { profile: "atum.resource-ref/0" },
    };
    const workspace = { profile: APP_WORKSPACE_PROFILE, descriptor: parsed, manifest, web_origin: "https://river.example", network_origins: [] };
    expect(AppWorkspaceSchema.parse(workspace).descriptor.verification).toBe("official");
    expect(AppWorkspaceSchema.parse({ ...workspace, descriptor: { ...parsed, verification: null } }).descriptor.verification).toBeNull();
  });
  it("accepts an optional closed roster state and strips unknown presentation", () => {
    // Absent is the legacy/available presentation: older producers stay byte-compatible.
    expect(AppDescriptorSchema.parse(descriptor)).not.toHaveProperty("roster_state");
    for (const roster_state of ["available", "coming_soon"] as const)
      expect(AppDescriptorSchema.parse({ ...descriptor, roster_state }).roster_state).toBe(roster_state);
    // A future/unknown value is drift, never guessed into a presentation.
    for (const roster_state of ["hidden", "Coming_Soon", "", null, true, 1])
      expect(AppDescriptorSchema.safeParse({ ...descriptor, roster_state }).success).toBe(false);
    expect(AppDescriptorSchema.parse({ ...descriptor, roster_state: "coming_soon", future_roster: "ignored" }))
      .toMatchObject({ roster_state: "coming_soon" });
    expect(AppDescriptorSchema.parse({ ...descriptor, roster_state: "coming_soon", future_roster: "ignored" }))
      .not.toHaveProperty("future_roster");
  });
  it("keeps roster presentation out of executable authority", () => {
    const coming = AppDescriptorSchema.parse({ ...descriptor, availability: "unavailable", roster_state: "coming_soon" });
    expect(coming).toMatchObject({ availability: "unavailable", roster_state: "coming_soon", bot: null, link: { mode: "external_account" } });
    // The state says nothing about launch or consent, and the catalog still validates.
    expect(AppCatalogSchema.safeParse({ profile: APP_CATALOG_PROFILE, apps: [coming] }).success).toBe(true);
  });
  it("recognizes the profile before optional presentation fields", () => {
    expect(AppCatalogSchema.safeParse({ profile: "atum.app-catalog/2", apps: [descriptor] }).success).toBe(false);
    expect(AppCatalogSchema.parse({ profile: APP_CATALOG_PROFILE, apps: [{ ...descriptor, future_copy: "ignored", affiliation: "future" }] }).apps[0])
      .toMatchObject({ affiliation: "future" });
    expect(AppDescriptorSchema.parse({ ...descriptor, future_copy: "ignored" })).not.toHaveProperty("future_copy");
  });
  it("uses requested locale, then English, then explicit slug/empty fallback", () => {
    expect(appLocalizedCopy(descriptor.name, "fr", "river")).toBe("Rivière");
    expect(appLocalizedCopy(descriptor.name, "de", "river")).toBe("River");
    expect(appLocalizedCopy({}, "en", "river")).toBe("river");
    expect(appLocalizedCopy(null, "en")).toBe("");
  });
  it("rejects malformed authority, unsafe accents, duplicate identities and ambiguous link facts", () => {
    for (const fields of [{ app_id: "river" }, { verified: "true" }, { accent: "red;display:none" }, { link: { mode: "none", state: "linked" } }, { name: { en: "" } }])
      expect(AppDescriptorSchema.safeParse({ ...descriptor, ...fields }).success).toBe(false);
    expect(AppCatalogSchema.safeParse({ profile: APP_CATALOG_PROFILE, apps: [descriptor, descriptor] }).success).toBe(false);
  });
  it("launch intent binds a version and route, not caller-selected authority", () => {
    const request = { app_version_id: descriptor.app_version_id, route_id: "home" };
    expect(MatrixAppLaunchRequestSchema.parse(request)).toEqual(request);
    for (const input of [{ route_id: "home" }, { ...request, principal: "someone" }, { ...request, route_id: "https://evil.test" }])
      expect(MatrixAppLaunchRequestSchema.safeParse(input).success).toBe(false);
  });

  it("accepts optional About fields on catalog descriptors while keeping older catalogs unchanged", () => {
    const legacy = AppDescriptorSchema.parse(descriptor);
    for (const key of ["developer_name", "website_url", "privacy_url", "terms_url", "support_url"]) {
      expect(legacy).not.toHaveProperty(key);
    }
    const about = {
      developer_name: "River Studio",
      website_url: "https://river.example/",
      privacy_url: "https://river.example/legal/privacy",
      terms_url: "https://river.example/legal/terms",
      support_url: "https://support.river.example/help",
    };
    const parsed = AppDescriptorSchema.parse({ ...descriptor, ...about });
    expect(parsed).toMatchObject(about);
    expect(AppAboutSchema.parse(about)).toEqual(about);
    expect(AppAboutSchema.safeParse({}).success).toBe(false);
    expect(AppAboutSchema.safeParse({ developer_name: "   " }).success).toBe(false);
    expect(AppAboutSchema.safeParse({ developer_name: "a".repeat(121) }).success).toBe(false);
    expect(AppAboutSchema.safeParse({ ...about, support_email: "help@river.example" }).success).toBe(false);
    expect(AppDescriptorSchema.safeParse({ ...descriptor, terms_url: "http://river.example/terms" }).success).toBe(false);
  });

  it("validates every frozen public-URL vector against AppPublicUrlSchema and the frozen pack pattern as one rule", () => {
    const contract = JSON.parse(
      readFileSync(new URL("../../../spec/app-catalog/v1.2/contract.json", import.meta.url), "utf8"),
    ) as { types: { app_public_url: { min: number; max: number; pattern: string } } };
    const packRule = contract.types.app_public_url;
    expect(packRule.pattern).toBe(APP_PUBLIC_URL_PATTERN_SOURCE);
    const packRegex = new RegExp(`^(?:${packRule.pattern})$`, "u");
    const matchesPackRule = (url: string) =>
      url.length >= packRule.min && url.length <= packRule.max && packRegex.test(url);

    const vectors = JSON.parse(
      readFileSync(new URL("../../../spec/app-catalog/v1.2/fixtures/public-urls.json", import.meta.url), "utf8"),
    ) as { profile: string; accept: string[]; reject: string[] };
    expect(vectors.profile).toBe("atum.app-public-url-vectors/1");
    expect(vectors.accept).toContain("https://example.9legal/privacy");
    expect(vectors.reject).toContain("https://example.com:65536/privacy");
    expect(vectors.reject).toContain("https://example.com/../privacy");
    for (const url of vectors.accept) {
      expect(AppPublicUrlSchema.safeParse(url).success, `schema expected accept: ${url}`).toBe(true);
      expect(matchesPackRule(url), `pack pattern expected accept: ${url}`).toBe(true);
    }
    for (const url of vectors.reject) {
      expect(AppPublicUrlSchema.safeParse(url).success, `schema expected reject: ${JSON.stringify(url)}`).toBe(false);
      expect(matchesPackRule(url), `pack pattern expected reject: ${JSON.stringify(url)}`).toBe(false);
    }
  });
});
