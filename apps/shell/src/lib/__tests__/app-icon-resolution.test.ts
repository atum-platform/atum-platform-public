// @vitest-environment node
import { createHash } from "node:crypto";
import { mkdtempSync, mkdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import sharp from "sharp";
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
const fixture = vi.hoisted(() => ({ avatarSrc: undefined as string | undefined }));
vi.mock("@/lib/app-registration", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-registration")>("@/lib/app-registration"),
  resolveAppRegistration: async (slug: string) => {
    const resolved = (await import("@/lib/__tests__/registration-fixture")).registrationFixture(slug);
    if (resolved.status === "ready" && fixture.avatarSrc !== undefined) resolved.specialist.avatarSrc = fixture.avatarSrc;
    return resolved;
  },
}));
vi.mock("@/lib/app-link-state", () => ({ readAppLinkState: async () => ({ state: "linked" }) }));

import { MatrixAuthorityError } from "@/lib/matrix-authority";
import { lookAssetPathDigest, publishedBot } from "@/lib/app-bots/user";
import {
  bundledAppIcon,
  readPublishedAppIcons,
  resetAppManifestIconCache,
  resolveAppCatalogEntry,
  resolveAppIcon,
  resolveAppManifest,
  type PublishedAppIcons,
} from "@/lib/app-manifest";
import { configuredAppRegistration } from "@/lib/app-registration";
import { serveLookAsset } from "@/lib/look-packs/http";
import { canonicalAppIcon } from "@/lib/look-packs/pipeline";

const PRODUCTION = "https://api.atumplatform.com";
const NONPRODUCTION = "https://atum-shell-nonprod.example";
const ORIGINS = [PRODUCTION, NONPRODUCTION] as const;
const moon = configuredAppRegistration("moon", {})!;
const moonAppId = moon.appId;
const otherAppId = "00000000-0000-4000-8000-00000000beef";
const bundledPath = moon.specialist.avatarSrc!;
const digestA = "a".repeat(64);
const lookPath = (digest: string) => `/api/matrix/v1/look-assets/${digest}`;
const sha256 = (bytes: Uint8Array) => createHash("sha256").update(bytes).digest("hex");

function publicDirectory(bytes = Buffer.from("moon-avatar-bytes")) {
  const directory = mkdtempSync(join(tmpdir(), "atum-icon-resolution-"));
  mkdirSync(join(directory, "specialists"), { recursive: true });
  writeFileSync(join(directory, "specialists", basename(bundledPath)), bytes);
  return directory;
}

type Row = { sha256: string; mime: string; bytes: number; approvals: { publisher_kind: string; app_id: string | null }[] };
const row = (digest: string, appId: string | null = moonAppId, extra: Partial<Row> = {}): Row => ({
  sha256: digest, mime: "image/png", bytes: 4_096,
  approvals: appId === null ? [] : [{ publisher_kind: "app", app_id: appId }], ...extra,
});
const ready = (...rows: Row[]): PublishedAppIcons => ({ status: "ready", assets: new Map(rows.map(entry => [entry.sha256, {
  mime: entry.mime, bytes: entry.bytes,
  approvedAppIds: new Set(entry.approvals.flatMap(approval => approval.publisher_kind === "app" && approval.app_id ? [approval.app_id] : [])),
}])) });

/** A service whose `look_assets_exist` answers from `rows`; every other read returns no row, as the icon tests do. */
function service(lookAssetsExist: (digests: string[]) => { data: unknown; error: unknown } | Promise<never>) {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const client = {
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        calls.push({ name, args });
        return name === "look_assets_exist" ? lookAssetsExist(args.p_sha256 as string[]) : { data: null, error: null };
      },
    }),
  };
  return { client: client as never, calls, iconReads: () => calls.filter(call => call.name === "look_assets_exist") };
}

const icon = (avatarSrc: string | null | undefined, published?: PublishedAppIcons, appId = moonAppId,
  origin: string = PRODUCTION, directory = publicDirectory()) =>
  resolveAppIcon({ app: "moon", appId, avatarSrc, publicOrigin: origin, publicDirectory: directory, published });

beforeEach(() => { resetAppManifestIconCache(); fixture.avatarSrc = undefined; });

