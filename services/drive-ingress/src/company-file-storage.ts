import { createHash } from "node:crypto";

import {
  fields,
  graphServiceToken,
  invalidateServiceAccountToken,
  nested,
  OpenCloudPrivateError,
  rpc,
  stringField,
  text,
  type Cs3Method,
  type Fields,
} from "./opencloud-private.ts";
import { sameResource, validPath, validResource, type ResourceId } from "./workspace-rules.ts";

const RESOURCE_FILE = 1;
const RESOURCE_CONTAINER = 2;
const CODE_OK = 1;
const CODE_NOT_FOUND = 6;
const CODE_ALREADY_EXISTS = 7;
const CODE_FAILED_PRECONDITION = 11;
const CODE_ABORTED = 12;
const MAX_BYTES = 20 * 1024 * 1024;
/** Where v2 uploads land first; nothing references it, and the sweeper bounds its life. */
export const STAGING_PATH = "Attachments/v2/.staging";
export const stagingPathFor = (fileId: string, uploadSessionId: string) => `${STAGING_PATH}/${fileId}/${uploadSessionId}`;

export interface CompanyFileStorageConfig {
  gatewayUrl: string;
  dataOrigin: string;
  serviceAccountId: string;
  serviceAccountSecret: string;
}

interface Cs3Info {
  type: number;
  id: ResourceId;
  etag: string;
  size: number;
  name: string;
  /** Modification time in epoch milliseconds; 0 when the provider reports none. */
  mtimeMs: number;
}

export type CompanyFileUpload =
  | { state: "ready"; resource: ResourceId; etag: string }
  | { state: "conflict" | "unknown" };

const fail = (code: string): never => { throw new OpenCloudPrivateError(code); };
const status = (value: Fields) => Number(nested(value, 1).get(1));
const optionalText = (value: Fields, id: number) => {
  const item = value.get(id);
  return Buffer.isBuffer(item) ? item.toString("utf8") : "";
};
const resourceBytes = (id: ResourceId) => Buffer.concat([
  stringField(1, id.storage), stringField(2, id.opaque), stringField(3, id.space),
]);
const reference = (root: ResourceId, relative?: string) => {
  if (!validResource(root) || relative !== undefined && !validPath(relative)) return fail("company_file_path_invalid");
  return Buffer.concat([stringField(1, resourceBytes(root)), stringField(2, relative === undefined ? "." : `./${relative}`)]);
};

function info(raw: Fields): Cs3Info {
  const id = nested(raw, 3);
  return {
    type: Number(raw.get(2) ?? 0),
    id: { storage: text(id, 1), space: optionalText(id, 3), opaque: text(id, 2) },
    etag: optionalText(raw, 5),
    size: Number(raw.get(10) ?? 0),
    name: optionalText(raw, 16) || optionalText(raw, 8).split("/").filter(Boolean).pop() || "",
    mtimeMs: Buffer.isBuffer(raw.get(7)) ? Number(nested(raw, 7).get(1) ?? 0) * 1000 : 0,
  };
}

function privateEndpoint(config: CompanyFileStorageConfig, value: string): URL {
  let destination: URL;
  let origin: URL;
  try { destination = new URL(value); origin = new URL(config.dataOrigin); }
  catch { return fail("company_file_endpoint_invalid"); }
  if (!["http:", "https:"].includes(origin.protocol) || origin.pathname !== "/" || origin.search || origin.hash
    || origin.username || origin.password || destination.origin !== origin.origin
    || destination.username || destination.password || destination.hash) return fail("company_file_endpoint_invalid");
  return destination;
}

async function bounded(response: Response, maximum: number, expected?: number): Promise<Buffer> {
  const length = response.headers.get("content-length");
  if (length !== null && (!/^\d+$/u.test(length) || Number(length) > maximum)) {
    await response.body?.cancel();
    return fail("company_file_size_limit");
  }
  if (!response.body) return expected === undefined ? Buffer.alloc(0) : fail("company_file_transfer_invalid");
  const into = expected === undefined ? null : Buffer.allocUnsafe(expected);
  const parts: Buffer[] = [];
  let size = 0;
  for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
    size += chunk.byteLength;
    if (size > maximum || into && size > into.length) return fail("company_file_size_limit");
    if (into) into.set(chunk, size - chunk.byteLength); else parts.push(Buffer.from(chunk));
  }
  if (into) {
    if (size !== into.length) return fail("company_file_metadata_mismatch");
    return into;
  }
  return Buffer.concat(parts, size);
}

