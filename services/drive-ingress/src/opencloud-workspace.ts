import { createHash } from "node:crypto";
import { authenticate, type Cs3Method, fields, nested, OpenCloudPrivateError, rpc, stringField, text, type Fields } from "./opencloud-private.ts";
import type { OpenCloudFileConfig } from "./opencloud-files.ts";
import { LIMITS, printable, type ResourceId, sameResource, validPath, validResource } from "./workspace-rules.ts";

// The private CS3 side of workspace transactions (S1 build plan §3.6): one machine-authenticated
// session per broker request, bound to the owner DA names, and every path a validated relative
// path under one resource (the workspace folder or, to create it, the owner's personal space).
// No route, sandbox or controller receives these credentials, tickets or endpoints.

/** DA's authority for one workspace step (atum_private.cloud_workspace_operation). */
export interface WorkspaceAuthority {
  principal: string;
  agent: string;
  userId: string;
  username: string;
  personalSpaceId: string;
  grantId: string;
  workspace: { resource: ResourceId | null; label: string };
  taskId: string;
  leaseGeneration: number;
  invocationId: string | null;
}

export const RESOURCE_FILE = 1;
export const RESOURCE_CONTAINER = 2;
const CODE_OK = 1, CODE_NOT_FOUND = 6, CODE_ALREADY_EXISTS = 7, CODE_FAILED_PRECONDITION = 11, CODE_ABORTED = 12;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const fail = (code: string): never => { throw new OpenCloudPrivateError(code); };

export interface Cs3Info { type: number; id: ResourceId; etag: string; size: number; owner: string; name: string; }
export type UploadCondition = { ifNotExist: true } | { ifMatch: string };
export type UploadResult = { state: "committed"; resource: ResourceId; etag: string } | { state: "conflict" | "refused" | "unknown" };