describe("resolveAppIcon", () => {
  it("resolves a bundled path exactly as bundledAppIcon does, with no publication metadata", () => {
    const directory = publicDirectory();
    for (const origin of ORIGINS) {
      const resolved = icon(bundledPath, undefined, moonAppId, origin, directory);
      expect(resolved).toEqual(bundledAppIcon(bundledPath, origin, directory));
      expect(resolved).toEqual({ url: `${origin}${bundledPath}`, sha256: sha256(Buffer.from("moon-avatar-bytes")) });
    }
    expect(icon(null)).toBeNull();
    expect(icon(undefined)).toBeNull();
    expect(icon("/specialists/absent.png")).toBeNull();
    // Publication metadata never makes a bundled path resolve differently.
    expect(icon(bundledPath, { status: "unavailable" }, moonAppId, PRODUCTION, directory))
      .toEqual(bundledAppIcon(bundledPath, PRODUCTION, directory));
  });

  it("resolves a published, approved content-addressed icon on the request's public origin", () => {
    for (const origin of ORIGINS) {
      expect(icon(lookPath(digestA), ready(row(digestA)), moonAppId, origin))
        .toEqual({ url: `${origin}/api/matrix/v1/look-assets/${digestA}`, sha256: digestA });
    }
  });

  it("returns null with one log line per state for a digest that is not published for this app", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const cases: [string, PublishedAppIcons | undefined, string][] = [
      ["missing", ready(), "icon_omitted"],
      ["unapproved", ready(row(digestA, null)), "icon_omitted"],
      ["unapproved", ready(row(digestA, otherAppId)), "icon_omitted"],
      ["not_png", ready(row(digestA, moonAppId, { mime: "image/webp" })), "icon_omitted"],
      ["not_png", ready(row(digestA, moonAppId, { mime: "image/svg+xml" })), "icon_omitted"],
      ["over_budget", ready(row(digestA, moonAppId, { bytes: 131_073 })), "icon_omitted"],
      ["over_budget", ready(row(digestA, moonAppId, { bytes: 0 })), "icon_omitted"],
      ["", { status: "unavailable" }, "icon_metadata_unavailable"],
      ["", undefined, "icon_metadata_unavailable"],
    ];
    for (const [reason, published, state] of cases) {
      resetAppManifestIconCache();
      warn.mockClear();
      expect(icon(lookPath(digestA), published), `${state} ${reason}`).toBeNull();
      expect(icon(lookPath(digestA), published), `${state} ${reason}`).toBeNull();
      expect(warn.mock.calls.map(call => call[0])).toEqual([
        `[app-icon] ${state} sha256=${digestA}${reason ? ` reason=${reason}` : ""} app=moon`]);
    }
    // The byte budget is inclusive, and a served icon clears the state so a later failure is logged again.
    warn.mockClear();
    expect(icon(lookPath(digestA), ready(row(digestA, moonAppId, { bytes: 131_072 })))).not.toBeNull();
    expect(icon(lookPath(digestA), ready())).toBeNull();
    expect(warn).toHaveBeenCalledTimes(1);
  });

  it("never reads a malformed look-asset path from disk as if it were bundled", () => {
    const directory = publicDirectory();
    mkdirSync(join(directory, "api/matrix/v1/look-assets"), { recursive: true });
    for (const name of ["A".repeat(64), "a".repeat(63), `${digestA}.png`]) {
      writeFileSync(join(directory, "api/matrix/v1/look-assets", name), "planted");
      expect(lookAssetPathDigest(lookPath(name))).toBeNull();
      expect(icon(lookPath(name), ready(row(digestA)), moonAppId, PRODUCTION, directory)).toBeNull();
    }
  });
});

