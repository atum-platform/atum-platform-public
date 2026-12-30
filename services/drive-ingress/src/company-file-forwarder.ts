import type { IncomingMessage, ServerResponse } from "node:http";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import type { ReadableStream as NodeReadableStream } from "node:stream/web";

const UUID = "[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}";
const ROUTE = new RegExp(`^/atum/company-files/(v2/)?${UUID}(?:/revisions/1)?$`);
const BRAIN = new RegExp(`^/atum/company-files/brain/v1/${UUID}/revisions/[1-9][0-9]{0,8}$`);
// Legacy 1.1 grants are 43-character tokens; the 1.2 (v2) routes carry the opaque upload-session or download-grant UUID.
const BEARER = /^Bearer [A-Za-z0-9_-]{43}$/u;
const BEARER_V2 = new RegExp(`^Bearer ${UUID}$`, "u");
const unavailable = (schemaVersion: 1 | 2) => JSON.stringify({
  schemaVersion, status: 503, headers: { cacheControl: "no-store" },
  body: { errcode: "matrix_unavailable", reason: "provider_unavailable" },
});
const denied = (schemaVersion: 1 | 2) => JSON.stringify({
  schemaVersion, status: 403, headers: { cacheControl: "no-store" },
  body: { errcode: "matrix_denied", reason: "denied" },
});
const UNAVAILABLE = unavailable(1);
const UNAVAILABLE_V2 = unavailable(2);
const DENIED = denied(1);
const DENIED_V2 = denied(2);

export function companyFileForwarder(originValue: string, requestImpl = fetch) {
  const origin = new URL(originValue);
  if (origin.protocol !== "http:" || origin.hostname !== "127.0.0.1" || !origin.port
    || origin.pathname !== "/" || origin.username || origin.password || origin.search || origin.hash)
    throw Error("company_file_forwarder_invalid");

  return async (request: IncomingMessage, response: ServerResponse): Promise<void> => {
    const controller = new AbortController();
    const disconnected = () => { if (!response.writableFinished) controller.abort(); };
    request.on("aborted", disconnected);
    response.on("close", disconnected);
    try {
      let path = "/";
      try { path = new URL(request.url ?? "/", "http://company-files.invalid").pathname; }
      catch { /* An unparseable request target is a closed local refusal. */ }
      const schemaVersion = path.startsWith("/atum/company-files/v2/") ? 2 : 1;
      const brain = BRAIN.test(path);
      const download = brain || path.endsWith("/revisions/1");
      const route = brain ? null : ROUTE.exec(path);
      if ((!brain && !route) || (download ? request.method !== "GET" : request.method !== "PUT")
        || request.headers.cookie || request.headers.origin || request.headers["x-atum-principal"]
        || !((brain || route![1]) ? BEARER_V2 : BEARER).test(request.headers.authorization ?? "")) {
        const payload = schemaVersion === 2 ? DENIED_V2 : DENIED;
        response.writeHead(403, { "cache-control": "private, no-store", "content-type": "application/json",
          "content-length": String(Buffer.byteLength(payload)) });
        response.end(payload);
        return;
      }
      const headers = new Headers({ authorization: request.headers.authorization! });
      if (!download) {
        if (request.headers["content-type"] !== "application/octet-stream"
          || typeof request.headers["content-length"] !== "string" || !/^\d+$/u.test(request.headers["content-length"])) {
          const payload = schemaVersion === 2 ? DENIED_V2 : DENIED;
          response.writeHead(403, { "cache-control": "private, no-store", "content-type": "application/json",
            "content-length": String(Buffer.byteLength(payload)) });
          response.end(payload);
          return;
        }
        headers.set("content-type", "application/octet-stream");
        headers.set("content-length", request.headers["content-length"]);
      }
      try {
        const body = download ? undefined : Readable.toWeb(request) as ReadableStream<Uint8Array>;
        const upstream = await requestImpl(new URL(path, origin), {
          method: request.method, headers, body, redirect: "error", signal: controller.signal,
          ...(body ? { duplex: "half" } : {}),
        } as RequestInit & { duplex?: "half" });
        const responseHeaders: Record<string, string> = { "cache-control": "private, no-store" };
        for (const name of ["content-type", "content-length", "x-atum-company-file-sha256"])
          if (upstream.headers.has(name)) responseHeaders[name] = upstream.headers.get(name)!;
        response.writeHead(upstream.status, responseHeaders);
        if (!upstream.body) { response.end(); return; }
        await pipeline(Readable.fromWeb(upstream.body as unknown as NodeReadableStream<Uint8Array>), response,
          { signal: controller.signal });
      } catch {
        if (response.headersSent || response.destroyed || controller.signal.aborted) { response.destroy(); return; }
        const payload = schemaVersion === 2 ? UNAVAILABLE_V2 : UNAVAILABLE;
        response.writeHead(503, { "cache-control": "private, no-store", "content-type": "application/json",
          "content-length": String(Buffer.byteLength(payload)) });
        response.end(payload);
      }
    } finally {
      controller.abort();
      request.off("aborted", disconnected);
      response.off("close", disconnected);
    }
  };
}