/** Exactly DA's authority shape, owned so a later mutation cannot redirect the session. */
export function checkedAuthority(value: unknown): WorkspaceAuthority {
  const v = value as Record<string, any>;
  const workspace = v?.workspace;
  if (!v || typeof v !== "object" || !UUID.test(String(v.principal)) || !UUID.test(String(v.agent)) || !UUID.test(String(v.grantId))
      || !UUID.test(String(v.taskId)) || !printable(v.userId, 512) || typeof v.username !== "string" || !/^[0-9A-HJKMNP-TV-Z]{26}$/u.test(v.username)
      || typeof v.personalSpaceId !== "string" || !/^[!-#%-~]{1,255}\$[!-#%-~]{1,255}$/u.test(v.personalSpaceId)
      || !Number.isSafeInteger(v.leaseGeneration) || v.leaseGeneration < 1 || !(v.invocationId === null || UUID.test(String(v.invocationId)))
      || !workspace || typeof workspace !== "object" || typeof workspace.label !== "string" || !/^\/[!-~ ]{1,254}$/u.test(workspace.label)
      || !(workspace.resource === null || validResource(workspace.resource))) fail("workspace_authority_invalid");
  const [storage, space] = (v.personalSpaceId as string).split("$") as [string, string];
  if (workspace.resource && (workspace.resource.storage !== storage || workspace.resource.space !== space)) fail("workspace_authority_invalid");
  return { principal: v.principal, agent: v.agent, userId: v.userId, username: v.username, personalSpaceId: v.personalSpaceId, grantId: v.grantId,
    workspace: { resource: workspace.resource ? { ...workspace.resource } : null, label: workspace.label }, taskId: v.taskId,
    leaseGeneration: v.leaseGeneration, invocationId: v.invocationId };
}

/** The personal space's root: decomposedfs names a space root by the space's own ID. */
export function spaceRoot(authority: WorkspaceAuthority): ResourceId {
  const [storage, space] = authority.personalSpaceId.split("$") as [string, string];
  return { storage, space, opaque: space };
}

const resourceBytes = (id: ResourceId) => Buffer.concat([stringField(1, id.storage), stringField(2, id.opaque), stringField(3, id.space)]);
/** A CS3 reference: the resource, and `.` or a validated `./relative/path` under it. */
export function reference(root: ResourceId, relative?: string): Buffer {
  if (relative !== undefined && !validPath(relative)) fail("workspace_path_invalid");
  return Buffer.concat([stringField(1, resourceBytes(root)), stringField(2, relative === undefined ? "." : `./${relative}`)]);
}
const status = (value: Fields) => Number(nested(value, 1).get(1));
const optionalText = (value: Fields, id: number) => { const item = value.get(id); return Buffer.isBuffer(item) ? item.toString("utf8") : ""; };

function info(raw: Fields): Cs3Info {
  const id = nested(raw, 3);
  const owner = raw.get(11);
  const name = optionalText(raw, 16) || optionalText(raw, 8).split("/").filter(Boolean).pop() || "";
  return {
    type: Number(raw.get(2) ?? 0),
    id: { storage: text(id, 1), space: optionalText(id, 3), opaque: text(id, 2) },
    etag: optionalText(raw, 5),
    size: Number(raw.get(10) ?? 0),
    owner: Buffer.isBuffer(owner) ? optionalText(fields(owner), 2) : "",
    name,
  };
}

function privateEndpoint(config: OpenCloudFileConfig, value: string): URL {
  let destination: URL, origin: URL;
  try { destination = new URL(value); origin = new URL(config.dataOrigin); }
  catch { return fail("file_endpoint_invalid"); }
  if (!["http:", "https:"].includes(origin.protocol) || origin.pathname !== "/" || origin.search || origin.hash
      || origin.username || origin.password || destination.origin !== origin.origin
      || destination.username || destination.password || destination.hash) fail("file_endpoint_invalid");
  return destination;
}

/** The body, at most `maximum` bytes; with `expected`, read into one buffer of exactly that size
 * (the Drive ingress runs in 160 MiB: no second copy of a 32 MiB file). */
async function bounded(response: Response, maximum: number, expected?: number): Promise<Buffer> {
  const length = response.headers.get("content-length");
  if (length !== null && (!/^\d+$/u.test(length) || Number(length) > maximum)) { await response.body?.cancel(); fail("file_size_limit"); }
  if (!response.body) return Buffer.alloc(0);
  const reader = response.body.getReader();
  const into = expected !== undefined ? Buffer.allocUnsafe(expected) : null, chunks: Buffer[] = [];
  let size = 0;
  try {
    while (true) {
      const item = await reader.read(); if (item.done) break;
      if (size + item.value.length > maximum || (into && size + item.value.length > into.length)) { await reader.cancel(); fail("file_size_limit"); }
      if (into) into.set(item.value, size); else chunks.push(Buffer.from(item.value));
      size += item.value.length;
    }
    if (into) { if (size !== into.length) fail("file_metadata_mismatch"); return into; }
    return Buffer.concat(chunks, size);
  } finally { reader.releaseLock(); }
}

export const sha256 = (bytes: Buffer) => createHash("sha256").update(bytes).digest("hex");

/**
 * One machine-authenticated CS3 session as the owner DA named. `guard` re-asks DA before every
 * write; reads within one step share the authority the step began with.
 */
export async function workspaceSession(config: OpenCloudFileConfig, authority: WorkspaceAuthority) {
  const auth = await authenticate(config, "machine", `userid:${authority.userId}`, config.machineAuthKey);
  if (text(nested(auth.user, 1), 2) !== authority.userId || text(auth.user, 2) !== authority.username) fail("cs3_identity_mismatch");
  const token = auth.token;
  const call = (method: Cs3Method, payload: Buffer, maxBytes?: number) => rpc(config, method, payload, token, maxBytes);
  const [storage, space] = authority.personalSpaceId.split("$") as [string, string];
  const owned = (item: Cs3Info) => item.id.storage === storage && (item.id.space === space || item.id.space === "") && item.owner === authority.userId;

  const stat = async (ref: Buffer): Promise<Cs3Info | null> => {
    const result = await call("Stat", stringField(2, ref));
    const code = status(result);
    if (code === CODE_NOT_FOUND) return null;
    if (code !== CODE_OK) fail("cs3_stat_rejected");
    const item = info(nested(result, 3));
    if (!owned(item)) fail("cs3_owner_mismatch");
    return item;
  };
  const list = async (ref: Buffer): Promise<Cs3Info[]> => {
    const result = await call("ListContainer", stringField(2, ref), 16 * 1024 * 1024);
    if (status(result) !== CODE_OK) fail("cs3_list_rejected");
    const infos = (result.get(-3) as Buffer[] | undefined) ?? [];
    return infos.map(raw => info(fields(raw)));
  };
  /** CreateContainer, judged by what is there afterwards: a container of the owner's (made now or
   * already there) is the outcome; anything else refuses. */
  const mkdir = async (ref: Buffer): Promise<Cs3Info> => {
    await call("CreateContainer", stringField(2, ref));
    const item = await stat(ref);
    if (!item || item.type !== RESOURCE_CONTAINER) fail("cs3_mkdir_rejected");
    return item!;
  };
  const fetchDownload = async (ref: Buffer, expected: { etag?: string; size: number }): Promise<Response> => {
    if (!Number.isSafeInteger(expected.size) || expected.size < 0 || expected.size > LIMITS.outputMaxBytes) fail("file_size_limit");
    const ticket = await call("InitiateFileDownload", stringField(2, ref));
    if (status(ticket) !== CODE_OK) fail("file_download_rejected");
    const protocol = ((ticket.get(-3) as Buffer[] | undefined) ?? []).map(raw => fields(raw)).find(item => optionalText(item, 2) === "spaces");
    if (!protocol) fail("file_protocol_invalid");
    const destination = privateEndpoint(config, text(protocol!, 3));
    const response = await fetch(destination, { redirect: "error", signal: AbortSignal.timeout(LIMITS.putTimeoutMs),
      headers: { "x-access-token": token, "X-Reva-Transfer": text(protocol!, 4) } });
    if (response.status !== 200) { await response.body?.cancel(); fail("file_download_rejected"); }
    return response;
  };
  /** The version read is the version named: the file is unchanged after the bytes. */
  const unchanged = async (ref: Buffer, expected: { etag?: string; size: number }) => {
    const after = await stat(ref);
    if (!after || after.type !== RESOURCE_FILE || after.size !== expected.size || (expected.etag !== undefined && after.etag !== expected.etag))
      fail("file_version_changed");
  };
  /** One file's bytes, pinned to its ETag. */
  const download = async (ref: Buffer, expected: { etag?: string; size: number }): Promise<Buffer> => {
    const bytes = await bounded(await fetchDownload(ref, expected), expected.size, expected.size);
    await unchanged(ref, expected);
    return bytes;
  };
  /** One file's SHA-256, pinned to its ETag, without holding its bytes. */
  const hash = async (ref: Buffer, expected: { etag?: string; size: number }): Promise<string> => {
    const response = await fetchDownload(ref, expected);
    const digest = createHash("sha256");
    let size = 0;
    for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
      size += chunk.length;
      if (size > expected.size) fail("file_size_limit");
      digest.update(chunk);
    }
    if (size !== expected.size) fail("file_metadata_mismatch");
    await unchanged(ref, expected);
    return digest.digest("hex");
  };
  /**
   * Exactly `expected.size` bytes of one file into `write` (shorter is zero-filled, longer is cut,
   * so a stream of several files stays framed); answers the SHA-256 of what was written. A file
   * that changed meanwhile is caught by that hash on the reader's side.
   */
  const pipe = async (ref: Buffer, expected: { etag?: string; size: number }, write: (chunk: Buffer) => Promise<void>): Promise<string> => {
    const digest = createHash("sha256");
    let sent = 0;
    try {
      const response = await fetchDownload(ref, expected);
      for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
        const part = Buffer.from(chunk).subarray(0, Math.max(0, expected.size - sent));
        if (part.length) { digest.update(part); await write(part); sent += part.length; }
      }
    } catch { /* the reader's hash check rejects whatever was not the named version */ }
    for (let rest = expected.size - sent; rest > 0;) {
      const part = Buffer.alloc(Math.min(rest, 65536)); digest.update(part); await write(part); rest -= part.length;
    }
    return digest.digest("hex");
  };
  /**
   * One conditional write, never retried. A refused ticket or a 4xx wrote nothing; a lost
   * acknowledgement, a 5xx or a verification gap is `unknown`.
   */
  const uploadStream = async (ref: Buffer, source: () => Promise<AsyncIterable<Uint8Array>>, size: number, digest: string,
    condition: UploadCondition, guard: () => Promise<void>): Promise<UploadResult> => {
    if (!Number.isSafeInteger(size) || size < 0 || size > LIMITS.outputMaxBytes) fail("file_size_limit");
    const uploadLength = stringField(1, Buffer.concat([stringField(1, "Upload-Length"),
      stringField(2, Buffer.concat([stringField(1, "plain"), stringField(2, String(size))]))]));
    await guard();
    const ticket = await call("InitiateFileUpload", Buffer.concat([stringField(1, uploadLength), stringField(2, ref),
      "ifNotExist" in condition ? Buffer.from([24, 1]) : stringField(4, condition.ifMatch)]));
    const code = status(ticket);
    if (code === CODE_ABORTED || code === CODE_ALREADY_EXISTS || code === CODE_FAILED_PRECONDITION) return { state: "conflict" };
    if (code !== CODE_OK) return { state: "refused" };
    const simple = ((ticket.get(-3) as Buffer[] | undefined) ?? []).map(raw => fields(raw)).filter(option => optionalText(option, 2) === "simple");
    if (simple.length !== 1) return { state: "refused" };
    const destination = privateEndpoint(config, text(simple[0]!, 3));
    await guard();
    let response: Response;
    try {
      response = await fetch(destination, { method: "PUT", body: await source() as unknown as BodyInit, duplex: "half", redirect: "error", signal: AbortSignal.timeout(LIMITS.putTimeoutMs),
        headers: { "x-access-token": token, "X-Reva-Transfer": text(simple[0]!, 5), "Content-Type": "application/octet-stream", "Content-Length": String(size) } } as RequestInit);
      await bounded(response, 65536);
    } catch { return { state: "unknown" }; }
    if ([409, 412].includes(response.status)) return { state: "conflict" };
    if (response.status >= 400 && response.status < 500) return { state: "refused" };
    if (response.status !== 200 && response.status !== 201 && response.status !== 204) return { state: "unknown" };
    try {
      const written = await stat(ref);
      if (!written || written.type !== RESOURCE_FILE || written.size !== size
        || ("ifMatch" in condition && written.etag === condition.ifMatch)) return { state: "unknown" };
      if (await hash(ref, { etag: written.etag, size: written.size }) !== digest) return { state: "unknown" };
      return { state: "committed", resource: written.id.space ? written.id : { ...written.id, space }, etag: written.etag };
    } catch { return { state: "unknown" }; }
  };
  // Buffer callers (stage/record) share the same conditional upload and verification.
  const upload = (ref: Buffer, payload: Buffer, condition: UploadCondition, guard: () => Promise<void>) =>
    uploadStream(ref, async () => (async function* () { yield payload; })(), payload.length, sha256(payload), condition, guard);
  /** Verify the immutable staged version before opening a conditional destination ticket. Both
   * passes are bounded by transport chunks; no artifact-sized allocation or fetch body copy. */
  const transfer = async (source: Buffer, expected: { etag: string; size: number }, digest: string,
    destination: Buffer, condition: UploadCondition, guard: () => Promise<void>): Promise<UploadResult> => {
    if (await hash(source, expected) !== digest) fail("file_metadata_mismatch");
    return uploadStream(destination, async () => {
      const response = await fetchDownload(source, expected);
      return (async function* () {
        let size = 0;
        const actual = createHash("sha256");
        for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
          size += chunk.length;
          if (size > expected.size) fail("file_size_limit");
          actual.update(chunk);
          yield chunk;
        }
        if (size !== expected.size || actual.digest("hex") !== digest) fail("file_metadata_mismatch");
        await unchanged(source, expected);
      })();
    }, expected.size, digest, condition, guard);
  };
  /** mkdir -p for a relative directory under `root`; each level exists as a container after it. */
  const ensureDirectories = async (root: ResourceId, directory: string, guard: () => Promise<void>): Promise<void> => {
    if (!directory) return;
    const segments = directory.split("/");
    for (let index = 1; index <= segments.length; index++) {
      const prefix = segments.slice(0, index).join("/");
      const existing = await stat(reference(root, prefix));
      if (existing) { if (existing.type !== RESOURCE_CONTAINER) fail("cs3_parent_not_container"); continue; }
      await guard();
      await mkdir(reference(root, prefix));
    }
  };
  return { stat, list, mkdir, download, hash, pipe, upload, transfer, ensureDirectories, owned, token };
}
export type WorkspaceSession = Awaited<ReturnType<typeof workspaceSession>>;

