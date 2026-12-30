import { createHash } from "node:crypto";
import { authenticate, fields, nested, OpenCloudPrivateError, rpc, stringField, text,
  type Fields, type OpenCloudPrivateConfig } from "./opencloud-private.ts";

// Internal transport only. No route or sandbox receives these credentials.
export interface OpenCloudFileConfig extends OpenCloudPrivateConfig { dataOrigin: string; }
export interface ResourceId { storage: string; space: string; opaque: string; }
export interface FileAuthorization {
  principal: string;
  userId: string;
  username: string;
  personalSpaceId: string;
  resource: ResourceId;
  etag: string | null;
  size: number;
  mode: "read" | "create" | "replace";
  leafName?: string;
}
/** Returns current DA-owned facts, or throws on expiry, stop, revoke or lease loss. */
export type FileAuthorityCheck = () => Promise<FileAuthorization>;
export type FileAdmission = (payload: {sha256:string;size:number}) => Promise<FileAuthorization>;
export interface FileReceipt { resource: ResourceId; etag: string; size: number; sha256: string; }
export type FileWriteResult = { state: "committed"; receipt: FileReceipt }
  | { state: "conflict" | "unknown" };
const MAX_BYTES = 5 * 1024 * 1024;
const MAX_PRIVATE_SESSIONS = 1024;
const PRIVATE_SESSION_SKEW_MS = 5_000;
const privateSessions = new Map<string, { token: string; user: Fields; until: number }>();

function jwtExpiryMs(token: string): number | null {
  const parts = token.split(".");
  if (parts.length !== 3 || !parts[1]) return null;
  try {
    const { exp } = JSON.parse(Buffer.from(parts[1], "base64url").toString("utf8"));
    return typeof exp === "number" && Number.isFinite(exp) ? exp * 1000 : null;
  } catch {
    return null;
  }
}

async function cachedAuthenticate(config: OpenCloudFileConfig, userId: string, username: string) {
  const key = `${config.gatewayUrl}\0${userId}\0${username}`;
  const now = Date.now();
  const cached = privateSessions.get(key);
  if (cached) {
    if (cached.until > now + PRIVATE_SESSION_SKEW_MS) {
      privateSessions.delete(key);
      privateSessions.set(key, cached);
      return { token: cached.token, user: cached.user };
    }
    privateSessions.delete(key);
  }
  const auth = await authenticate(config, "machine", `userid:${userId}`, config.machineAuthKey);
  if (text(nested(auth.user, 1), 2) !== userId || text(auth.user, 2) !== username) fail("cs3_identity_mismatch");
  const expMs = jwtExpiryMs(auth.token);
  if (expMs !== null && expMs > now + PRIVATE_SESSION_SKEW_MS) {
    privateSessions.delete(key);
    while (privateSessions.size >= MAX_PRIVATE_SESSIONS) {
      const oldest = privateSessions.keys().next().value;
      if (oldest === undefined) break;
      privateSessions.delete(oldest);
    }
    privateSessions.set(key, { token: auth.token, user: auth.user, until: Math.min(expMs, now + 3600_000) });
  }
  return auth;
}

function responseSha256(headers: Headers): string | null {
  const oc = headers.get("oc-checksum");
  if (oc) {
    for (const part of oc.split(/[,\s]+/)) {
      const match = /^sha256:([a-f0-9]{64})$/i.exec(part.trim());
      if (match) return match[1]!.toLowerCase();
    }
  }
  const direct = headers.get("x-checksum-sha256");
  if (direct && /^[a-f0-9]{64}$/i.test(direct.trim())) return direct.trim().toLowerCase();
  return null;
}

const opaque = (v: unknown): v is string => typeof v === "string" && /^[!-~]{1,512}$/.test(v);
const fail = (code: string): never => { throw new OpenCloudPrivateError(code); };
const sameId = (a: ResourceId, b: ResourceId) => a.storage === b.storage && a.space === b.space && a.opaque === b.opaque;
const status = (v: Fields) => Number(nested(v, 1).get(1));
const resource = (id: ResourceId) => Buffer.concat([stringField(1,id.storage),stringField(2,id.opaque),stringField(3,id.space)]);
const reference = (id: ResourceId, leafName?: string) => Buffer.concat([stringField(1,resource(id)),stringField(2,leafName ? `./${leafName}` : ".")]);