describe("readPublishedAppIcons", () => {
  it("decodes rows as an array or keyed by digest and leaves an unknown digest absent", async () => {
    const digestB = "b".repeat(64);
    // An asset can carry an Atum approval beside an app's; only the app approval names who may use it as an icon.
    const rowB = row(digestB, otherAppId, {
      approvals: [{ publisher_kind: "atum", app_id: null }, { publisher_kind: "app", app_id: otherAppId }] });
    const asArray = service(() => ({ data: [row(digestA), rowB], error: null }));
    expect(await readPublishedAppIcons(asArray.client, [digestB, digestA, digestA, "c".repeat(64)]))
      .toEqual(ready(row(digestA), rowB));
    // One sorted, de-duplicated batch.
    expect(asArray.iconReads().map(call => call.args)).toEqual([{ p_sha256: [digestA, digestB, "c".repeat(64)] }]);
    const { sha256: _a, ...bodyA } = row(digestA);
    const keyed = service(() => ({ data: { [digestA]: bodyA }, error: null }));
    expect(await readPublishedAppIcons(keyed.client, [digestA])).toEqual(ready(row(digestA)));
    expect(await readPublishedAppIcons(service(() => ({ data: null, error: null })).client, [digestA])).toEqual(ready());
    expect(await readPublishedAppIcons(service(() => ({ data: [], error: null })).client, [digestA])).toEqual(ready());
  });

  it("drops a row it cannot decode or did not ask for, which can only remove an icon", async () => {
    const rows = [row("d".repeat(64)), { ...row(digestA), mime: 7 }, { ...row(digestA), approvals: "all" }, null, "x",
      { sha256: digestA, mime: "image/png", bytes: "4096", approvals: [] }];
    expect(await readPublishedAppIcons(service(() => ({ data: rows, error: null })).client, [digestA])).toEqual(ready());
    const approvals = [{ publisher_kind: "atum", app_id: moonAppId }, { publisher_kind: "app" }, null, { app_id: moonAppId }];
    const result = await readPublishedAppIcons(
      service(() => ({ data: [{ ...row(digestA), approvals }], error: null })).client, [digestA]);
    expect(result).toEqual(ready(row(digestA, null)));
  });

  it("reports a failed read as unavailable, never as an empty store", async () => {
    expect(await readPublishedAppIcons(service(() => ({ data: null, error: { code: "PGRST202" } })).client, [digestA]))
      .toEqual({ status: "unavailable" });
    expect(await readPublishedAppIcons(service(() => Promise.reject(new Error("network"))).client, [digestA]))
      .toEqual({ status: "unavailable" });
  });

  it("never treats a conflicting digest, an unstored row or a pending approval as a grant", async () => {
    vi.spyOn(console, "warn").mockImplementation(() => {});
    const asset = row(digestA);
    const approval = asset.approvals[0]!;
    for (const data of [
      { [digestA]: row("b".repeat(64)) },
      [{ ...asset, stored: false }], [{ ...asset, stored_at: null }],
      [{ ...asset, approvals: [{ ...approval, approved_at: null }] }],
      [{ ...asset, approvals: [{ ...approval, approved: false }] }],
      [{ ...asset, approvals: [{ ...approval, canonical_sha256: "b".repeat(64) }] }],
    ]) {
      const published = await readPublishedAppIcons(service(() => ({ data, error: null })).client, [digestA]);
      expect(icon(lookPath(digestA), published)).toBeNull();
    }
  });

  it("reads at most 128 digests per call", async () => {
    const digests = Array.from({ length: 130 }, (_, index) => index.toString(16).padStart(64, "0"));
    const reads = service(batch => ({ data: batch.map(digest => row(digest)), error: null }));
    const result = await readPublishedAppIcons(reads.client, digests);
    expect(reads.iconReads().map(call => (call.args.p_sha256 as string[]).length)).toEqual([128, 2]);
    expect(result.status === "ready" && result.assets.size).toBe(130);
  });
});

