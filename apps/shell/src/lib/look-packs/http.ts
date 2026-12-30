import "server-only";

import { createHash } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import { readLookGallery, readStoredLookAsset } from "./repository";

const SHA256 = /^[a-f0-9]{64}$/u;
function etagMatches(request: Request, etag: string) {
  return (request.headers.get("if-none-match") ?? "").split(",").some(value => value.trim().replace(/^W\//u, "") === etag);
}

export async function serveLookAsset(request: Request, sha256: string, client: SupabaseClient | null) {
  if (!new Set(["GET", "HEAD"]).has(request.method) || new URL(request.url).search || !SHA256.test(sha256)) {
    return Response.json({ error: "invalid_request" }, { status: 400, headers: { "Cache-Control": "no-store" } });
  }
  if (!client) return Response.json({ error: "temporarily_unavailable" }, { status: 503, headers: { "Cache-Control": "no-store" } });
  try {
    const asset = await readStoredLookAsset(client, sha256);
    if (!asset) return Response.json({ error: "not_found" }, { status: 404, headers: { "Cache-Control": "no-store" } });
    const etag = `"sha256-${sha256}"`;
    const headers: Record<string, string> = {
      "Cache-Control": "public, max-age=31536000, immutable",
      "Content-Type": asset.metadata.mime,
      "X-Content-Type-Options": "nosniff",
      "Cross-Origin-Resource-Policy": "cross-origin",
      ETag: etag,
    };
    if (asset.metadata.mime === "image/svg+xml") {
      headers["Content-Security-Policy"] = "default-src 'none'; style-src 'unsafe-inline'; sandbox";
    }
    if (etagMatches(request, etag)) return new Response(null, { status: 304, headers });
    if (request.method === "HEAD") return new Response(null, { status: 200, headers });
    return new Response(asset.bytes, { status: 200, headers });
  } catch (error) {
    if (error instanceof Error && error.message === "look_asset_digest_mismatch") {
      return Response.json({ error: "asset_integrity_failed", retryable: false }, {
        status: 500, headers: { "Cache-Control": "no-store" },
      });
    }
    return Response.json({ error: "temporarily_unavailable" }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }
}

export async function serveLookGallery(request: Request, client: SupabaseClient | null) {
  if (!new Set(["GET", "HEAD"]).has(request.method) || new URL(request.url).search) {
    return Response.json({ error: "invalid_request" }, { status: 400, headers: { "Cache-Control": "no-store" } });
  }
  if (!client) return Response.json({ error: "temporarily_unavailable" }, { status: 503, headers: { "Cache-Control": "no-store" } });
  try {
    const gallery = await readLookGallery(client);
    const body = JSON.stringify(gallery);
    const digest = createHash("sha256").update(body).digest("hex");
    const etag = `"sha256-${digest}"`;
    const headers = { "Cache-Control": "public, max-age=300, stale-while-revalidate=3600", "Content-Type": "application/json",
      "X-Content-Type-Options": "nosniff", ETag: etag };
    if (etagMatches(request, etag)) return new Response(null, { status: 304, headers });
    if (request.method === "HEAD") return new Response(null, { status: 200, headers });
    return new Response(body, { status: 200, headers });
  } catch {
    return Response.json({ error: "temporarily_unavailable" }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }
}