function checked(value: FileAuthorization): FileAuthorization {
  if (!value || !opaque(value.principal) || !opaque(value.userId) || !/^[0-9A-HJKMNP-TV-Z]{26}$/.test(value.username)
      || !value.resource || ![value.resource.storage,value.resource.space,value.resource.opaque].every(opaque)
      || value.personalSpaceId !== `${value.resource.storage}$${value.resource.space}`
      || !Number.isSafeInteger(value.size) || value.size < 0 || value.size > MAX_BYTES
      || !["read","create","replace"].includes(value.mode)) fail("file_authority_invalid");
  if (value.mode === "create") {
    if (value.etag !== null || typeof value.leafName !== "string" || !/^[^\x00-\x1f\x7f/\\]{1,128}$/.test(value.leafName)
        || [".",".."].includes(value.leafName)) fail("file_authority_invalid");
  } else if (!opaque(value.etag) || value.leafName !== undefined) fail("file_authority_invalid");
  // Own the immutable copy so later mutation cannot redirect the operation.
  return {...value,resource:{...value.resource}};
}

function privateEndpoint(config: OpenCloudFileConfig, value: string): URL {
  let destination: URL, origin: URL;
  try { destination = new URL(value); origin = new URL(config.dataOrigin); }
  catch { return fail("file_endpoint_invalid"); }
  if (!["http:","https:"].includes(origin.protocol) || origin.pathname !== "/" || origin.search || origin.hash
      || origin.username || origin.password || destination.origin !== origin.origin
      || destination.username || destination.password || destination.hash) fail("file_endpoint_invalid");
  return destination;
}

async function bounded(response: Response, maximum: number): Promise<Buffer> {
  const length = response.headers.get("content-length");
  if (length !== null && (!/^\d+$/.test(length) || Number(length) > maximum)) {
    await response.body?.cancel(); fail("file_size_limit");
  }
  if (!response.body) return Buffer.alloc(0);
  const reader = response.body.getReader(), chunks: Buffer[] = []; let size = 0;
  try {
    while (true) {
      const item = await reader.read(); if (item.done) break;
      size += item.value.length;
      if (size > maximum) { await reader.cancel(); fail("file_size_limit"); }
      chunks.push(Buffer.from(item.value));
    }
    return Buffer.concat(chunks);
  } finally { reader.releaseLock(); }
}

function metadata(result: Fields, expected: FileAuthorization, expectedId?: ResourceId): Omit<FileReceipt,"sha256"> {
  if (status(result) !== 1) fail("file_stat_rejected");
  const info = nested(result,3), raw = nested(info,3);
  const id = {storage:text(raw,1),space:text(raw,3),opaque:text(raw,2)};
  const size = Number(info.get(10)), etag = text(info,5);
  if (id.storage !== expected.resource.storage || id.space !== expected.resource.space || !Object.values(id).every(opaque)
      || expectedId && !sameId(id,expectedId) || text(nested(info,11),2) !== expected.userId
      || !opaque(etag) || !Number.isSafeInteger(size) || size < 0 || size > MAX_BYTES) fail("file_metadata_mismatch");
  return {resource:id,etag,size};
}

