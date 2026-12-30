import { createHash, timingSafeEqual } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import type { ReadableStream as NodeReadableStream } from "node:stream/web";
import { personalFileReader, type OpenCloudFileConfig, type PersonalFileScope } from "./opencloud-files.ts";
import { sameResource, validResource } from "./workspace-rules.ts";

const UUID = "[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}";
const CONTENT = new RegExp(`^/atum/drive-shares/(${UUID})/content$`, "u");
const METADATA = "/atum/drive-shares/internal/stat";
const digest = (token: string) => createHash("sha256").update(token).digest("hex");

interface DriveShareBrokerConfig {
  supabaseUrl: string;
  supabaseApiKey: string;
  authorityToken: string;
  io: OpenCloudFileConfig;
  metadataKey: string;
}

class Refusal extends Error {
  readonly status: number;
  readonly reason?: string;

  constructor(status: number, reason?: string) {
    super(reason);
    this.status = status;
    this.reason = reason;
  }
}

function fail(status: number, reason?: string): never { throw new Refusal(status, reason); }

function fields(value: unknown): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return fail(503, "provider_unavailable");
  return value as Record<string, unknown>;
}

function scope(value: unknown): PersonalFileScope {
  const item = fields(value);
  if (!validResource(item.resource) || !new RegExp(`^${UUID}$`).test(item.resource.opaque)
    || typeof item.userId !== "string" || !/^[A-Za-z0-9-]{1,255}$/u.test(item.userId)
    || typeof item.username !== "string" || !/^[0-9A-HJKMNP-TV-Z]{26}$/u.test(item.username))
    return fail(503, "provider_unavailable");
  return { resource: item.resource, userId: item.userId, username: item.username };
}

async function json(body: AsyncIterable<Uint8Array> | Iterable<Uint8Array>): Promise<Record<string, unknown>> {
  const parts: Buffer[] = [];
  let length = 0;
  for await (const part of body) {
    length += part.length;
    if (length > 8192) return fail(503, "provider_unavailable");
    parts.push(Buffer.from(part));
  }
  return fields(JSON.parse(Buffer.concat(parts).toString("utf8")));
}

function byteRange(raw: string | undefined, size: number) {
  if (raw === undefined) return null;
  const match = /^bytes=(\d{0,16})-(\d{0,16})$/u.exec(raw);
  if (!match || !size || !match[1] && !match[2]) return fail(416);
  const first = match[1] ? Number(match[1]) : Math.max(0, size - Number(match[2]));
  const last = match[1] && match[2] ? Math.min(size - 1, Number(match[2])) : size - 1;
  if (!Number.isSafeInteger(first) || first > last) return fail(416);
  return { first, last, value: `bytes=${first}-${last}`, expected: `bytes ${first}-${last}/${size}` };
}

