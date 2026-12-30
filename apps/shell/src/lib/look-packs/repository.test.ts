import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { readAppLooks, readLookGallery, readStoredLookAsset, reviewLookPack, withdrawLookPack } from "./repository";

const moon = JSON.parse(readFileSync(resolve(process.cwd(), "../../spec/look-pack/v1/fixtures/moon.published.json"), "utf8"));
function client(data: unknown, error: unknown = null) {
  return { schema: () => ({ rpc: vi.fn().mockResolvedValue({ data, error }) }) } as never;
}

describe("Look Pack catalog repository", () => {
  it("projects published packs by app id without slug logic", async () => {
    const result = await readAppLooks(client([{ app_id: moon.publisher.app_id, look: moon }]), [moon.publisher.app_id]);
    expect(result.get(moon.publisher.app_id)?.pack_id).toBe(moon.pack_id);
  });

  it("omits one corrupt app look and identifies only that app to the caller", async () => {
    const corruptApp = "00000000-0000-4000-8000-000000000003";
    const omitted = vi.fn();
    const result = await readAppLooks(client([
      { app_id: moon.publisher.app_id, look: moon },
      { app_id: corruptApp, look: moon },
    ]), [moon.publisher.app_id, corruptApp], omitted);
    expect([...result.keys()]).toEqual([moon.publisher.app_id]);
    expect(omitted).toHaveBeenCalledTimes(1);
    expect(omitted).toHaveBeenCalledWith(corruptApp);
  });

  it("throws only for an RPC error, not a malformed per-app payload", async () => {
    await expect(readAppLooks(client(null, { message: "database down" }), [moon.publisher.app_id]))
      .rejects.toThrow("look_pack_catalog_unavailable");
    const omitted = vi.fn();
    await expect(readAppLooks(client(null), [moon.publisher.app_id], omitted)).resolves.toEqual(new Map());
    expect(omitted).toHaveBeenCalledWith(moon.publisher.app_id);
  });

  it("omits and logs one corrupt gallery pack while serving the valid item", async () => {
    const corrupt = { ...moon, digest: "0".repeat(64) };
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      const gallery = await readLookGallery(client({ profile: "atum.look-gallery/1", items: [moon, corrupt] }));
      expect(gallery.items).toEqual([moon]);
      expect(warn).toHaveBeenCalledWith(`[looks] gallery_omitted pack=${moon.pack_id} reason=look_invalid`);
    } finally { warn.mockRestore(); }
  });

  it("logs stored-byte corruption loudly and throws the permanent integrity error", async () => {
    const sha256 = "a".repeat(64);
    const bytes = Buffer.from("corrupt");
    const storageClient = {
      schema: () => ({ rpc: vi.fn().mockResolvedValue({ data: {
        sha256, mime: "image/png", bytes: 4, width: 1, height: 1, storage_path: sha256,
      }, error: null }) }),
      storage: { from: () => ({ download: vi.fn().mockResolvedValue({ data: {
        arrayBuffer: async () => bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength),
      }, error: null }) }) },
    } as never;
    const error = vi.spyOn(console, "error").mockImplementation(() => {});
    try {
      await expect(readStoredLookAsset(storageClient, sha256)).rejects.toThrow("look_asset_digest_mismatch");
      expect(error).toHaveBeenCalledWith(`[looks] asset_integrity_failed sha256=${sha256} expected_bytes=4 actual_bytes=7`);
    } finally { error.mockRestore(); }
  });

  it("preserves RPC SQLSTATEs for operator HTTP status mapping", async () => {
    const missing = client(null, { message: "look_pack_not_found", code: "P0002" });
    await expect(reviewLookPack(missing, "admin:test", { packId: moon.pack_id, version: 1, decision: "approve" }))
      .rejects.toMatchObject({ message: "look_pack_review_failed", code: "P0002" });
    await expect(withdrawLookPack(missing, "admin:test", moon.pack_id))
      .rejects.toMatchObject({ message: "look_pack_withdraw_failed", code: "P0002" });
  });
});