/** One bounded private operation; every network step obtains current authority. */
async function session(config: OpenCloudFileConfig, initial: FileAuthorization, check: FileAuthorityCheck) {
  const guard = async () => {
    const current = checked(await check());
    if (current.principal !== initial.principal || current.userId !== initial.userId || current.username !== initial.username
        || current.personalSpaceId !== initial.personalSpaceId || !sameId(current.resource,initial.resource)
        || current.etag !== initial.etag || current.size !== initial.size || current.mode !== initial.mode
        || current.leafName !== initial.leafName) fail("file_authority_changed");
  };
  await guard();
  const auth = await cachedAuthenticate(config, initial.userId, initial.username);
  const call = async (method: "Stat" | "InitiateFileDownload" | "InitiateFileUpload", payload: Buffer) => {
    await guard(); return rpc(config,method,payload,auth.token);
  };
  const download = async (stat: Omit<FileReceipt,"sha256">) => {
    const ticket = await call("InitiateFileDownload",stringField(2,reference(stat.resource)));
    if (status(ticket) !== 1) fail("file_download_rejected");
    const protocol = nested(ticket,3);
    if (text(protocol,2) !== "spaces") fail("file_protocol_invalid");
    const destination = privateEndpoint(config,text(protocol,3));
    await guard();
    const response = await fetch(destination,{redirect:"error",signal:AbortSignal.timeout(10000),
      headers:{"x-access-token":auth.token,"X-Reva-Transfer":text(protocol,4)}});
    if (response.status !== 200) { await response.body?.cancel(); fail("file_download_rejected"); }
    const bytes = await bounded(response,stat.size);
    if (bytes.length !== stat.size) fail("file_metadata_mismatch");
    const after = metadata(await call("Stat",stringField(2,reference(stat.resource))),initial,stat.resource);
    if (after.etag !== stat.etag || after.size !== stat.size) fail("file_version_changed");
    return {bytes,receipt:{...stat,sha256:createHash("sha256").update(bytes).digest("hex")}};
  };
  return {guard,call,download,token:auth.token};
}

export async function readGrantedFile(config: OpenCloudFileConfig, check: FileAuthorityCheck): Promise<{bytes:Buffer;receipt:FileReceipt}> {
  const grant = checked(await check());
  if (grant.mode !== "read") fail("file_authority_invalid");
  const client = await session(config,grant,check);
  const before = metadata(await client.call("Stat",stringField(2,reference(grant.resource))),grant,grant.resource);
  if (before.etag !== grant.etag || before.size !== grant.size) fail("file_version_changed");
  return client.download(before);
}

/**
 * `admit` must durably consume one write authorization before returning. This
 * function never retries it. Its caller must retain `unknown` durably; a later
 * hash match cannot prove that this operation wrote the file.
 */
export async function commitGrantedFile(config: OpenCloudFileConfig, bytes: Buffer,
  admit: FileAdmission, check: FileAuthorityCheck): Promise<FileWriteResult> {
  if (!Buffer.isBuffer(bytes) || bytes.length > MAX_BYTES) fail("file_size_limit");
  // Retain the exact payload before admission crosses an asynchronous boundary.
  const payload = Buffer.from(bytes);
  const expectedSha256 = createHash("sha256").update(payload).digest("hex");
  const grant = checked(await admit({sha256:expectedSha256,size:payload.length}));
  if (grant.mode === "read" || grant.size !== payload.length) fail("file_authority_invalid");
  try {
    const client = await session(config,grant,check);
    const ref = reference(grant.resource,grant.leafName);
    if (grant.mode === "create") {
      // The selected parent must itself belong to the mapped personal owner.
      metadata(await client.call("Stat",stringField(2,reference(grant.resource))),grant,grant.resource);
    }
    const before = await client.call("Stat",stringField(2,ref));
    if (grant.mode === "create") {
      if (status(before) === 1) return {state:"conflict"};
      if (status(before) !== 6) return {state:"unknown"};
    } else {
      const prior = metadata(before,grant,grant.resource);
      if (prior.etag !== grant.etag) return {state:"conflict"};
    }
    const uploadLength = stringField(1,Buffer.concat([stringField(1,"Upload-Length"),
      stringField(2,Buffer.concat([stringField(1,"plain"),stringField(2,String(payload.length))]))]));
    const ticket = await client.call("InitiateFileUpload",Buffer.concat([stringField(1,uploadLength),stringField(2,ref),
      grant.mode === "create" ? Buffer.from([24,1]) : stringField(4,grant.etag!)]));
    if (status(ticket) === 12) return {state:"conflict"};
    if (status(ticket) !== 1) return {state:"unknown"};
    const options = ticket.get(-3);
    if (!Array.isArray(options)) return fail("file_protocol_invalid");
    const simple = options.map(fields).filter(option => text(option,2) === "simple");
    if (simple.length !== 1) fail("file_protocol_invalid");
    const destination = privateEndpoint(config,text(simple[0]!,3));
    await client.guard();
    const response = await fetch(destination,{method:"PUT",body:payload,redirect:"error",signal:AbortSignal.timeout(10000),
      headers:{"x-access-token":client.token,"X-Reva-Transfer":text(simple[0]!,5),"Content-Type":"application/octet-stream"}});
    await bounded(response,65536);
    if ([409,412].includes(response.status)) return {state:"conflict"};
    if (response.status !== 200) return {state:"unknown"};
    const result = metadata(await client.call("Stat",stringField(2,ref)),grant,
      grant.mode === "replace" ? grant.resource : undefined);
    if (result.size !== payload.length || grant.mode === "replace" && result.etag === grant.etag) return {state:"unknown"};
    // When OpenCloud's PUT response already certifies the exact SHA-256 and ETag matches
    // the post-PUT Stat, skip re-downloading the entire file body to re-hash it.
    const returnedSha256 = responseSha256(response.headers);
    const returnedEtag = response.headers.get("etag") ?? response.headers.get("oc-etag");
    if (returnedSha256 !== null) {
      if (returnedSha256 !== expectedSha256) return {state:"unknown"};
      if (returnedEtag === result.etag && !/^W\//i.test(returnedEtag)) {
        await client.guard();
        return {state:"committed",receipt:{...result,sha256:expectedSha256}};
      }
    }
    const verified = await client.download(result);
    if (verified.receipt.sha256 !== expectedSha256) return {state:"unknown"};
    return {state:"committed",receipt:verified.receipt};
  } catch { return {state:"unknown"}; }
}

