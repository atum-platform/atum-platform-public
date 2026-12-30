import "server-only";

import { createHash } from "node:crypto";
import type { LookupOptions } from "node:dns";
import { lookup as dnsLookup } from "node:dns/promises";
import { request as httpsRequest } from "node:https";
import { BlockList, isIP, type LookupFunction } from "node:net";

import { BOT_API_IMAGE_MAX_BYTES, BOT_API_IMAGE_MAX_PIXELS } from "@atum/protocol/bot-api";
import sharp from "sharp";

import { BotApiHttpError } from "./errors";

const blockedV4 = new BlockList();
for (const [network, prefix] of [
  ["0.0.0.0", 8], ["10.0.0.0", 8], ["100.64.0.0", 10], ["127.0.0.0", 8],
  ["169.254.0.0", 16], ["172.16.0.0", 12], ["192.0.0.0", 24], ["192.0.2.0", 24],
  ["192.88.99.0", 24], ["192.168.0.0", 16], ["198.18.0.0", 15], ["198.51.100.0", 24],
  ["203.0.113.0", 24], ["224.0.0.0", 4], ["240.0.0.0", 4],
] as const) blockedV4.addSubnet(network, prefix, "ipv4");
const blockedV6 = new BlockList();
for (const [network, prefix] of [
  ["::", 128], ["::1", 128], ["::ffff:0:0", 96], ["64:ff9b::", 96], ["100::", 64],
  ["2001::", 32], ["2001:2::", 48], ["2001:10::", 28], ["2001:db8::", 32],
  ["2002::", 16], ["fc00::", 7], ["fe80::", 10], ["ff00::", 8],
] as const) blockedV6.addSubnet(network, prefix, "ipv6");

const metadataAddresses = new Set(["100.100.100.200", "168.63.129.16", "169.254.169.254", "169.254.170.2"]);

export interface BotApiLookupAddress {
  address: string;
  family: 4 | 6;
}

type BotApiLookupCallback = Parameters<LookupFunction>[2];
export type BotApiPinnedLookup = LookupFunction & ((hostname: string, callback: BotApiLookupCallback) => void);

export function isPublicBotApiAddress(address: string): boolean {
  const family = isIP(address);
  if (!family || metadataAddresses.has(address)) return false;
  return family === 4 ? !blockedV4.check(address, "ipv4") : !blockedV6.check(address, "ipv6");
}

export function validateRemotePhotoUrl(value: string, ownHostnames: ReadonlySet<string>): URL {
  let url: URL;
  try { url = new URL(value); } catch { throw new BotApiHttpError(400, "Bad Request: invalid photo URL"); }
  const hostname = url.hostname.replace(/^\[|\]$/gu, "").replace(/\.$/u, "").toLowerCase();
  if (value.length > 4096 || url.protocol !== "https:" || url.port || url.username || url.password || url.hash
    || !hostname || isIP(hostname) || ownHostnames.has(hostname)) {
    throw new BotApiHttpError(400, "Bad Request: invalid photo URL");
  }
  return url;
}

async function resolvePublicAddresses(hostname: string): Promise<BotApiLookupAddress[]> {
  let addresses: BotApiLookupAddress[];
  try {
    const resolved = await dnsLookup(hostname, { all: true, verbatim: true });
    if (resolved.some(({ family }) => family !== 4 && family !== 6)) throw new Error("unsupported address family");
    addresses = resolved as BotApiLookupAddress[];
  }
  catch { throw new BotApiHttpError(400, "Bad Request: failed to get HTTP URL content"); }
  if (!addresses.length || addresses.some(({ address }) => !isPublicBotApiAddress(address))) {
    throw new BotApiHttpError(400, "Bad Request: invalid photo URL");
  }
  return addresses;
}

export function createBotApiPinnedLookup(address: BotApiLookupAddress): BotApiPinnedLookup {
  return ((_hostname: string, options: LookupOptions | BotApiLookupCallback, callback?: BotApiLookupCallback) => {
    const complete = typeof options === "function" ? options : callback;
    if (!complete) throw new TypeError("lookup callback is required");
    if (options && typeof options === "object" && options.all) complete(null, [address]);
    else complete(null, address.address, address.family);
  }) as BotApiPinnedLookup;
}

function downloadPinned(url: URL, address: BotApiLookupAddress): Promise<Uint8Array> {
  return new Promise((resolve, reject) => {
    const request = httpsRequest({
      protocol: "https:",
      hostname: url.hostname,
      port: 443,
      method: "GET",
      path: `${url.pathname}${url.search}`,
      servername: url.hostname,
      headers: { accept: "image/jpeg,image/png,image/webp", "user-agent": "AtumBotAPI/1.1" },
      // Modern Node/Vercel agents request all addresses while performing
      // automatic family selection. Preserve the approved one-address pin in
      // either lookup callback shape instead of returning a scalar as a list.
      lookup: createBotApiPinnedLookup(address),
    }, (response) => {
      const status = response.statusCode ?? 0;
      if (status < 200 || status >= 300) {
        response.resume();
        reject(new BotApiHttpError(400, "Bad Request: failed to get HTTP URL content"));
        return;
      }
      const declared = Number(response.headers["content-length"]);
      if (Number.isFinite(declared) && declared > BOT_API_IMAGE_MAX_BYTES) {
        response.destroy();
        reject(new BotApiHttpError(400, "Bad Request: photo is too large"));
        return;
      }
      const chunks: Buffer[] = [];
      let size = 0;
      response.on("data", (chunk: Buffer | Uint8Array) => {
        const bytes = Buffer.from(chunk);
        size += bytes.byteLength;
        if (size > BOT_API_IMAGE_MAX_BYTES) {
          response.destroy(new BotApiHttpError(400, "Bad Request: photo is too large"));
          return;
        }
        chunks.push(bytes);
      });
      response.on("end", () => {
        if (!size) reject(new BotApiHttpError(400, "Bad Request: invalid photo"));
        else resolve(Buffer.concat(chunks, size));
      });
      response.on("error", reject);
    });
    request.setTimeout(10_000, () => request.destroy(new BotApiHttpError(400, "Bad Request: failed to get HTTP URL content")));
    request.on("error", reject);
    request.end();
  });
}