/**
 * The grant's folder, `/Agents/<name>` in the owner's personal space: verified when DA knows it,
 * made (or made again, when the owner deleted it) at the grant's label otherwise. Returns the
 * folder and, when it is new to DA, the resource it replaces.
 */
export async function workspaceFolder(session: WorkspaceSession, authority: WorkspaceAuthority, guard: () => Promise<void>)
  : Promise<{ resource: ResourceId; activate: boolean; previous?: ResourceId }> {
  const known = authority.workspace.resource;
  if (known) {
    const current = await session.stat(reference(known));
    if (current) {
      if (current.type !== RESOURCE_CONTAINER || !sameResource({ ...current.id, space: current.id.space || known.space }, known)) fail("workspace_folder_invalid");
      return { resource: known, activate: false };
    }
  }
  const relative = authority.workspace.label.slice(1);
  if (!validPath(relative)) fail("workspace_folder_invalid");
  const root = spaceRoot(authority);
  const slash = relative.lastIndexOf("/");
  await session.ensureDirectories(root, slash > 0 ? relative.slice(0, slash) : "", guard);
  const existing = await session.stat(reference(root, relative));
  const folder = existing ?? (await guard(), await session.mkdir(reference(root, relative)));
  if (folder.type !== RESOURCE_CONTAINER) fail("workspace_folder_invalid");
  const resource = { storage: folder.id.storage, space: folder.id.space || root.space, opaque: folder.id.opaque };
  return { resource, activate: true, ...(known ? { previous: known } : {}) };
}