export function driveShareBroker(config: DriveShareBrokerConfig, requestImpl = fetch, read = personalFileReader) {
  if (!/^[A-Za-z0-9_-]{43,128}$/u.test(config.metadataKey)) throw Error("invalid_drive_share_metadata_key");
  const secretDigest = Buffer.from(digest(config.metadataKey), "hex");
  const endpoint = new URL("rest/v1/rpc/drive_share_ingress_storage", config.supabaseUrl);

  return async (request: IncomingMessage, response: ServerResponse): Promise<void> => {
    response.setHeader("cache-control", "no-store");
    response.setHeader("x-content-type-options", "nosniff");
    const disconnected = new AbortController();
    response.once("close", () => disconnected.abort());
    const signal = AbortSignal.any([disconnected.signal, AbortSignal.timeout(120_000)]);
    let upstream: Response | undefined;
    try {
      if (request.headers.cookie || request.headers.origin || request.headers["x-atum-principal"]) fail(403);
      const auth = /^Bearer ([^\s]{1,16384})$/u.exec(request.headers.authorization ?? "")?.[1];
      if (request.url === METADATA && request.method === "POST") {
        if (!auth || !timingSafeEqual(Buffer.from(digest(auth), "hex"), secretDigest)) return fail(403);
        const reader = await read(config.io, scope(await json(request)));
        const item = await reader.stat();
        if (!item) return fail(404, "item_unavailable");
        const { name, size, contentType } = item;
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({ name, size, contentType }));
        return;
      }

      const grantId = CONTENT.exec(request.url ?? "")?.[1];
      const token = request.headers["atum-drive-share-grant"];
      if (request.method !== "GET" || !grantId || !auth || typeof token !== "string"
        || !/^[A-Za-z0-9_-]{43}$/u.test(token)) return fail(403, "stream_grant_expired");
      const args = JSON.stringify({ p_grant: grantId, p_token_digest: digest(token), p_session_digest: digest(auth) });
      const authorize = async () => {
        const reply = await requestImpl(endpoint, { method: "POST", redirect: "error", cache: "no-store",
          signal: AbortSignal.any([signal, AbortSignal.timeout(10_000)]),
          headers: { authorization: `Bearer ${config.authorityToken}`, apikey: config.supabaseApiKey,
            "content-type": "application/json", "content-profile": "atum", "accept-profile": "atum" },
          body: args });
        if (!reply.ok) {
          await reply.body?.cancel();
          return fail(503, "provider_unavailable");
        }
        const value = await json((reply.body ?? []) as AsyncIterable<Uint8Array>);
        if (value.error === "matrix_403" && ["share_revoked", "revision_stale", "stream_grant_expired"].includes(String(value.reason)))
          return fail(403, String(value.reason));
        const storage = scope(value.storageScope);
        if (value.schemaVersion !== 1 || value.operation !== "read" || value.grantId !== grantId
          || !Number.isSafeInteger(value.revision) || !validResource(value.resource) || !sameResource(value.resource, storage.resource))
          return fail(503, "provider_unavailable");
        return { storage, revision: value.revision };
      };

      const allowed = await authorize();
      const check = async () => {
        const current = await authorize();
        if (current.revision !== allowed.revision || !sameResource(current.storage.resource, allowed.storage.resource)
          || current.storage.userId !== allowed.storage.userId || current.storage.username !== allowed.storage.username)
          fail(403, "revision_stale");
      };
      const reader = await read(config.io, allowed.storage);
      const item = await reader.stat();
      if (!item) return fail(404, "item_unavailable");
      let range: ReturnType<typeof byteRange>;
      try { range = byteRange(request.headers.range, item.size); }
      catch (error) {
        if (error instanceof Refusal && error.status === 416) response.setHeader("content-range", `bytes */${item.size}`);
        throw error;
      }
      upstream = await reader.download(range?.value, signal, check);
      if ([403, 404, 410].includes(upstream.status)) return fail(404, "item_unavailable");
      const length = range ? range.last - range.first + 1 : item.size;
      if (upstream.status !== (range ? 206 : 200) || range && upstream.headers.get("content-range") !== range.expected
        || upstream.headers.get("content-length") !== String(length)
        || upstream.headers.has("content-encoding")) return fail(503, "provider_unavailable");
      // Recheck after private storage I/O and immediately before releasing this range.
      await check();
      response.writeHead(range ? 206 : 200, {
        "content-type": "application/octet-stream", "content-length": String(length), "accept-ranges": "bytes",
        "content-disposition": "attachment", ...(range ? { "content-range": range.expected } : {}),
      });
      if (!upstream.body) { response.end(); return; }
      await pipeline(Readable.fromWeb(upstream.body as unknown as NodeReadableStream<Uint8Array>), response, { signal });
    } catch (error) {
      if (response.headersSent || response.destroyed) { response.destroy(); return; }
      const { status, reason } = error instanceof Refusal ? error : new Refusal(503, "provider_unavailable");
      response.writeHead(status, { "content-type": "application/json" });
      response.end(JSON.stringify({ schemaVersion: 1, error: `matrix_${status}`, reason }));
    } finally {
      if (upstream?.body && !upstream.body.locked) await upstream.body.cancel().catch(() => {});
    }
  };
}