export interface PersonalFileScope {
  userId: string;
  username: string;
  resource: ResourceId;
}

export interface PersonalFileStat {
  name: string;
  size: number;
  etag: string;
  contentType?: string;
}

/** Live, read-only CS3 access to an exact node in its mapped owner's personal space. */
export async function personalFileReader(config: OpenCloudFileConfig, scope: PersonalFileScope) {
  const id = scope.resource;
  const auth = await cachedAuthenticate(config, scope.userId, scope.username);
  const ref = stringField(2, reference(id));
  return {
    async stat(): Promise<PersonalFileStat | null> {
      const result = await rpc(config, "Stat", ref, auth.token);
      if ([6, 8].includes(status(result))) return null; // permission denied or not found
      if (status(result) !== 1) return fail("file_stat_rejected");
      const info = nested(result, 3);
      if (info.get(2) !== 1) return null; // CS3 RESOURCE_TYPE_FILE
      const raw = nested(info, 3);
      const actual = { storage: text(raw, 1), space: text(raw, 3), opaque: text(raw, 2) };
      if (!sameId(id, actual) || text(nested(info, 11), 2) !== scope.userId) return null;
      const readText = (field: number) => {
        const value = info.get(field);
        return Buffer.isBuffer(value) ? value.toString("utf8") : "";
      };
      const name = readText(18) || readText(8).split("/").filter(Boolean).pop() || "";
      const size = Number(info.get(10) ?? 0);
      const etag = readText(5);
      if (name.length > 255 || !/^[^/\\\u0000-\u001f\u007f]{1,255}$/u.test(name) || !Number.isSafeInteger(size) || size < 0
        || !/^[!-~]{1,512}$/u.test(etag)) return null;
      const type = readText(6);
      const contentType = /^[A-Za-z0-9!#$&^_.+-]{1,64}\/[A-Za-z0-9!#$&^_.+-]{1,63}$/u.test(type) ? type : undefined;
      return { name, size, etag, ...(contentType ? { contentType } : {}) };
    },
    async download(range: string | undefined, signal: AbortSignal, check: () => Promise<void>): Promise<Response> {
      const ticket = await rpc(config, "InitiateFileDownload", ref, auth.token);
      if (status(ticket) !== 1) return fail("file_download_rejected");
      const protocol = ((ticket.get(-3) as Buffer[] | undefined) ?? [])
        .map(fields).find(candidate => text(candidate, 2) === "spaces");
      if (!protocol) return fail("file_protocol_invalid");
      const destination = privateEndpoint(config, text(protocol, 3));
      await check();
      return fetch(destination, { redirect: "error", signal,
        headers: { "x-access-token": auth.token, "X-Reva-Transfer": text(protocol, 4),
          "accept-encoding": "identity", ...(range ? { range } : {}) } });
    },
  };
}
