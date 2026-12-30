import { createHash } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";

import { companyFileStorage, stagingPathFor, type CompanyFileStorageConfig } from "./company-file-storage.ts";
import { BoundedStagedSpaces, DEFAULT_MAX_STAGED_SPACES } from "./company-file-sweeper.ts";
import { validResource, type ResourceId } from "./workspace-rules.ts";

const UUID = "[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}";
const ROUTE = new RegExp(`^/atum/company-files/(${UUID})(?:/revisions/(1))?$`);
// Team Space files 1.2 (0279): the opaque upload-session or download-grant ID is the bearer; the SQL
// recheck binds it to the file and the viewer's live audience. The legacy route above is unchanged.
const ROUTE_V2 = new RegExp(`^/atum/company-files/v2/(${UUID})(?:/revisions/(1))?$`);
const REASONS_V2 = new Set(["audience_revoked", "target_mismatch", "admission_epoch_stale", "audience_generation_stale"]);
const MAX_BYTES = 20 * 1024 * 1024;
const TEXT_BYTES = 512 * 1024;
const TEXT_MEDIA = new Set(["text/plain", "text/markdown", "text/csv", "text/tab-separated-values",
  "application/json", "application/xml", "text/xml"]);

export function companyFileSearchText(bytes: Buffer, contentType: string): string | null {
  if (!TEXT_MEDIA.has(contentType) || bytes.length > TEXT_BYTES) return null;
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes).replaceAll("\u0000", " ");
  } catch {
    return null;
  }
}

export interface CompanyFileBrokerConfig {
  supabaseUrl: string;
  supabaseApiKey: string;
  authorityToken: string;
  storage: CompanyFileStorageConfig;
  /** The `atum_drive_ingress` credential (public gateway key + its role JWT) for the 0279 `_v12` functions; absent answers every v2 route 503. */
  ingress?: { apiKey: string; authorityToken: string };
  /** Receives each Space a v2 upload stages into, so the sweeper knows where staging objects can exist. */
  stagedSpaces?: Set<string> | BoundedStagedSpaces;
  indexText?: boolean;
}

interface CompanyFileAuthority {
  operation: "upload" | "download";
  fileId: string;
  revision: 1;
  spaceId: string;
  targetPath: string;
  name: string;
  contentType: string;
  size: number;
  sha256: string;
  resource: ResourceId | null;
  etag: string | null;
}

interface CompanyFileAuthorityV2 {
  fileId: string;
  uploadSessionId: string | null;
  spaceId: string;
  targetPath: string;
  contentType: string;
  size: number;
  sha256: string;
  resource: ResourceId | null;
  etag: string | null;
}

class CompanyFileRefusalV2 extends Error {
  status: 400 | 403 | 409 | 503;
  reason: string;
  constructor(status: 400 | 403 | 409 | 503, reason: string) {
    super(`company_file_${reason}`);
    this.status = status;
    this.reason = reason;
  }
}

async function body(request: AsyncIterable<Uint8Array> | Iterable<Uint8Array>, maximum: number, exact?: number): Promise<Buffer> {
  const into = exact === undefined ? null : Buffer.allocUnsafe(exact);
  const parts: Buffer[] = [];
  let size = 0;
  for await (const part of request) {
    size += part.length;
    if (size > maximum || into && size > into.length) throw Error("company_file_size_limit");
    if (into) into.set(part, size - part.length); else parts.push(Buffer.from(part));
  }
  if (into) {
    if (size !== into.length) throw Error("company_file_size_limit");
    return into;
  }
  return Buffer.concat(parts, size);
}

function token(request: IncomingMessage): string {
  if (request.headers.cookie || request.headers.origin || request.headers["x-atum-principal"])
    throw Error("company_file_denied");
  const found = /^Bearer ([A-Za-z0-9_-]{43})$/u.exec(request.headers.authorization ?? "");
  if (!found) throw Error("company_file_denied");
  return found[1]!;
}

