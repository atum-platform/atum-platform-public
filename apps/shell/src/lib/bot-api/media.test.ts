import sharp from "sharp";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import {
  assertPublicBotApiNetworkUrl,
  createBotApiPinnedLookup,
  fetchRemoteBotApiPhoto,
  isPublicBotApiAddress,
  normalizeBotApiPhoto,
  validateRemotePhotoUrl,
} from "./media";

describe("Bot API network boundary", () => {
  it.each([
    "0.0.0.0", "10.1.2.3", "100.64.0.1", "127.0.0.1", "169.254.169.254",
    "169.254.170.2", "168.63.129.16", "100.100.100.200", "172.16.0.1", "192.168.1.1",
    "224.0.0.1", "::1", "::ffff:127.0.0.1", "fc00::1", "fe80::1",
  ])("rejects non-public address %s", (address) => {
    expect(isPublicBotApiAddress(address)).toBe(false);
  });

  it.each(["8.8.8.8", "1.1.1.1", "2606:4700:4700::1111"])("accepts public address %s", (address) => {
    expect(isPublicBotApiAddress(address)).toBe(true);
  });

  it.each([
    "http://cdn.example/photo.jpg",
    "https://user:pass@cdn.example/photo.jpg",
    "https://cdn.example:444/photo.jpg",
    "https://cdn.example/photo.jpg#fragment",
    "https://127.0.0.1/photo.jpg",
    "https://api.atumplatform.com/photo.jpg",
  ])("rejects unsafe URL %s", (value) => {
    expect(() => validateRemotePhotoUrl(value, new Set(["api.atumplatform.com"]))).toThrow("invalid photo URL");
  });

  it("rejects the whole hostname when any resolved address is private", async () => {
    const resolve = vi.fn(async () => [
      { address: "8.8.8.8", family: 4 as const },
      { address: "127.0.0.1", family: 4 as const },
    ]);
    await expect(assertPublicBotApiNetworkUrl("https://cdn.example/photo.jpg", new Set(), resolve))
      .rejects.toThrow("invalid photo URL");
  });

  it("pins download to a previously approved address and refuses rebinding candidates", async () => {
    const image = await sharp({ create: { width: 2, height: 1, channels: 3, background: "#f00" } }).jpeg().toBuffer();
    const download = vi.fn(async () => image);
    const normalized = await fetchRemoteBotApiPhoto("https://cdn.example/photo.jpg", new Set(), {
      resolve: async () => [{ address: "8.8.8.8", family: 4 }],
      download,
    });
    expect(download).toHaveBeenCalledWith(expect.objectContaining({ hostname: "cdn.example" }), {
      address: "8.8.8.8", family: 4,
    });
    expect(normalized).toMatchObject({ mimeType: "image/jpeg", extension: "jpg", width: 2, height: 1 });
  });

  it("returns the pinned address list when Node requests all lookup results", async () => {
    const lookup = createBotApiPinnedLookup({ address: "8.8.8.8", family: 4 });
    await expect(new Promise((resolve, reject) => {
      lookup("cdn.example", { all: true }, (error, addresses, family) => {
        if (error) reject(error);
        else resolve({ addresses, family });
      });
    })).resolves.toEqual({ addresses: [{ address: "8.8.8.8", family: 4 }], family: undefined });
  });

  it("returns the pinned scalar address and family when Node requests one lookup result", async () => {
    const lookup = createBotApiPinnedLookup({ address: "8.8.8.8", family: 4 });
    await expect(new Promise((resolve, reject) => {
      lookup("cdn.example", { all: false }, (error, address, family) => {
        if (error) reject(error);
        else resolve({ address, family });
      });
    })).resolves.toEqual({ address: "8.8.8.8", family: 4 });
  });

  it("returns the pinned scalar result when Node omits lookup options", async () => {
    const lookup = createBotApiPinnedLookup({ address: "8.8.8.8", family: 4 });
    await expect(new Promise((resolve, reject) => {
      lookup("cdn.example", (error, address, family) => {
        if (error) reject(error);
        else resolve({ address, family });
      });
    })).resolves.toEqual({ address: "8.8.8.8", family: 4 });
  });
});

describe("Bot API image normalization", () => {
  it("re-encodes the image and strips orientation/EXIF metadata", async () => {
    const source = await sharp({ create: { width: 2, height: 1, channels: 3, background: "#0f0" } })
      .jpeg()
      .withMetadata({ orientation: 6 })
      .toBuffer();
    expect((await sharp(source).metadata()).orientation).toBe(6);

    const normalized = await normalizeBotApiPhoto(source);
    const metadata = await sharp(normalized.bytes).metadata();
    expect(metadata.orientation).toBeUndefined();
    expect(metadata.exif).toBeUndefined();
    expect(normalized).toMatchObject({ mimeType: "image/jpeg", extension: "jpg", width: 1, height: 2 });
    expect(normalized.sha256).toMatch(/^[a-f0-9]{64}$/u);
  });

  it("rejects oversized input before decoding", async () => {
    await expect(normalizeBotApiPhoto(new Uint8Array(10 * 1024 * 1024 + 1))).rejects.toThrow("photo is too large");
  });
});