function rootOf(spaceId: string): ResourceId {
  const parts = spaceId.split("$");
  if (parts.length !== 2 || parts.some(part => !/^[!-#%-~]{1,255}$/u.test(part))) return fail("company_file_space_invalid");
  return { storage: parts[0]!, space: parts[1]!, opaque: parts[1]! };
}

function sameSpace(item: ResourceId, root: ResourceId): boolean {
  return item.storage === root.storage && (item.space === root.space || item.space === "");
}

function sharedPath(relative: string) {
  return relative === "" ? "Shared" : `Shared/${relative}`;
}

// The private unary CS3 client owns its socket (10 s timeout). Stop waiting at
// the scan deadline and never start another RPC on an expired observation.
async function within<T>(signal: AbortSignal | undefined, call: () => Promise<T>): Promise<T> {
  if (!signal) return call();
  signal.throwIfAborted();
  let stop = () => {};
  const timeout = new Promise<never>((_, reject) => {
    stop = () => reject(signal.reason);
    signal.addEventListener("abort", stop, { once: true });
  });
  try { return await Promise.race([call(), timeout]); }
  finally { signal.removeEventListener("abort", stop); }
}

export async function companyFileStorage(config: CompanyFileStorageConfig, scanSignal?: AbortSignal) {
  const token = await within(scanSignal, () => graphServiceToken(config));
  const call = (method: Cs3Method, payload: Buffer, maxBytes?: number) => rpc(config, method, payload, token, maxBytes);

  const stat = async (root: ResourceId, ref: Buffer): Promise<Cs3Info | null> => {
    const result = await call("Stat", stringField(2, ref));
    const code = status(result);
    if (code === CODE_NOT_FOUND) return null;
    if (code !== CODE_OK) return fail("company_file_stat_rejected");
    const item = info(nested(result, 3));
    if (!sameSpace(item.id, root)) return fail("company_file_space_mismatch");
    return item;
  };

  const mkdir = async (root: ResourceId, path: string): Promise<void> => {
    const ref = reference(root, path);
    const existing = await stat(root, ref);
    if (existing) {
      if (existing.type !== RESOURCE_CONTAINER) return fail("company_file_parent_invalid");
      return;
    }
    await call("CreateContainer", stringField(2, ref));
    const created = await stat(root, ref);
    if (!created || created.type !== RESOURCE_CONTAINER) return fail("company_file_parent_invalid");
  };

  const ensureDirectories = async (root: ResourceId, targetPath: string): Promise<void> => {
    const parts = targetPath.split("/");
    parts.pop();
    for (let index = 1; index <= parts.length; index += 1) await mkdir(root, parts.slice(0, index).join("/"));
  };

  const downloadAt = async (root: ResourceId, ref: Buffer, expected: { etag: string; size: number; sha256: string }) => {
    if (!Number.isSafeInteger(expected.size) || expected.size < 0 || expected.size > MAX_BYTES || !/^[a-f0-9]{64}$/u.test(expected.sha256))
      return fail("company_file_metadata_invalid");
    const before = await stat(root, ref);
    if (!before || before.type !== RESOURCE_FILE || before.etag !== expected.etag || before.size !== expected.size)
      return fail("company_file_version_changed");
    const ticket = await call("InitiateFileDownload", stringField(2, ref));
    if (status(ticket) !== CODE_OK) return fail("company_file_download_rejected");
    const protocol = ((ticket.get(-3) as Buffer[] | undefined) ?? [])
      .map(raw => fields(raw)).find(item => optionalText(item, 2) === "spaces");
    if (!protocol) return fail("company_file_protocol_invalid");
    const response = await fetch(privateEndpoint(config, text(protocol, 3)), {
      redirect: "error", signal: AbortSignal.timeout(120_000),
      headers: { "x-access-token": token, "X-Reva-Transfer": text(protocol, 4) },
    });
    if (response.status === 401) invalidateServiceAccountToken(config, token);
    if (response.status !== 200) { await response.body?.cancel(); return fail("company_file_download_rejected"); }
    const bytes = await bounded(response, expected.size, expected.size);
    const after = await stat(root, ref);
    if (!after || after.type !== RESOURCE_FILE || after.etag !== expected.etag || after.size !== expected.size
      || createHash("sha256").update(bytes).digest("hex") !== expected.sha256) return fail("company_file_version_changed");
    return bytes;
  };

  /** Streams the download directly into SHA-256 + byte-length verification without allocating a full-file Buffer. */
  const verifyStreamAt = async (
    root: ResourceId,
    ref: Buffer,
    expected: { etag: string; size: number; sha256: string },
    knownBefore?: Cs3Info,
  ): Promise<Cs3Info> => {
    if (!Number.isSafeInteger(expected.size) || expected.size < 0 || expected.size > MAX_BYTES || !/^[a-f0-9]{64}$/u.test(expected.sha256))
      return fail("company_file_metadata_invalid");
    const before = knownBefore ?? await stat(root, ref);
    if (!before || before.type !== RESOURCE_FILE || before.etag !== expected.etag || before.size !== expected.size)
      return fail("company_file_version_changed");
    const ticket = await call("InitiateFileDownload", stringField(2, ref));
    if (status(ticket) !== CODE_OK) return fail("company_file_download_rejected");
    const protocol = ((ticket.get(-3) as Buffer[] | undefined) ?? [])
      .map(raw => fields(raw)).find(item => optionalText(item, 2) === "spaces");
    if (!protocol) return fail("company_file_protocol_invalid");
    const response = await fetch(privateEndpoint(config, text(protocol, 3)), {
      redirect: "error", signal: AbortSignal.timeout(120_000),
      headers: { "x-access-token": token, "X-Reva-Transfer": text(protocol, 4) },
    });
    if (response.status === 401) invalidateServiceAccountToken(config, token);
    if (response.status !== 200) { await response.body?.cancel(); return fail("company_file_download_rejected"); }
    const length = response.headers.get("content-length");
    if (length !== null && (!/^\d+$/u.test(length) || Number(length) > expected.size)) {
      await response.body?.cancel();
      return fail("company_file_size_limit");
    }
    const hash = createHash("sha256");
    let size = 0;
    if (!response.body) {
      if (expected.size !== 0) return fail("company_file_transfer_invalid");
    } else {
      for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
        size += chunk.byteLength;
        if (size > expected.size) return fail("company_file_size_limit");
        hash.update(chunk);
      }
    }
    if (size !== expected.size) return fail("company_file_metadata_mismatch");
    const after = await stat(root, ref);
    if (!after || after.type !== RESOURCE_FILE || !sameResource(before.id, after.id)
      || after.etag !== expected.etag || after.size !== expected.size
      || hash.digest("hex") !== expected.sha256) return fail("company_file_version_changed");
    return after;
  };

  /** A file already at `ref` is ready only if it is these exact bytes; anything else is somebody's other version. */
  const reconcile = async (root: ResourceId, ref: Buffer, existing: Cs3Info, bytes: Buffer, sha256: string): Promise<CompanyFileUpload> => {
    if (existing.type !== RESOURCE_FILE || existing.size !== bytes.byteLength) return { state: "conflict" };
    try {
      const verified = await verifyStreamAt(root, ref, { etag: existing.etag, size: existing.size, sha256 }, existing);
      return { state: "ready", resource: verified.id, etag: verified.etag };
    } catch { return { state: "conflict" }; }
  };

  /** One simple-protocol PUT to `ref`: create-only, or (given `ifMatch`) a replace of that exact version. */
  const putBytes = async (root: ResourceId, ref: Buffer, bytes: Buffer, sha256: string, ifMatch?: string): Promise<CompanyFileUpload | null> => {
    const uploadLength = stringField(1, Buffer.concat([stringField(1, "Upload-Length"),
      stringField(2, Buffer.concat([stringField(1, "plain"), stringField(2, String(bytes.length))]))]));
    const ticket = await call("InitiateFileUpload", Buffer.concat([stringField(1, uploadLength), stringField(2, ref),
      ifMatch === undefined ? Buffer.from([24, 1]) : stringField(4, ifMatch)]));
    const code = status(ticket);
    if ([CODE_ABORTED, CODE_ALREADY_EXISTS, CODE_FAILED_PRECONDITION].includes(code)) return { state: "conflict" };
    if (code !== CODE_OK) return { state: "unknown" };
    const simple = ((ticket.get(-3) as Buffer[] | undefined) ?? []).map(raw => fields(raw))
      .filter(option => optionalText(option, 2) === "simple");
    if (simple.length !== 1) return { state: "unknown" };
    try {
      const response = await fetch(privateEndpoint(config, text(simple[0]!, 3)), {
        method: "PUT", body: new Uint8Array(bytes), redirect: "error", signal: AbortSignal.timeout(120_000),
        headers: { "x-access-token": token, "X-Reva-Transfer": text(simple[0]!, 5), "content-type": "application/octet-stream" },
      });
      if (response.status === 401) invalidateServiceAccountToken(config, token);
      await bounded(response, 64 * 1024);
      if (![200, 201, 204].includes(response.status)) return { state: response.status === 409 || response.status === 412 ? "conflict" : "unknown" };
      return null;
    } catch { return { state: "unknown" }; }
  };

  /** The file at `ref` holds exactly these bytes (size and SHA-256 of the pinned version, streamed). */
  const holds = async (root: ResourceId, ref: Buffer, bytes: Buffer, sha256: string, known?: Cs3Info): Promise<Cs3Info | null> => {
    const found = known ?? await stat(root, ref);
    if (!found || found.type !== RESOURCE_FILE || found.size !== bytes.length) return null;
    try {
      return await verifyStreamAt(root, ref, { etag: found.etag, size: found.size, sha256 }, found);
    } catch { return null; }
  };

  const remove = async (ref: Buffer): Promise<void> => {
    const code = status(await call("Delete", stringField(2, ref)));
    if (code !== CODE_OK && code !== CODE_NOT_FOUND) return fail("company_file_delete_rejected");
  };

  /**
   * `stagingPath` absent: the legacy direct write (create-only PUT at the final path).
   * `stagingPath` given (the v2 routes): the bytes are written to the staging path, verified there by size and hash, then
   * moved to `targetPath` in one provider rename that refuses to replace anything. A retry reconciles by what exists: an
   * object already at the final path is verified and settled with no second PUT; a verified staging object is moved with
   * no second PUT. Staging is an object nothing references: the final path only ever holds complete verified bytes.
   */
  const upload = async (spaceId: string, targetPath: string, bytes: Buffer, sha256: string, stagingPath?: string): Promise<CompanyFileUpload> => {
    if (!Buffer.isBuffer(bytes) || bytes.byteLength > MAX_BYTES || !validPath(targetPath)
      || stagingPath !== undefined && (!validPath(stagingPath) || stagingPath === targetPath)
      || !/^[a-f0-9]{64}$/u.test(sha256) || createHash("sha256").update(bytes).digest("hex") !== sha256)
      return fail("company_file_metadata_invalid");
    const root = rootOf(spaceId);
    await ensureDirectories(root, targetPath);
    const ref = reference(root, targetPath);
    const discard = async () => {
      if (stagingPath === undefined) return;
      // Best effort: the sweeper deletes whatever this leaves behind once it is older than the session.
      try { await remove(reference(root, stagingPath)); } catch { /* swept later */ }
    };
    const existing = await stat(root, ref);
    if (existing) {
      const outcome = await reconcile(root, ref, existing, bytes, sha256);
      if (outcome.state === "ready") await discard();
      return outcome;
    }
    if (stagingPath === undefined) {
      const refused = await putBytes(root, ref, bytes, sha256);
      if (refused) return refused;
      try {
        const written = await holds(root, ref, bytes, sha256);
        return written ? { state: "ready", resource: written.id, etag: written.etag } : { state: "unknown" };
      } catch { return { state: "unknown" }; }
    }

    await ensureDirectories(root, stagingPath);
    const staged = reference(root, stagingPath);
    try {
      const present = await stat(root, staged);
      if (present && present.type !== RESOURCE_FILE) return { state: "conflict" };
      let verifiedStaged = present ? await holds(root, staged, bytes, sha256, present) : null;
      if (!verifiedStaged) {
        // Nothing usable there, or a partial/stale copy from this session's own earlier attempt: (re)write it.
        const refused = await putBytes(root, staged, bytes, sha256, present?.etag);
        if (refused) return refused;
        verifiedStaged = await holds(root, staged, bytes, sha256);
        if (!verifiedStaged) return { state: "unknown" };
      }
      // A concurrent retry may have finished the move already; never move over anything.
      const raced = await stat(root, ref);
      if (raced) {
        const outcome = await reconcile(root, ref, raced, bytes, sha256);
        if (outcome.state === "ready") await discard();
        return outcome;
      }
      const moved = status(await call("Move", Buffer.concat([stringField(2, staged), stringField(3, ref)])));
      if (moved === CODE_ALREADY_EXISTS) return { state: "conflict" };
      const landed = await stat(root, ref);
      if (moved !== CODE_OK && !landed) return { state: "unknown" };
      const sameMovedObject = moved === CODE_OK && landed !== null
        && landed.type === RESOURCE_FILE
        && landed.size === bytes.length
        && /^[!-~]{1,512}$/u.test(verifiedStaged.etag) && landed.etag === verifiedStaged.etag
        && validResource(verifiedStaged.id) && sameResource(landed.id, verifiedStaged.id);
      const final = sameMovedObject ? landed : (landed && await holds(root, ref, bytes, sha256, landed));
      if (!final) return { state: landed ? "conflict" : "unknown" };
      await discard();
      return { state: "ready", resource: final.id, etag: final.etag };
    } catch { return { state: "unknown" }; }
  };

  const list = async (ref: Buffer): Promise<Cs3Info[] | null> => {
    const result = await call("ListContainer", stringField(2, ref), 16 * 1024 * 1024);
    const code = status(result);
    if (code === CODE_NOT_FOUND) return null;
    if (code !== CODE_OK) return fail("company_file_list_rejected");
    return ((result.get(-3) as Buffer[] | undefined) ?? []).map(raw => info(fields(raw)));
  };

  /**
   * Deletes staging files (and their emptied per-file folders) older than `maxAgeMs`. An item whose age the provider does
   * not report is never deleted. The provider offers no conditional delete, so each item is re-statted against the listed
   * etag immediately before it goes; a file rewritten in that instant is spared, a rewrite landing between that stat and the
   * delete is not detectable (the uploader's own retry rewrites it).
   */
  const sweepStaging = async (spaceId: string, maxAgeMs: number, nowMs: number = Date.now(), onEmpty?: () => void): Promise<number> => {
    const root = rootOf(spaceId);
    const old = (item: Cs3Info) => item.mtimeMs > 0 && nowMs - item.mtimeMs > maxAgeMs;
    const leaf = (item: Cs3Info) => validPath(item.name) && !item.name.includes("/");
    const stagingRef = reference(root, STAGING_PATH);
    if (!await stat(root, stagingRef)) { onEmpty?.(); return 0; }
    let deleted = 0;
    let remainingAny = false;
    for (const folder of await list(stagingRef) ?? []) {
      if (folder.type !== RESOURCE_CONTAINER || !leaf(folder)) { remainingAny = true; continue; }
      const folderPath = `${STAGING_PATH}/${folder.name}`;
      for (const item of await list(reference(root, folderPath)) ?? []) {
        if (item.type !== RESOURCE_FILE || !leaf(item) || !old(item)) continue;
        const itemRef = reference(root, `${folderPath}/${item.name}`);
        const current = await stat(root, itemRef);
        if (!current || current.type !== RESOURCE_FILE || current.etag !== item.etag) continue;
        await remove(itemRef);
        deleted += 1;
      }
      const remaining = await list(reference(root, folderPath)) ?? [];
      const fresh = await stat(root, reference(root, folderPath));
      if (remaining.length === 0 && fresh && fresh.type === RESOURCE_CONTAINER && old(fresh)) {
        await remove(reference(root, folderPath));
        deleted += 1;
      } else if (remaining.length > 0 || fresh) {
        remainingAny = true;
      }
    }
    if (!remainingAny) onEmpty?.();
    return deleted;
  };

  const download = async (spaceId: string, resource: ResourceId, etag: string, size: number, sha256: string) => {
    const root = rootOf(spaceId);
    if (!validResource(resource) || !sameSpace(resource, root) || !/^[!-~]{1,512}$/u.test(etag))
      return fail("company_file_metadata_invalid");
    return downloadAt(root, reference(resource), { etag, size, sha256 });
  };

  // SQL binds the provider's opaque id to this space. Reject malformed ids
  // before a different id can become evidence of a withdrawal.
  const checked = (root: ResourceId, item: Cs3Info) => {
    if (!sameSpace(item.id, root) || !validResource({ ...item.id, space: root.space })
      || !Number.isSafeInteger(item.size) || item.size < 0 || !item.type)
      return fail("company_file_metadata_invalid");
    return item;
  };
  const shared = {
    async stat(spaceId: string, path: string) {
      const root = rootOf(spaceId);
      const item = await within(scanSignal, () => stat(root, reference(root, sharedPath(path))));
      return item && checked(root, item);
    },
    async list(spaceId: string, path: string) {
      const root = rootOf(spaceId);
      const items = await within(scanSignal, () => list(reference(root, sharedPath(path))));
      if (!items) return fail("company_file_list_rejected");
      return items.map(item => checked(root, item));
    },
    async readAt(spaceId: string, path: string, expected: { resource: string; etag: string; size: number; sha256: string }) {
      const root = rootOf(spaceId);
      const ref = reference(root, sharedPath(path));
      const verifyResource = async () => {
        const current = await stat(root, ref);
        if (!current || current.type !== RESOURCE_FILE || current.id.opaque !== expected.resource
          || current.etag !== expected.etag || current.size !== expected.size) return fail("company_file_version_changed");
      };
      await verifyResource();
      const bytes = await downloadAt(root, ref, expected);
      await verifyResource();
      return bytes;
    },
    async hashAt(spaceId: string, path: string, expected: { resource?: string; etag: string; size: number }) {
      if (!Number.isSafeInteger(expected.size) || expected.size < 0 || expected.size > 65536 || !expected.etag)
        return fail("company_file_metadata_invalid");
      const timeout = AbortSignal.timeout(20_000);
      const signal = scanSignal ? AbortSignal.any([scanSignal, timeout]) : timeout;
      const root = rootOf(spaceId);
      const ref = reference(root, sharedPath(path));
      const verify = async (resource?: string) => {
        const item = await within(signal, () => stat(root, ref));
        if (!item || item.type !== RESOURCE_FILE || item.etag !== expected.etag || item.size !== expected.size
          || resource !== undefined && item.id.opaque !== resource) return fail("company_file_version_changed");
        return checked(root, item).id.opaque;
      };
      const id = await verify(expected.resource);
      const ticket = await within(signal, () => call("InitiateFileDownload", stringField(2, ref)));
      if (status(ticket) !== CODE_OK) return fail("company_file_download_rejected");
      const protocol = ((ticket.get(-3) as Buffer[] | undefined) ?? [])
        .map(raw => fields(raw)).find(item => optionalText(item, 2) === "spaces");
      if (!protocol) return fail("company_file_protocol_invalid");
      const response = await fetch(privateEndpoint(config, text(protocol, 3)), {
        redirect: "error", signal, headers: { "x-access-token": token, "X-Reva-Transfer": text(protocol, 4) },
      });
      if (response.status === 401) invalidateServiceAccountToken(config, token);
      const length = response.headers.get("content-length");
      if (response.status !== 200 || !response.body || length !== null && length !== String(expected.size)) {
        await response.body?.cancel();
        return fail("company_file_transfer_invalid");
      }
      const hash = createHash("sha256");
      const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
      let size = 0, valid = true;
      for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
        size += chunk.byteLength;
        if (size > expected.size) return fail("company_file_size_limit");
        hash.update(chunk);
        // Even after bad bytes, finish and verify the read. A broken transfer
        // must never be evidence that a previously indexed file is ineligible.
        if (valid) {
          if (chunk.includes(0)) valid = false;
          else try { decoder.decode(chunk, { stream: true }); } catch { valid = false; }
        }
      }
      if (size !== expected.size) return fail("company_file_metadata_mismatch");
      if (valid) try { decoder.decode(); } catch { valid = false; }
      await verify(id);
      return { sha256: hash.digest("hex"), text: valid };
    },
  };
  return { upload, download, sweepStaging, shared };
}