export interface NormalizedBotApiPhoto {
  bytes: Uint8Array;
  mimeType: "image/jpeg" | "image/png" | "image/webp";
  extension: "jpg" | "png" | "webp";
  width: number;
  height: number;
  sha256: string;
}

export async function normalizeBotApiPhoto(bytes: Uint8Array): Promise<NormalizedBotApiPhoto> {
  if (!bytes.byteLength || bytes.byteLength > BOT_API_IMAGE_MAX_BYTES) {
    throw new BotApiHttpError(400, "Bad Request: photo is too large");
  }
  try {
    const source = sharp(bytes, { animated: false, failOn: "warning", limitInputPixels: BOT_API_IMAGE_MAX_PIXELS });
    const metadata = await source.metadata();
    if (!metadata.width || !metadata.height || metadata.width * metadata.height > BOT_API_IMAGE_MAX_PIXELS) {
      throw new BotApiHttpError(400, "Bad Request: photo has too many pixels");
    }
    const format = metadata.format;
    if (format !== "jpeg" && format !== "png" && format !== "webp") {
      throw new BotApiHttpError(400, "Bad Request: unsupported photo type");
    }
    // Sharp strips EXIF, XMP, GPS, ICC and other metadata unless withMetadata()
    // is requested. Re-encoding also applies EXIF orientation to the pixels.
    const rotated = sharp(bytes, { animated: false, failOn: "warning", limitInputPixels: BOT_API_IMAGE_MAX_PIXELS }).rotate();
    const pipeline = format === "jpeg" ? rotated.jpeg({ quality: 90 })
      : format === "png" ? rotated.png({ compressionLevel: 9 })
        : rotated.webp({ quality: 90 });
    const normalized = await pipeline.toBuffer({ resolveWithObject: true });
    if (!normalized.info.width || !normalized.info.height
      || normalized.info.width * normalized.info.height > BOT_API_IMAGE_MAX_PIXELS) {
      throw new BotApiHttpError(400, "Bad Request: photo has too many pixels");
    }
    if (!normalized.data.byteLength || normalized.data.byteLength > BOT_API_IMAGE_MAX_BYTES) {
      throw new BotApiHttpError(400, "Bad Request: photo is too large");
    }
    const mimeType = format === "jpeg" ? "image/jpeg" : format === "png" ? "image/png" : "image/webp";
    const extension = format === "jpeg" ? "jpg" : format;
    return {
      bytes: normalized.data,
      mimeType,
      extension,
      width: normalized.info.width,
      height: normalized.info.height,
      sha256: createHash("sha256").update(normalized.data).digest("hex"),
    };
  } catch (error) {
    if (error instanceof BotApiHttpError) throw error;
    throw new BotApiHttpError(400, "Bad Request: invalid photo");
  }
}

export interface RemotePhotoDependencies {
  resolve(hostname: string): Promise<BotApiLookupAddress[]>;
  download(url: URL, address: BotApiLookupAddress): Promise<Uint8Array>;
}

const defaults: RemotePhotoDependencies = { resolve: resolvePublicAddresses, download: downloadPinned };

export async function assertPublicBotApiNetworkUrl(
  value: string,
  ownHostnames: ReadonlySet<string>,
  resolve: RemotePhotoDependencies["resolve"] = resolvePublicAddresses,
): Promise<void> {
  const url = validateRemotePhotoUrl(value, ownHostnames);
  const addresses = await resolve(url.hostname);
  if (!addresses.length || addresses.some(({ address }) => !isPublicBotApiAddress(address))) {
    throw new BotApiHttpError(400, "Bad Request: invalid photo URL");
  }
}

export async function fetchRemoteBotApiPhoto(
  value: string,
  ownHostnames: ReadonlySet<string>,
  dependencies: RemotePhotoDependencies = defaults,
): Promise<NormalizedBotApiPhoto> {
  const url = validateRemotePhotoUrl(value, ownHostnames);
  const addresses = await dependencies.resolve(url.hostname);
  if (!addresses.length || addresses.some(({ address }) => !isPublicBotApiAddress(address))) {
    throw new BotApiHttpError(400, "Bad Request: invalid photo URL");
  }
  // The downloader receives the approved address and the original hostname;
  // the production implementation pins lookup to that address while retaining
  // the hostname for TLS SNI and certificate validation.
  const bytes = await dependencies.download(url, addresses[0]!);
  return normalizeBotApiPhoto(bytes);
}
