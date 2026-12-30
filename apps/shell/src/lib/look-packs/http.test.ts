import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("./repository", () => ({ readStoredLookAsset: vi.fn(), readLookGallery: vi.fn() }));

import { readLookGallery, readStoredLookAsset } from "./repository";
import { serveLookAsset, serveLookGallery } from "./http";

const sha = "7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc";
const svg = readFileSync(resolve(process.cwd(), "../../spec/look-pack/v1/assets/moon-gravity-well-atum.svg"));

describe("Look Pack HTTP surfaces", () => {
  beforeEach(() => vi.clearAllMocks());

  it("serves digest-verified SVG with immutable cross-origin sandbox headers", async () => {
    vi.mocked(readStoredLookAsset).mockResolvedValue({
      metadata: { sha256: sha, mime: "image/svg+xml", bytes: svg.byteLength, width: 600, height: 600, storage_path: sha }, bytes: svg,
    });
    const response = await serveLookAsset(new Request(`https://api.atumplatform.com/api/matrix/v1/look-assets/${sha}`), sha, {} as never);
    expect(response.status).toBe(200);
    expect(Buffer.from(await response.arrayBuffer())).toEqual(svg);
    expect(response.headers.get("cache-control")).toBe("public, max-age=31536000, immutable");
    expect(response.headers.get("content-security-policy")).toBe("default-src 'none'; style-src 'unsafe-inline'; sandbox");
    expect(response.headers.get("cross-origin-resource-policy")).toBe("cross-origin");
    expect(response.headers.get("x-content-type-options")).toBe("nosniff");
  });

  it("returns a body-free 304 for a matching immutable asset ETag", async () => {
    vi.mocked(readStoredLookAsset).mockResolvedValue({
      metadata: { sha256: sha, mime: "image/svg+xml", bytes: svg.byteLength, width: 600, height: 600, storage_path: sha }, bytes: svg,
    });
    const response = await serveLookAsset(new Request(`https://api.atumplatform.com/api/matrix/v1/look-assets/${sha}`, {
      headers: { "If-None-Match": `"sha256-${sha}"` },
    }), sha, {} as never);
    expect(response.status).toBe(304);
    expect(await response.text()).toBe("");
  });

  it("serves a body-free HEAD response with the same verified asset metadata", async () => {
    vi.mocked(readStoredLookAsset).mockResolvedValue({
      metadata: { sha256: sha, mime: "image/svg+xml", bytes: svg.byteLength, width: 600, height: 600, storage_path: sha }, bytes: svg,
    });
    const response = await serveLookAsset(new Request(`https://api.atumplatform.com/api/matrix/v1/look-assets/${sha}`, {
      method: "HEAD",
    }), sha, {} as never);
    expect(response.status).toBe(200);
    expect(await response.text()).toBe("");
    expect(response.headers.get("etag")).toBe(`"sha256-${sha}"`);
    expect(response.headers.get("content-type")).toBe("image/svg+xml");
  });

  it("refuses malformed digests before storage access", async () => {
    const response = await serveLookAsset(new Request("https://api.atumplatform.com/api/matrix/v1/look-assets/nope"), "nope", {} as never);
    expect(response.status).toBe(400);
    expect(readStoredLookAsset).not.toHaveBeenCalled();
  });

  it("serves the six-entry gallery with bounded caching", async () => {
    const seeds = JSON.parse(readFileSync(resolve(process.cwd(), "../../supabase/seeds/look-packs/seed-packs.json"), "utf8"));
    const items = seeds.packs.filter((pack: { gallery_order: number | null }) => pack.gallery_order !== null).map((pack: { published: unknown }) => pack.published);
    vi.mocked(readLookGallery).mockResolvedValue({ profile: "atum.look-gallery/1", items });
    const response = await serveLookGallery(new Request("https://api.atumplatform.com/api/matrix/v1/looks/gallery"), {} as never);
    expect(response.status).toBe(200);
    expect((await response.json()).items).toHaveLength(6);
    expect(response.headers.get("cache-control")).toBe("public, max-age=300, stale-while-revalidate=3600");
    expect(response.headers.get("etag")).toMatch(/^"sha256-[a-f0-9]{64}"$/u);
  });

  it("serves a body-free gallery HEAD response with the GET validators", async () => {
    const seeds = JSON.parse(readFileSync(resolve(process.cwd(), "../../supabase/seeds/look-packs/seed-packs.json"), "utf8"));
    const items = seeds.packs.filter((pack: { gallery_order: number | null }) => pack.gallery_order !== null)
      .map((pack: { published: unknown }) => pack.published);
    vi.mocked(readLookGallery).mockResolvedValue({ profile: "atum.look-gallery/1", items });
    const response = await serveLookGallery(new Request("https://api.atumplatform.com/api/matrix/v1/looks/gallery", {
      method: "HEAD",
    }), {} as never);
    expect(response.status).toBe(200);
    expect(await response.text()).toBe("");
    expect(response.headers.get("etag")).toMatch(/^"sha256-[a-f0-9]{64}"$/u);
    expect(response.headers.get("content-type")).toBe("application/json");
  });

  it("maps stored-byte corruption to a distinct permanent integrity response", async () => {
    vi.mocked(readStoredLookAsset).mockRejectedValue(new Error("look_asset_digest_mismatch"));
    const response = await serveLookAsset(new Request(`https://api.atumplatform.com/api/matrix/v1/look-assets/${sha}`), sha, {} as never);
    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ error: "asset_integrity_failed", retryable: false });
  });

  it("keeps ordinary asset backend outages retryable", async () => {
    vi.mocked(readStoredLookAsset).mockRejectedValue(new Error("look_asset_unavailable"));
    const response = await serveLookAsset(new Request(`https://api.atumplatform.com/api/matrix/v1/look-assets/${sha}`), sha, {} as never);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
  });

  it("never turns a gallery backend error into an empty gallery", async () => {
    vi.mocked(readLookGallery).mockRejectedValue(new Error("down"));
    const response = await serveLookGallery(new Request("https://api.atumplatform.com/api/matrix/v1/looks/gallery"), {} as never);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
  });
});