describe("catalog and manifest icons", () => {
  const input = (client: never, origin: string = PRODUCTION, directory = publicDirectory()) => ({
    app: "moon", userId: "44444444-4444-4444-8444-444444444444", service: client,
    environment: {} as NodeJS.ProcessEnv, publicOrigin: origin, publicDirectory: directory,
  });
  async function both(client: never, origin: string = PRODUCTION, extra: { publishedIcons?: PublishedAppIcons } = {}) {
    const manifest = await resolveAppManifest({ ...input(client, origin), ...extra });
    const catalog = await resolveAppCatalogEntry({ ...input(client, origin), ...extra });
    if (manifest.status !== "ready" || catalog.status !== "ready") throw new Error("the app must still be served");
    expect(manifest.catalog.icon).toEqual(manifest.manifest.app.icon);
    expect(catalog.descriptor.icon).toEqual(catalog.catalog.icon);
    expect(catalog.catalog.icon).toEqual(manifest.manifest.app.icon);
    return manifest.manifest.app.icon;
  }

  it("serves a bundled registration unchanged and makes no icon metadata read", async () => {
    const directory = publicDirectory();
    const reads = service(() => { throw new Error("a bundled icon must not read look_assets_exist"); });
    for (const origin of ORIGINS) {
      const manifest = await resolveAppManifest(input(reads.client, origin, directory));
      if (manifest.status !== "ready") throw new Error(manifest.status);
      expect(manifest.manifest.app.icon).toEqual(bundledAppIcon(bundledPath, origin, directory));
      expect(manifest.manifest.app.icon).toEqual({
        url: new URL(bundledPath, origin).href, sha256: sha256(Buffer.from("moon-avatar-bytes")) });
    }
    expect(reads.iconReads()).toEqual([]);
  });

  it("serves a published content-addressed icon, in production and nonproduction origins", async () => {
    fixture.avatarSrc = lookPath(digestA);
    for (const origin of ORIGINS) {
      const reads = service(() => ({ data: [row(digestA)], error: null }));
      expect(await both(reads.client, origin)).toEqual({ url: `${origin}${lookPath(digestA)}`, sha256: digestA });
      expect(reads.iconReads().map(call => call.args)).toEqual([{ p_sha256: [digestA] }, { p_sha256: [digestA] }]);
    }
  });

  it("serves the app with a null icon for an unknown, unapproved or unreadable digest", async () => {
    vi.spyOn(console, "warn").mockImplementation(() => {});
    fixture.avatarSrc = lookPath(digestA);
    expect(await both(service(() => ({ data: [], error: null })).client)).toBeNull();
    expect(await both(service(() => ({ data: [row(digestA, otherAppId)], error: null })).client)).toBeNull();
    expect(await both(service(() => ({ data: null, error: { code: "PGRST202" } })).client)).toBeNull();
    expect(await both(service(() => Promise.reject(new Error("network"))).client)).toBeNull();
  });

  it("uses a listing's shared metadata read instead of one read per app", async () => {
    fixture.avatarSrc = lookPath(digestA);
    const reads = service(() => { throw new Error("the listing already read the metadata"); });
    expect(await both(reads.client, NONPRODUCTION, { publishedIcons: ready(row(digestA)) }))
      .toEqual({ url: `${NONPRODUCTION}${lookPath(digestA)}`, sha256: digestA });
    vi.spyOn(console, "warn").mockImplementation(() => {});
    expect(await both(reads.client, NONPRODUCTION, { publishedIcons: { status: "unavailable" } })).toBeNull();
    expect(reads.iconReads()).toEqual([]);
  });
});

const botRow = (url: string, digest = digestA) => ({
  v: 1, user_id: "@app-moon:atumplatform.com", handle: "moon_bot", display_name: "Moon",
  avatar: { url, sha256: digest }, device_generation: 1,
  device: { device_id: "ATUM_APP_BOT_MOON_1", ed25519: "A".repeat(43), curve25519: "B".repeat(43) },
  state: "active", groups: true, consent: "required", disclosure_version: 2, open_route_id: "chat",
  open_shared_memory: true, purchase_route_id: "chat", guest_enabled: false, direct_profile: "atum.turn-memory/1",
  transport_mode: "legacy_turn",
});

