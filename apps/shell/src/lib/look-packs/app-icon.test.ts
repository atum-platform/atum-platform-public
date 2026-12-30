// @vitest-environment node
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { linkSync, mkdtempSync, readFileSync, readdirSync, statSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import sharp from "sharp";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { serveLookAsset } from "./http";
import { APP_ICON_LIMITS, canonicalAppIcon, type CanonicalAppIcon } from "./pipeline";

const repo = resolve(process.cwd(), "../..");
const sha256 = (bytes: Uint8Array) => createHash("sha256").update(bytes).digest("hex");

/** Deterministic noise: incompressible, so the full-size encode is far over the icon budget. */
function noise(side: number, channels: 3 | 4 = 3) {
  let state = 0x9e3779b9;
  const pixels = Buffer.alloc(side * side * channels);
  for (let index = 0; index < pixels.length; index += 1) {
    state ^= state << 13; state ^= state >>> 17; state ^= state << 5;
    pixels[index] = state & 0xff;
  }
  return sharp(pixels, { raw: { width: side, height: side, channels } });
}
const flat = (width: number, height = width, background = "#3D5AFE") =>
  sharp({ create: { width, height, channels: 4, background } });

async function accepted(input: Uint8Array): Promise<CanonicalAppIcon> {
  const result = await canonicalAppIcon(input);
  if (!result.success) throw new Error(`refused: ${result.reason} ${result.detail ?? ""}`);
  return result.icon;
}

/** Every accepted input must satisfy exactly what the three native loaders and `app_icon_approve` require. */
async function expectCanonical(icon: CanonicalAppIcon) {
  expect(icon.mime).toBe("image/png");
  expect(icon.bytes.byteLength).toBeLessThanOrEqual(APP_ICON_LIMITS.bytes);
  expect(icon.sha256).toBe(sha256(icon.bytes));
  expect(icon.width).toBe(icon.height);
  const metadata = await sharp(icon.bytes, { animated: true }).metadata();
  expect(metadata.format).toBe("png");
  expect([metadata.width, metadata.height]).toEqual([icon.width, icon.height]);
  expect(metadata.pages ?? 1).toBe(1);
  expect(metadata.space).toBe("srgb");
  expect(metadata.exif).toBeUndefined();
  expect(metadata.icc).toBeUndefined();
  expect(metadata.xmp).toBeUndefined();
  expect(metadata.orientation).toBeUndefined();
}

describe("canonicalAppIcon", () => {
  it("renders a sanitized SVG at the target size, whatever its own unit size", async () => {
    const moon = await accepted(readFileSync(`${repo}/spec/look-pack/v1/assets/moon-gravity-well-atum.svg`));
    await expectCanonical(moon);
    expect([moon.width, moon.quantized]).toEqual([512, false]);
    const small = await accepted(Buffer.from(
      `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="10" fill="#3D5AFE"/></svg>`));
    await expectCanonical(small);
    expect(small.width).toBe(512);
    // Rasterised at 512, not a 24 px render enlarged: the circle's edge is a thin anti-aliased ring.
    const { data } = await sharp(small.bytes).ensureAlpha().raw().toBuffer({ resolveWithObject: true });
    let partial = 0;
    for (let index = 3; index < data.length; index += 4) if (data[index]! > 0 && data[index]! < 255) partial += 1;
    expect(partial).toBeLessThan(512 * 512 * 0.02);
  }, 60_000);

  it("re-encodes a JPEG with EXIF and density to a metadata-free sRGB PNG", async () => {
    const jpeg = await flat(300).jpeg().withMetadata({ orientation: 6, density: 144 }).toBuffer();
    expect((await sharp(jpeg).metadata()).orientation).toBe(6);
    const icon = await accepted(jpeg);
    await expectCanonical(icon);
    expect(icon.width).toBe(512);
  }, 60_000);

  it("re-encodes a WebP and keeps its transparency", async () => {
    const webp = await sharp({ create: { width: 256, height: 256, channels: 4, background: { r: 61, g: 90, b: 254, alpha: 0.5 } } })
      .webp({ lossless: true }).toBuffer();
    const icon = await accepted(webp);
    await expectCanonical(icon);
    expect((await sharp(icon.bytes).metadata()).hasAlpha).toBe(true);
  }, 60_000);

  it("brings an oversized PNG within budget with a smaller palette encode", async () => {
    const png = await noise(600).png().toBuffer();
    expect(png.byteLength).toBeGreaterThan(APP_ICON_LIMITS.bytes);
    const icon = await accepted(png);
    await expectCanonical(icon);
    expect(icon.quantized).toBe(true);
    expect(APP_ICON_LIMITS.fallbackSides).toContain(icon.width);
    expect((await sharp(icon.bytes).metadata()).isPalette).toBe(true);
  }, 120_000);

  it("passes an already canonical PNG through to the same digest every time", async () => {
    const png = await flat(512).png().toBuffer();
    const first = await accepted(png);
    const second = await accepted(png);
    await expectCanonical(first);
    expect(second.sha256).toBe(first.sha256);
    // Canonical is a fixed point: staging the staged rendition changes nothing.
    expect((await accepted(first.bytes)).sha256).toBe(first.sha256);
  }, 60_000);

  it("refuses animated input, in WebP and in APNG", async () => {
    const side = 256; const channels = 4;
    const frames = Buffer.alloc(side * side * 2 * channels, 255);
    // Two different frames: identical ones are collapsed into a still image by the encoder.
    frames.fill(0, 0, side * side * channels);
    for (let index = 3; index < frames.length; index += 4) frames[index] = 255;
    const animated = await sharp(frames, { raw: { width: side, height: side * 2, pageHeight: side, channels } })
      .webp({ loop: 0, delay: [100, 100] }).toBuffer();
    expect(await canonicalAppIcon(animated)).toEqual({ success: false, reason: "icon_animated" });
    // An APNG is a PNG with an `acTL` chunk before its image data; a still decoder would show frame one.
    const still = await flat(256).png().toBuffer();
    const actl = Buffer.concat([Buffer.from([0, 0, 0, 8]), Buffer.from("acTL"), Buffer.alloc(8), Buffer.alloc(4)]);
    const apng = Buffer.concat([still.subarray(0, 33), actl, still.subarray(33)]);
    expect(await canonicalAppIcon(apng)).toEqual({ success: false, reason: "icon_animated" });
    expect((await canonicalAppIcon(still)).success).toBe(true);
  }, 60_000);

  it("refuses non-square input, raster and vector", async () => {
    expect(await canonicalAppIcon(await flat(512, 384).png().toBuffer())).toEqual({ success: false, reason: "icon_not_square" });
    expect(await canonicalAppIcon(Buffer.from(
      `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 24" width="48" height="24"><rect width="48" height="24" fill="#000"/></svg>`,
    ))).toEqual({ success: false, reason: "icon_not_square" });
  }, 60_000);

  it("refuses a raster below the minimum source size", async () => {
    expect(await canonicalAppIcon(await flat(255).png().toBuffer())).toEqual({ success: false, reason: "icon_too_small" });
    expect((await canonicalAppIcon(await flat(256).png().toBuffer())).success).toBe(true);
  }, 60_000);

  it("refuses unsafe or invalid SVG without rendering it", async () => {
    for (const svg of [
      `<?xml version="1.0"?><!DOCTYPE svg [<!ENTITY x "y">]><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><rect width="24" height="24"/></svg>`,
      `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><script>alert(1)</script></svg>`,
      `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><image href="https://evil.example/x.png" width="24" height="24"/></svg>`,
      `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><rect width="24"`,
    ]) {
      const result = await canonicalAppIcon(Buffer.from(svg));
      expect(result.success, svg).toBe(false);
      if (!result.success) expect(result.reason, svg).toBe("icon_svg_unsafe");
    }
  });

  it("refuses input beyond the source bounds, an unknown type and undecodable bytes", async () => {
    const tooManyBytes = Buffer.concat([await flat(256).png().toBuffer(), Buffer.alloc(1_500_001)]);
    expect(await canonicalAppIcon(tooManyBytes)).toMatchObject({ success: false, reason: "icon_source_too_large" });
    expect(await canonicalAppIcon(await flat(4_097).png({ compressionLevel: 9 }).toBuffer()))
      .toMatchObject({ success: false, reason: "icon_source_too_large" });
    expect(await canonicalAppIcon(Buffer.from("GIF89a\u0001\u0000\u0001\u0000")))
      .toMatchObject({ success: false, reason: "icon_type" });
    expect(await canonicalAppIcon(Buffer.from("not an image"))).toMatchObject({ success: false, reason: "icon_type" });
    const truncated = (await noise(300).png().toBuffer()).subarray(0, 4_000);
    expect(await canonicalAppIcon(truncated)).toEqual({ success: false, reason: "icon_invalid" });
  }, 120_000);

  it("rejects missing image terminators even if the pixels decode", async () => {
    const png = await flat(256).png().toBuffer();
    const jpeg = await flat(256).jpeg().toBuffer();
    for (const bytes of [png.subarray(0, -12), jpeg.subarray(0, -2)]) {
      expect(await canonicalAppIcon(bytes)).toEqual({ success: false, reason: "icon_invalid" });
    }
  });

  it("bounds SVG before stripping comments and checks the rendered viewport", async () => {
    const svg = (attrs: string, body = "") => Buffer.from(
      `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256" ${attrs}>${body}<circle r="10"/></svg>`);
    expect(await canonicalAppIcon(svg("", `<!--${"a".repeat(1_500_001)}-->`)))
      .toMatchObject({ success: false, reason: "icon_source_too_large" });
    expect(await canonicalAppIcon(svg('width="512px" height="256px"')))
      .toMatchObject({ success: false, reason: "icon_not_square" });
  });
});

describe("a staged icon is private until app-promote publishes it", () => {
  /** A look store that holds nothing: the state of every digest that was only ever staged. */
  function emptyLookStore() {
    const calls: string[] = [];
    const client = {
      schema: () => ({ rpc: async (name: string) => { calls.push(`rpc:${name}`); return { data: null, error: null }; } }),
      storage: { from: (bucket: string) => { calls.push(`storage:${bucket}`); throw new Error("storage must not be read"); } },
    };
    return { client: client as never, calls };
  }

  it("is not served by the public asset route and is never looked up in storage", async () => {
    const icon = await accepted(await flat(512).png().toBuffer());
    const store = emptyLookStore();
    for (const method of ["GET", "HEAD"]) {
      const response = await serveLookAsset(new Request(
        `https://api.atumplatform.com/api/matrix/v1/look-assets/${icon.sha256}`, { method }), icon.sha256, store.client);
      expect(response.status).toBe(404);
      expect(response.headers.get("cache-control")).toBe("no-store");
    }
    // The only thing the route did was ask the look tables, which have no row for an unpublished digest.
    expect(store.calls).toEqual(["rpc:look_asset_resolve", "rpc:look_asset_resolve"]);
  }, 60_000);

  it("`look-pack icon` writes one private file, prints its digest, and sends nothing anywhere", async () => {
    const requests: string[] = [];
    const server = createServer((request, response) => { requests.push(`${request.method} ${request.url}`); response.end("{}"); });
    await new Promise<void>(done => server.listen(0, "127.0.0.1", done));
    const work = mkdtempSync(join(tmpdir(), "atum-icon-stage-"));
    const source = join(work, "source.jpg");
    writeFileSync(source, await flat(400).jpeg().toBuffer());
    const out = join(work, "staged");
    const run = (args: string[]) => promisify(execFile)(process.execPath,
      ["--conditions=react-server", "--experimental-strip-types", "scripts/look-pack.mjs", ...args], {
        cwd: repo,
        // A reachable, fully configured "database": if the command opened a client, the server would see it.
        env: { ...process.env, NEXT_PUBLIC_SUPABASE_URL: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
          SUPABASE_SERVICE_ROLE_KEY: "test-service-role" },
      });
    try {
      const { stdout } = await run(["icon", "--app", "newapp", "--file", source, "--out", out]);
      const report = JSON.parse(stdout);
      expect(report).toMatchObject({ state: "staged", published: false, app: "newapp",
        icon: { mime: "image/png", width: 512, height: 512, quantized: false } });
      expect(readdirSync(out)).toEqual([`${report.icon.sha256}.png`]);
      const staged = readFileSync(report.icon.file);
      expect(sha256(staged)).toBe(report.icon.sha256);
      expect(staged.byteLength).toBe(report.icon.bytes);
      expect(report.icon.avatar_src).toBe(`/api/matrix/v1/look-assets/${report.icon.sha256}`);
      expect(statSync(report.icon.file).mode & 0o777).toBe(0o600);
      // The CLI's rendition is the pipeline's rendition, byte for byte.
      expect((await accepted(readFileSync(source))).sha256).toBe(report.icon.sha256);

      // There is no publishing form of this command, and it cannot stage into the served public tree.
      await expect(run(["icon", "--app", "newapp", "--file", source, "--out", out, "--apply"]))
        .rejects.toMatchObject({ code: 2, stderr: expect.stringContaining("publishes nothing") });
      await expect(run(["icon", "--app", "newapp", "--file", source, "--out", "apps/shell/public/specialists/staged-icon"]))
        .rejects.toMatchObject({ code: 2, stderr: expect.stringContaining("Shell public directory") });
      const publicAlias = join(work, "alias");
      symlinkSync(join(repo, "apps/shell/public"), publicAlias, "dir");
      await expect(run(["icon", "--app", "newapp", "--file", source, "--out", `${work}/x/../alias/specialists`]))
        .rejects.toMatchObject({ code: 2, stderr: expect.stringContaining("Shell public directory") });
      const sentinel = join(work, "must-not-change");
      writeFileSync(sentinel, "private");
      for (const link of [symlinkSync, linkSync]) {
        unlinkSync(report.icon.file);
        link(sentinel, report.icon.file);
        await expect(run(["icon", "--app", "newapp", "--file", source, "--out", out]))
          .rejects.toMatchObject({ code: 2, stderr: expect.stringContaining("linked") });
        expect(readFileSync(sentinel, "utf8")).toBe("private");
      }
      const refused = await run(["icon", "--app", "newapp", "--file", "package.json", "--out", join(work, "none")])
        .catch((error: { code: number; stdout: string }) => error);
      expect(refused).toMatchObject({ code: 1 });
      expect(JSON.parse((refused as { stdout: string }).stdout)).toMatchObject({ success: false, reason: "icon_type" });
      expect(requests).toEqual([]);
    } finally {
      await new Promise(done => server.close(done));
    }
  }, 120_000);
});