function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function authority(value: unknown, fileId: string, operation: "upload" | "download"): CompanyFileAuthority {
  const keys = ["schemaVersion", "operation", "fileId", "revision", "companyId", "channelId", "roomId",
    "spaceId", "rootResource", "targetPath", "name", "contentType", "size", "sha256", "resource", "etag"];
  if (!record(value) || Object.keys(value).sort().join(",") !== keys.sort().join(",")
    || value.schemaVersion !== 1 || value.operation !== operation || value.fileId !== fileId
    || value.revision !== 1 || typeof value.spaceId !== "string" || !/^[!-~]{1,512}$/u.test(value.spaceId)
    || typeof value.companyId !== "string" || !new RegExp(`^${UUID}$`).test(value.companyId)
    || typeof value.channelId !== "string" || !new RegExp(`^${UUID}$`).test(value.channelId)
    || typeof value.roomId !== "string" || !/^![!-9;-~]{1,255}:[!-~]{1,255}$/u.test(value.roomId)
    || !validResource(value.rootResource)
    || typeof value.targetPath !== "string" || !/^Attachments\/[a-f0-9-]{36}\/[a-f0-9-]{36}$/u.test(value.targetPath)
    || typeof value.name !== "string" || [...value.name].length < 1 || [...value.name].length > 255
    || typeof value.contentType !== "string" || !/^[A-Za-z0-9!#$&^_.+-]{1,64}\/[A-Za-z0-9!#$&^_.+-]{1,63}$/u.test(value.contentType)
    || !Number.isSafeInteger(value.size) || Number(value.size) < 0 || Number(value.size) > MAX_BYTES
    || typeof value.sha256 !== "string" || !/^[a-f0-9]{64}$/u.test(value.sha256)) throw Error("company_file_authority_invalid");
  if (operation === "upload") {
    if (value.resource !== null || value.etag !== null) throw Error("company_file_authority_invalid");
  } else if (!validResource(value.resource) || typeof value.etag !== "string" || !/^[!-~]{1,512}$/u.test(value.etag))
    throw Error("company_file_authority_invalid");
  return value as unknown as CompanyFileAuthority;
}

function authorityV2(value: unknown, fileId: string, operation: "upload" | "download"): CompanyFileAuthorityV2 {
  const keys = operation === "upload"
    ? ["schemaVersion", "fileId", "uploadSessionId", "companyId", "audienceKind", "audienceTarget", "spaceId", "rootResource",
      "targetPath", "name", "contentType", "size", "sha256"]
    : ["schemaVersion", "fileId", "spaceId", "rootResource", "resource", "etag", "name", "contentType", "size", "sha256"];
  const uuid = (item: unknown) => typeof item === "string" && new RegExp(`^${UUID}$`).test(item);
  if (!record(value) || Object.keys(value).sort().join(",") !== keys.sort().join(",")
    || value.schemaVersion !== 2 || value.fileId !== fileId || typeof value.spaceId !== "string"
    || !/^[!-~]{1,512}$/u.test(value.spaceId) || !validResource(value.rootResource)
    || typeof value.name !== "string" || [...value.name].length < 1 || [...value.name].length > 255
    || typeof value.contentType !== "string" || !/^[A-Za-z0-9!#$&^_.+-]{1,64}\/[A-Za-z0-9!#$&^_.+-]{1,63}$/u.test(value.contentType)
    || !Number.isSafeInteger(value.size) || Number(value.size) < 0 || Number(value.size) > MAX_BYTES
    || typeof value.sha256 !== "string" || !/^[a-f0-9]{64}$/u.test(value.sha256)) throw Error("company_file_authority_invalid");
  if (operation === "upload") {
    if (!uuid(value.uploadSessionId) || !uuid(value.companyId) || !uuid(value.audienceTarget)
      || value.audienceKind !== "channel" && value.audienceKind !== "conversation"
      || value.targetPath !== `Attachments/v2/${value.audienceKind}/${value.audienceTarget}/${fileId}`)
      throw Error("company_file_authority_invalid");
  } else if (!validResource(value.resource) || typeof value.etag !== "string" || !/^[!-~]{1,512}$/u.test(value.etag))
    throw Error("company_file_authority_invalid");
  return {
    fileId, uploadSessionId: operation === "upload" ? String(value.uploadSessionId) : null,
    spaceId: value.spaceId, targetPath: operation === "upload" ? String(value.targetPath) : "",
    contentType: value.contentType, size: Number(value.size), sha256: value.sha256,
    resource: operation === "download" ? value.resource as ResourceId : null,
    etag: operation === "download" ? String(value.etag) : null,
  };
}

export function companyFileBroker(config: CompanyFileBrokerConfig, requestImpl = fetch,
  storageFactory: typeof companyFileStorage = companyFileStorage) {
  const rpc = async (name: "company_drive_file_ingress_check" | "company_drive_file_ingress_settle", input: object) => {
    const response = await requestImpl(new URL(`rest/v1/rpc/${name}`, config.supabaseUrl), {
      method: "POST", redirect: "error", cache: "no-store", signal: AbortSignal.timeout(10_000),
      headers: { authorization: `Bearer ${config.authorityToken}`, apikey: config.supabaseApiKey,
        "content-type": "application/json", accept: "application/json",
        "content-profile": "atum", "accept-profile": "atum" },
      body: JSON.stringify(input),
    });
    const bytes = await body(response.body ?? [], 65_536);
    if (!response.ok) throw Error(response.status >= 500 ? "company_file_unavailable" : "company_file_denied");
    try {
      const value = JSON.parse(bytes.toString("utf8"));
      return Array.isArray(value) ? value[0] : value;
    } catch { throw Error("company_file_unavailable"); }
  };

  const rpcV2 = async (name: string, input: object): Promise<unknown> => {
    if (!config.ingress) throw new CompanyFileRefusalV2(503, "provider_unavailable");
    let reply: Response;
    try {
      reply = await requestImpl(new URL(`rest/v1/rpc/${name}`, config.supabaseUrl), {
        method: "POST", redirect: "error", cache: "no-store", signal: AbortSignal.timeout(10_000),
        headers: { authorization: `Bearer ${config.ingress.authorityToken}`, apikey: config.ingress.apiKey,
          "content-type": "application/json", accept: "application/json",
          "content-profile": "atum", "accept-profile": "atum" },
        body: JSON.stringify(input),
      });
    } catch { throw new CompanyFileRefusalV2(503, "provider_unavailable"); }
    let parsed: unknown;
    try { parsed = JSON.parse((await body(reply.body ?? [], 65_536)).toString("utf8")); }
    catch { throw new CompanyFileRefusalV2(503, "provider_unavailable"); }
    if (!reply.ok) {
      // PostgREST carries the SQL message: 42501/audience_revoked -> 403, PT409 target/generation -> 409, PT503 -> 503.
      const message = record(parsed) && typeof parsed.message === "string" ? parsed.message : "";
      if (reply.status >= 500) throw new CompanyFileRefusalV2(503, "provider_unavailable");
      if (REASONS_V2.has(message)) throw new CompanyFileRefusalV2(message === "audience_revoked" ? 403 : 409, message);
      throw new CompanyFileRefusalV2(403, "denied");
    }
    return Array.isArray(parsed) ? parsed[0] : parsed;
  };

  const indexText = async (version: 1 | 2, allowed: CompanyFileAuthority | CompanyFileAuthorityV2,
    credential: string, bytes: Buffer) => {
    if (!config.indexText || !config.ingress) return;
    const text = companyFileSearchText(bytes, allowed.contentType);
    if (text === null) return;
    // Settlement binds the text to verified, immutable bytes.
    try {
      const ok = await rpcV2("team_space_index_file", { p_file: allowed.fileId, p_version: version,
        p_credential: credential, p_sha256: allowed.sha256, p_text: text });
      if (ok !== true) throw Error("company_file_index_unavailable");
    } catch {
      // The provisioner backfills published files whose index write was interrupted.
      console.warn("company_file_search_index_retry");
    }
  };

  const handleV2 = async (request: IncomingMessage, response: ServerResponse, fileId: string, download: boolean) => {
    try {
      if (download ? request.method !== "GET"
        : request.method !== "PUT" || request.headers["content-type"] !== "application/octet-stream")
        throw new CompanyFileRefusalV2(403, "denied");
      if (request.headers.cookie || request.headers.origin || request.headers["x-atum-principal"])
        throw new CompanyFileRefusalV2(403, "denied");
      const credential = new RegExp(`^Bearer (${UUID})$`).exec(request.headers.authorization ?? "")?.[1];
      if (!credential) throw new CompanyFileRefusalV2(403, "denied");
      let allowed: CompanyFileAuthorityV2;
      try {
        allowed = download
          ? authorityV2(await rpcV2("company_drive_file_download_check_v12", { p_grant: credential, p_file: fileId }), fileId, "download")
          : authorityV2(await rpcV2("company_drive_file_ingress_check_v12", { p_upload_session: credential, p_file: fileId }), fileId, "upload");
      } catch (error) {
        if (error instanceof CompanyFileRefusalV2) throw error;
        throw new CompanyFileRefusalV2(503, "provider_unavailable");
      }
      const storage = await storageFactory(config.storage);
      if (!download) {
        // The check answers for exactly the session presented; a different session's authority is never used here.
        if (allowed.uploadSessionId !== credential) throw new CompanyFileRefusalV2(403, "denied");
        const declared = request.headers["content-length"];
        if (typeof declared !== "string" || !/^\d+$/u.test(declared) || Number(declared) !== allowed.size)
          throw new CompanyFileRefusalV2(403, "denied");
        const bytes = await body(request, MAX_BYTES, allowed.size);
        // Bytes go to a staging path first and reach the final path only verified, by one non-replacing move; the
        // final path therefore never holds a partial object, and a retry finds either the final object or the staged one.
        const stagedSpaces = config.stagedSpaces;
        if (stagedSpaces && !(stagedSpaces instanceof BoundedStagedSpaces)) {
          if (stagedSpaces.has(allowed.spaceId)) {
            stagedSpaces.delete(allowed.spaceId);
          } else if (stagedSpaces.size >= DEFAULT_MAX_STAGED_SPACES) {
            const oldest = stagedSpaces.values().next().value;
            if (oldest !== undefined) stagedSpaces.delete(oldest);
          }
          stagedSpaces.add(allowed.spaceId);
        }
        const result = await storage.upload(allowed.spaceId, allowed.targetPath, bytes, allowed.sha256,
          stagingPathFor(fileId, credential)).finally(() => {
            // A sweep may have observed an empty folder while this upload
            // was starting. Track even a rejected write with unknown outcome.
            if (stagedSpaces instanceof BoundedStagedSpaces) stagedSpaces.add(allowed.spaceId);
          });
        if (result.state === "conflict") throw new CompanyFileRefusalV2(409, "version_conflict");
        // An uncertain write is not settled: the file stays `uploading`, so a retry within the session reconciles by
        // the deterministic path and hash. Only an upload that expires turns `failed`.
        if (result.state !== "ready") throw new CompanyFileRefusalV2(503, "provider_unavailable");
        const settled = await rpcV2("company_drive_file_ingress_settle_v12", {
          p_upload_session: credential, p_file: fileId, p_result: "uploaded", p_resource: result.resource,
          p_etag: result.etag, p_observed_size: bytes.length, p_observed_content_type: allowed.contentType,
          p_observed_sha256: allowed.sha256,
        });
        if (settled !== true) throw new CompanyFileRefusalV2(503, "provider_unavailable");
        await indexText(2, allowed, credential, bytes);
        const payload = '{"schemaVersion":2,"state":"uploaded"}';
        response.writeHead(200, { "content-type": "application/json", "content-length": String(Buffer.byteLength(payload)) });
        response.end(payload);
        return;
      }
      const bytes = await storage.download(allowed.spaceId, allowed.resource!, allowed.etag!, allowed.size, allowed.sha256);
      response.writeHead(200, { "content-type": allowed.contentType, "content-length": String(bytes.length),
        "x-atum-company-file-sha256": allowed.sha256 });
      response.end(bytes);
    } catch (error) {
      if (response.headersSent || response.destroyed) { response.destroy(); return; }
      const code = error instanceof Error ? error.message : "";
      const refusal = error instanceof CompanyFileRefusalV2 ? error
        : code === "company_file_version_changed" || code === "company_file_metadata_mismatch"
          ? new CompanyFileRefusalV2(409, "version_conflict")
          : code === "company_file_size_limit" ? new CompanyFileRefusalV2(400, "invalid")
            : new CompanyFileRefusalV2(503, "provider_unavailable");
      const errcode = ({ 400: "matrix_invalid", 403: "matrix_denied", 409: "matrix_conflict", 503: "matrix_unavailable" } as const)[refusal.status];
      const payload = JSON.stringify({
        schemaVersion: 2, status: refusal.status, headers: { cacheControl: "no-store" }, body: { errcode, reason: refusal.reason },
      });
      response.writeHead(refusal.status, { "content-type": "application/json", "content-length": String(Buffer.byteLength(payload)) });
      response.end(payload);
    }
  };

  return async (request: IncomingMessage, response: ServerResponse): Promise<void> => {
    response.setHeader("cache-control", "private, no-store");
    const v2 = ROUTE_V2.exec(new URL(request.url ?? "/", "http://company-files.invalid").pathname);
    if (v2) return handleV2(request, response, v2[1]!, v2[2] === "1");
    try {
      const route = ROUTE.exec(new URL(request.url ?? "/", "http://company-files.invalid").pathname);
      if (!route) throw Error("company_file_denied");
      const fileId = route[1]!;
      const operation = route[2] === "1" ? "download" : "upload";
      if (operation === "upload"
        ? request.method !== "PUT" || request.headers["content-type"] !== "application/octet-stream"
        : request.method !== "GET") throw Error("company_file_denied");
      const rawToken = token(request);
      const tokenDigest = createHash("sha256").update(rawToken).digest("hex");
      const allowed = authority(await rpc("company_drive_file_ingress_check", {
        p_token_digest: tokenDigest, p_file: fileId, p_operation: operation,
      }), fileId, operation);
      const storage = await storageFactory(config.storage);

      if (operation === "upload") {
        const declared = request.headers["content-length"];
        if (typeof declared !== "string" || !/^\d+$/u.test(declared) || Number(declared) !== allowed.size)
          throw Error("company_file_denied");
        const bytes = await body(request, MAX_BYTES, allowed.size);
        const result = await storage.upload(allowed.spaceId, allowed.targetPath, bytes, allowed.sha256);
        if (result.state === "conflict") throw Error("company_file_version_changed");
        const settled = await rpc("company_drive_file_ingress_settle", {
          p_token_digest: tokenDigest, p_file: fileId, p_result: result.state === "ready" ? "ready" : "unknown",
          p_resource: result.state === "ready" ? result.resource : null,
          p_etag: result.state === "ready" ? result.etag : null,
          p_observed_size: result.state === "ready" ? bytes.length : null,
          p_observed_content_type: result.state === "ready" ? allowed.contentType : null,
          p_observed_sha256: result.state === "ready" ? allowed.sha256 : null,
        });
        if (!record(settled) || settled.state !== "ready") throw Error("company_file_unavailable");
        await indexText(1, allowed, tokenDigest, bytes);
        const payload = '{"state":"ready"}';
        response.writeHead(200, { "content-type": "application/json", "content-length": String(Buffer.byteLength(payload)) });
        response.end(payload);
        return;
      }

      const bytes = await storage.download(allowed.spaceId, allowed.resource!, allowed.etag!, allowed.size, allowed.sha256);
      response.writeHead(200, { "content-type": allowed.contentType, "content-length": String(bytes.length),
        "x-atum-company-file-sha256": allowed.sha256 });
      response.end(bytes);
    } catch (error) {
      if (response.headersSent || response.destroyed) { response.destroy(); return; }
      const code = error instanceof Error ? error.message : "company_file_unavailable";
      const status = code === "company_file_version_changed" || code === "company_file_metadata_mismatch" ? 409
        : code === "company_file_unavailable" || code === "company_file_authority_invalid"
          || code === "company_file_endpoint_invalid" || code.startsWith("cs3_") ? 503
          : code === "company_file_size_limit" ? 400 : 403;
      const errcode = ({ 400: "matrix_invalid", 403: "matrix_denied", 409: "matrix_conflict", 503: "matrix_unavailable" } as const)[status];
      const reason = status === 409 ? "version_conflict" : status === 503 ? "provider_unavailable"
        : status === 400 ? "invalid" : "denied";
      const payload = JSON.stringify({
        schemaVersion: 1, status, headers: { cacheControl: "no-store" }, body: { errcode, reason },
      });
      response.writeHead(status, { "content-type": "application/json", "content-length": String(Buffer.byteLength(payload)) });
      response.end(payload);
    }
  };
}