describe("publishedBot avatar origin", () => {
  it("keeps the bundled rule: a bare /specialists/ path is placed on the public origin", () => {
    for (const origin of ORIGINS) {
      expect(publishedBot(botRow("/specialists/moon-bot.png"), origin)?.avatar)
        .toEqual({ url: `${origin}/specialists/moon-bot.png`, sha256: digestA });
    }
    // `app_bot_catalog` already prefixes the production origin to a bundled path; that URL is passed through as before.
    expect(publishedBot(botRow(`${PRODUCTION}/specialists/moon-bot.png`), NONPRODUCTION)?.avatar.url)
      .toBe(`${PRODUCTION}/specialists/moon-bot.png`);
    expect(publishedBot(null, PRODUCTION)).toBeNull();
  });

  it("rebuilds a content-addressed avatar on the public origin, from the status path and from the catalog URL", () => {
    for (const origin of ORIGINS) {
      const expected = `${origin}${lookPath(digestA)}`;
      // app_bot_status returns the bare avatar_path (0629:141); app_bot_catalog prefixes production (0629:169).
      expect(publishedBot(botRow(lookPath(digestA)), origin)?.avatar.url).toBe(expected);
      expect(publishedBot(botRow(`${PRODUCTION}${lookPath(digestA)}`), origin)?.avatar.url).toBe(expected);
    }
    // In production the catalog URL is byte-identical before and after.
    expect(publishedBot(botRow(`${PRODUCTION}${lookPath(digestA)}`), PRODUCTION)?.avatar.url).toBe(`${PRODUCTION}${lookPath(digestA)}`);
    // Whatever origin, query, fragment or credential the stored value carried, only the path survives.
    for (const stored of [`https://evil.example${lookPath(digestA)}`, `//evil.example${lookPath(digestA)}`,
      `${PRODUCTION}${lookPath(digestA)}?v=2#frag`, `https://user:pw@api.atumplatform.com${lookPath(digestA)}`]) {
      expect(publishedBot(botRow(stored), NONPRODUCTION)?.avatar.url, stored).toBe(`${NONPRODUCTION}${lookPath(digestA)}`);
    }
  });

  it("refuses malformed look paths and never forwards third-party avatar URLs", () => {
    for (const stored of [lookPath("A".repeat(64)), `${lookPath(digestA)}/extra`, "/other/path.png",
      "https://cdn.example/other.png", "https://evil.example/specialists/image.png", "https://[",
      `${PRODUCTION}${lookPath("A".repeat(64))}`, `https://evil.example${lookPath(digestA)}/extra`]) {
      expect(() => publishedBot(botRow(stored), PRODUCTION), stored).toThrow(MatrixAuthorityError);
    }
  });
});

/**
 * The acceptance rules of the three native loaders, restated from their sources
 * so a change to the icon origin or rendition that any of them would refuse
 * fails here. Each is fed the real asset route's response for the real
 * pipeline's bytes.
 */
type Icon = { url: string; sha256: string };
/** atum-desktop `apps/desktop/electron/matrix/app-icon.ts`: `appIcon` origin rule and `fetchWithin`. */
async function desktopLoads(asset: Icon, resourceOrigin: string, response: Response) {
  const url = new URL(asset.url);
  const alias = resourceOrigin === "https://api.atumplatform.com" && url.origin === "https://atum-shell-prod.vercel.app";
  if (url.protocol !== "https:" || url.username || url.password || url.hash || (url.origin !== resourceOrigin && !alias)
    || !/^[a-f0-9]{64}$/u.test(asset.sha256)) return false;
  const mime = response.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase();
  if (!response.ok || !["image/png", "image/jpeg", "image/webp"].includes(mime ?? "")) return false;
  const bytes = Buffer.from(await response.arrayBuffer());
  return bytes.byteLength <= 131_072 && sha256(bytes) === asset.sha256;
}
/** `client/packages/cloud-controller/src/app-bots/runtime.ts` `setProfile`: PNG only, own platform origin. */
async function botRuntimeLoads(avatar: Icon, platformOrigin: string, response: Response) {
  const url = new URL(avatar.url);
  const alias = platformOrigin === "https://api.atumplatform.com" && url.origin === "https://atum-shell-prod.vercel.app";
  if ((!alias && url.origin !== platformOrigin) || url.protocol !== "https:" || !response.ok) return false;
  const bytes = Buffer.from(await response.arrayBuffer());
  return bytes.byteLength <= 131_072 && response.headers.get("content-type")?.split(";")[0] === "image/png"
    && sha256(bytes) === avatar.sha256;
}
/** atum-mobile `ios/Sources/AtumNativeAPI/AppCatalog.swift` `AppCatalogIcon`, then a still-image decode for render. */
async function iosLoads(asset: Icon, response: Response) {
  const url = new URL(asset.url);
  if (asset.url.length > 2_048 || url.protocol !== "https:" || !url.host || url.username || url.password || url.hash
    || !/^[0-9a-f]{64}$/u.test(asset.sha256) || !response.ok) return false;
  const bytes = Buffer.from(await response.arrayBuffer());
  const decoded = await sharp(bytes, { animated: true }).metadata();
  return sha256(bytes) === asset.sha256 && decoded.format === "png" && (decoded.pages ?? 1) === 1 && decoded.width === decoded.height;
}

