import { readFileSync } from "node:fs";
import { supportsAppLaunchV2 } from "../src/app-manifest.js";
import { describe, expect, it } from "vitest";

import { REMOTE_APP_MANIFEST_PROFILE, RemoteAppManifestSchema } from "../src/app-manifest.js";

const route = (id: string, session: "required" | "none", placements: Array<"menu" | "composer"> = ["menu"]) => ({
  id,
  label: { vi: id, en: id },
  icon: "book-2",
  path: `/${id}`,
  placements,
  session,
});

const valid: Record<string, any> = {
  profile: "atum.remote-app-manifest/1",
  manifest_version: "1.0.0",
  app: {
    id: "55555555-5555-4555-8555-555555555555",
    slug: "moon",
    app_version_id: "66666666-6666-4666-8666-666666666666",
    name: { vi: "Moon", en: "Moon" },
    icon: { url: "https://moon.example/atum/icon.png", sha256: "a".repeat(64) },
    verified: true,
    availability: "available",
  },
  compatibility: {
    desktop: { minimum: "0.1.0", maximum_exclusive: null },
    provider_protocol_header: "0",
    provider_profiles: ["atum.turn-memory/1"],
  },
  link: { mode: "external_account", state: "linked" },
  agent: {
    mode: "remote_turn",
    profile: "moon-specialist",
    context_profile: "app-thread/1",
    capabilities: ["panel.artifact", "panel.embed", "response.streaming"],
  },
  launch: { profile: "atum.app-launch/1", path: "/atum/launch" },
  routes: [route("chat", "required", ["menu"]), route("readings", "required", ["menu", "composer"]), route("pricing", "none", ["composer"])],
  artifacts: { profile: "atum.resource-ref/0" },
};

describe("remote app manifest", () => {
  it("names its profile", () => {
    expect(REMOTE_APP_MANIFEST_PROFILE).toBe("atum.remote-app-manifest/1");
    expect(valid.profile).toBe(REMOTE_APP_MANIFEST_PROFILE);
  });

  it("carries no origin, secret, or member identity", () => {
    const parsed = RemoteAppManifestSchema.parse(valid);
    const text = JSON.stringify(parsed);
    expect(text).not.toMatch(/web_origin|user_id|email|phone|token|secret/u);
    expect(Object.keys(parsed).sort()).toEqual(["agent", "app", "artifacts", "compatibility", "launch", "link", "manifest_version", "profile", "routes"]);
  });

  it("represents a group-only app without advertising an ordinary Turn profile", () => {
    expect(RemoteAppManifestSchema.safeParse({ ...valid, compatibility: { ...valid.compatibility, provider_profiles: [] } }).success).toBe(true);
  });

  it("requires launch before any route may demand a session", () => {
    expect(RemoteAppManifestSchema.safeParse({ ...valid, launch: null }).success).toBe(false);
    const relaxed = { ...valid, launch: null, routes: valid.routes.map((route: any) => ({ ...route, session: "none" })) };
    expect(RemoteAppManifestSchema.safeParse(relaxed).success).toBe(true);
  });

  it("accepts up to 32 unique routes and rejects the 33rd", () => {
    const routes = Array.from({ length: 32 }, (_, index) => ({ ...valid.routes[0], id: `route-${index}` }));
    expect(RemoteAppManifestSchema.safeParse({ ...valid, routes }).success).toBe(true);
    expect(RemoteAppManifestSchema.safeParse({ ...valid, routes: [...routes, { ...valid.routes[0], id: "route-32" }] }).success).toBe(false);
  });
});


describe("app launch negotiation fixtures", () => {
  interface NegotiationFixture {
    header: string | null;
    profile: string;
    embed: { profile: string; chrome: string } | null;
  }
  const fixtures: NegotiationFixture[] = JSON.parse(readFileSync(new URL("../../../spec/app-launch/negotiation/fixtures.json", import.meta.url), "utf8"));
  it.each(fixtures)("negotiates $header without changing the envelope contract", fixture => {
    const capable = supportsAppLaunchV2(fixture.header);
    const manifest = { ...valid, launch: { profile: capable ? "atum.app-launch/2" : "atum.app-launch/1", path: "/atum/launch/panel" },
      ...(capable ? { embed: { profile: "atum.panel/1", chrome: "host" } } : {}) };
    const parsed = RemoteAppManifestSchema.parse(manifest);
    expect(parsed.launch?.profile).toBe(fixture.profile);
    expect(parsed.embed ?? null).toEqual(fixture.embed);
    expect(Object.keys(parsed.launch!)).toEqual(["profile", "path"]);
    if (!capable) expect(Object.hasOwn(parsed, "embed")).toBe(false);
  });
});