describe("the native loaders accept the served icon in both origins", () => {
  /** The look store after `app-promote publish-assets`: one stored, approved PNG. */
  function publishedStore(bytes: Uint8Array, digest: string) {
    const metadata = { sha256: digest, mime: "image/png", bytes: bytes.byteLength, width: 512, height: 512, storage_path: digest };
    return {
      schema: () => ({
        rpc: async (name: string, args: { p_sha256: string }) =>
          ({ data: name === "look_asset_resolve" && args.p_sha256 === digest ? metadata : null, error: null }),
      }),
      storage: {
        from: () => ({
          download: async (path: string) => path === digest
            ? { data: new Blob([Buffer.from(bytes)]), error: null } : { data: null, error: { message: "not found" } },
        }),
      },
    } as never;
  }
  const fetchAsset = (url: string, store: never) => serveLookAsset(new Request(url), new URL(url).pathname.split("/").at(-1)!, store);

  it("content-addressed: manifest icon and bot avatar load in the desktop, the bot runtime and iOS", async () => {
    const source = await sharp({ create: { width: 300, height: 300, channels: 3, background: "#3D5AFE" } }).jpeg().toBuffer();
    const canonical = await canonicalAppIcon(source);
    if (!canonical.success) throw new Error(canonical.reason);
    const { bytes, sha256: digest } = canonical.icon;
    const store = publishedStore(bytes, digest);
    for (const origin of ORIGINS) {
      const manifestIcon = resolveAppIcon({ app: "moon", appId: moonAppId, avatarSrc: lookPath(digest), publicOrigin: origin,
        publicDirectory: publicDirectory(), published: ready(row(digest, moonAppId, { bytes: bytes.byteLength })) })!;
      const fromCatalog = publishedBot(botRow(`${PRODUCTION}${lookPath(digest)}`, digest), origin)!.avatar;
      const fromStatus = publishedBot(botRow(lookPath(digest), digest), origin)!.avatar;
      expect(fromCatalog).toEqual(manifestIcon);
      expect(fromStatus).toEqual(manifestIcon);
      expect(await desktopLoads(manifestIcon, origin, await fetchAsset(manifestIcon.url, store)), origin).toBe(true);
      expect(await botRuntimeLoads(fromCatalog, origin, await fetchAsset(fromCatalog.url, store)), origin).toBe(true);
      expect(await iosLoads(manifestIcon, await fetchAsset(manifestIcon.url, store)), origin).toBe(true);
      expect(await iosLoads(fromStatus, await fetchAsset(fromStatus.url, store)), origin).toBe(true);
    }
    // Without the origin rule a nonproduction desktop or runtime refuses the catalog's fixed production URL.
    const unrewritten = { url: `${PRODUCTION}${lookPath(digest)}`, sha256: digest };
    expect(await desktopLoads(unrewritten, NONPRODUCTION, await fetchAsset(unrewritten.url, store))).toBe(false);
    expect(await botRuntimeLoads(unrewritten, NONPRODUCTION, await fetchAsset(unrewritten.url, store))).toBe(false);
    // An unpublished digest is a 404 at the route, so no loader shows it.
    const unknown = { url: `${PRODUCTION}${lookPath(digestA)}`, sha256: digestA };
    const missing = await fetchAsset(unknown.url, store);
    expect(missing.status).toBe(404);
    expect(await desktopLoads(unknown, PRODUCTION, missing)).toBe(false);
  }, 60_000);

  it("bundled: manifest icon and bot avatar pass the same origin rules in both origins", async () => {
    const png = await sharp({ create: { width: 256, height: 256, channels: 3, background: "#101820" } }).png().toBuffer();
    const directory = publicDirectory(png);
    const served = () => new Response(png, { status: 200, headers: { "Content-Type": "image/png" } });
    for (const origin of ORIGINS) {
      const manifestIcon = bundledAppIcon(bundledPath, origin, directory)!;
      const avatar = publishedBot(botRow(bundledPath, sha256(png)), origin)!.avatar;
      expect(avatar).toEqual(manifestIcon);
      expect(await desktopLoads(manifestIcon, origin, served()), origin).toBe(true);
      expect(await botRuntimeLoads(avatar, origin, served()), origin).toBe(true);
      expect(await iosLoads(manifestIcon, served()), origin).toBe(true);
    }
  }, 60_000);
});
