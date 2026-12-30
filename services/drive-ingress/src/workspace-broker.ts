import type { IncomingMessage, ServerResponse } from "node:http";
import { finished } from "node:stream/promises";
import type { OpenCloudFileConfig } from "./opencloud-files.ts";
import { checkedAuthority, type Cs3Info, RESOURCE_CONTAINER, RESOURCE_FILE, reference, sha256, workspaceFolder, workspaceSession,
  type WorkspaceAuthority, type WorkspaceSession } from "./opencloud-workspace.ts";
import { abandonRequest, commitRequest, commitResponse, type Dependency, hostFieldsValid, HOST_FIELDS, legacyShape, manifestRequest, type Placement, readRequest,
  recordRequest, stageRequest, transactionManifest, type TransactionManifest } from "./workspace-contract.ts";
import { commitResult, decidePlacement, excluded, LIMITS, type OutputState, type ResourceId, sameResource, siblingPath, validPath,
  WorkspaceError, wsError, WS_REASONS, type WsReason } from "./workspace-rules.ts";

// The controller's workspace-transaction routes on the Drive host (S1 build plan §3.6), beside
// the selected-file broker: /atum/task-files/executors/{executorId}/workspace/{action}.
//
//   POST manifest  body ws_manifest.request → one ws_manifest.response JSON line, one line of
//                  transfer facts ({workspace, unhydrated}), then the bytes of every file entry in
//                  order: the hydration set, each pinned to its listed ETag and hashed here.
//   POST read      body ws_read.request → the bytes, with x-atum-file-receipt.
//   PUT  stage     x-atum-workspace-request: b64url(ws_stage.request); body the bytes → ws_stage.response.
//   POST commit    body ws_commit.request → ws_commit.response (also when the result is unknown).
//   PUT  record    x-atum-workspace-request: b64url({executorId,leaseToken,grantId,taskId}); body the
//                  controller's transaction manifest, written once to <ws>/.atum/tasks/<task>.json.
//
// Two callers, never mixed in one request. The live controller (a legacy agent) sends its credential and
// the lease token. A Hermes agent's host (G14) sends its enrolled-host headers, one runtime bearer and the
// same step with `leaseToken` replaced by the process's own identity (processCredentialId, operationId,
// owner, agent, generation). The host branch keeps no secret here: it forwards those headers to the Shell's
// /cloud/host/files route, which asks DA (supabase/migrations/0473) and re-checks the bearer on every step.
// The controller's own credential travels to DA with every step (as the selected-file broker's
// does); DA answers with the owner's Drive identity and the workspace folder under the live lease,
// and again before every write. Identical admitted requests reconcile pinned bytes before any conditional retry.

const UUID = "[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}";
export const WORKSPACE_ROUTE = new RegExp(`^/atum/task-files/executors/(${UUID})/workspace/(manifest|read|stage|commit|record|abandon)$`);
const BEARER = /^Bearer [A-Za-z0-9_-]{43}$/u;
const HOST_BEARER = /^Bearer [A-Za-z0-9_-]{1,8192}$/u;
const HOST_CREDENTIAL = /^[A-Za-z0-9_-]{1,8192}$/u;
const HOST_UUID = new RegExp(`^${UUID}$`);
export const HOST_BRIDGE_HEADER = "x-atum-host-bridge-contract";
export const HOST_BRIDGE_VERSION = "atum.s2.host-bridge/1.0.0";
const HOST_REQUEST_HEADERS = ["x-atum-computer", "x-atum-incarnation", "x-atum-runtime-credential", HOST_BRIDGE_HEADER] as const;
const ZERO = "0".repeat(64);
export const WORKSPACE_TRANSFER_TYPE = "application/x-atum-workspace";

export interface WorkspaceBrokerConfig {
  platformUrl: string;
  privateFiles: OpenCloudFileConfig;
  /** Only a loopback seam test may use HTTP for DA. */
  allowInsecureTransport?: boolean;
  now?: () => number;
}
type Da = (input: Record<string, unknown>) => Promise<Record<string, any>>;

async function body(request: AsyncIterable<Uint8Array> | Iterable<Uint8Array>, max: number, exact?: number): Promise<Buffer> {
  // With `exact`, one buffer of that size (the ingress runs in 160 MiB: no second copy).
  const into = exact !== undefined ? Buffer.allocUnsafe(exact) : null, parts: Buffer[] = []; let size = 0;
  for await (const part of request) {
    if (size + part.length > max || (into && size + part.length > into.length)) throw new WorkspaceError(into ? "invalid" : "too_large");
    if (into) into.set(part, size); else parts.push(Buffer.from(part));
    size += part.length;
  }
  if (into) { if (size !== into.length) throw new WorkspaceError("invalid"); return into; }
  return Buffer.concat(parts, size);
}
/** Bounded multi-slot concurrency for heavy workspace transfers (manifest, read, stage, commit,
 * record): keeps peak aggregate buffers within the ingress's 160 MiB memory budget while avoiding
 * process-wide concurrency=1 serialization across tenants. */
// Each read or stage retains up to 32 MiB. Keep their aggregate at 64 MiB,
// leaving 96 MiB for the runtime, protocol metadata and streaming buffers.
const MAX_HEAVY_CONCURRENCY = Math.floor((64 * 1024 * 1024) / LIMITS.outputMaxBytes);
let activeHeavy = 0;
const heavyWaiters: Array<() => void> = [];
function releaseHeavySlot(): void {
  const next = heavyWaiters.shift();
  if (next) next();
  else activeHeavy--;
}
async function exclusive<T>(work: () => Promise<T>): Promise<T> {
  if (activeHeavy >= MAX_HEAVY_CONCURRENCY) {
    await new Promise<void>((resolve, reject) => {
      const wake = () => { clearTimeout(timer); resolve(); };
      const timer = setTimeout(() => {
        const idx = heavyWaiters.indexOf(wake);
        if (idx >= 0) heavyWaiters.splice(idx, 1);
        reject(new WorkspaceError("unknown"));
      }, 60_000).unref();
      heavyWaiters.push(wake);
    });
  } else {
    activeHeavy++;
  }
  try {
    return await work();
  } finally {
    releaseHeavySlot();
  }
}
function json(bytes: Buffer): unknown {
  try { return JSON.parse(bytes.toString("utf8")); } catch { throw new WorkspaceError("invalid"); }
}
function headerJson(value: unknown): unknown {
  if (typeof value !== "string" || value.length > 4096 || !/^[A-Za-z0-9_-]+$/u.test(value)) throw new WorkspaceError("invalid");
  return json(Buffer.from(value, "base64url"));
}

/** How a request reaches DA: the live controller's credential, or a Hermes host's own headers. */
type Caller = { kind: "controller"; bearer: string; controller: string } | { kind: "host"; headers: Record<string, string> };

/** DA's `files` resource (the controller's, or the Shell's host route); a refusal becomes the contract's reason. */
function daClient(config: WorkspaceBrokerConfig, executor: string, caller: Caller, requestImpl: typeof fetch): Da {
  const url = new URL(caller.kind === "host" ? "api/matrix/v1/cloud/host/files" : `api/matrix/v1/cloud/controller/executors/${executor}/files`, config.platformUrl);
  const headers: Record<string, string> = caller.kind === "host" ? { ...caller.headers, "content-type": "application/json" }
    : { authorization: caller.bearer, "x-atum-controller": caller.controller, "content-type": "application/json" };
  return async input => {
    let result: Response;
    try {
      result = await requestImpl(url, { method: "POST", redirect: "error", credentials: "omit", cache: "no-store", signal: AbortSignal.timeout(15000),
        headers, body: JSON.stringify(input) });
    } catch { throw new WorkspaceError("unknown"); }
    // A host answer without the bridge contract is not the Shell's.
    if (caller.kind === "host" && result.headers.get(HOST_BRIDGE_HEADER) !== HOST_BRIDGE_VERSION) throw new WorkspaceError("unknown");
    let value: any;
    try { value = JSON.parse((await body(result.body ?? [], 65536)).toString("utf8")); } catch { throw new WorkspaceError("unknown"); }
    if (!result.ok) {
      const reason = value?.details?.reason;
      throw new WorkspaceError(WS_REASONS.includes(reason) ? reason : result.status === 400 ? "invalid"
        : result.status === 401 || result.status === 403 ? "not_eligible" : "unknown");
    }
    if (value?.state === "denied") throw new WorkspaceError(WS_REASONS.includes(value.reason) ? value.reason as WsReason : "unknown");
    if (!value || typeof value !== "object") throw new WorkspaceError("unknown");
    return value;
  };
}

/** The part of a request that names the caller's term: the lease token, or the host's process identity. */
const termOf = (input: Record<string, any>): Record<string, unknown> =>
  "processCredentialId" in input ? Object.fromEntries(HOST_FIELDS.map(field => [field, input[field]])) : { leaseToken: input.leaseToken };

function bound(authority: WorkspaceAuthority, input: { taskId: string; grantId: string }): WorkspaceAuthority {
  if (authority.taskId !== input.taskId || authority.grantId !== input.grantId) throw new WorkspaceError("unknown");
  // A host step also answers for exactly the owner, agent and generation the host claimed.
  const host = input as Record<string, unknown>;
  if ("processCredentialId" in host && (authority.principal !== host.owner || authority.agent !== host.agent
    || authority.leaseGeneration !== host.generation)) throw new WorkspaceError("unknown");
  return authority;
}
const active = (answer: Record<string, any>) => { if (answer.state !== "active") throw new WorkspaceError("unknown"); return answer; };
const directoryOf = (path: string) => path.includes("/") ? path.slice(0, path.lastIndexOf("/")) : "";

interface Listed { path: string; kind: "file" | "container"; etag: string; size: number; id: ResourceId; }
/** A bounded, sorted, recursive listing: 5,000 entries and 16 levels; excluded names, symlinks and
 * references are counted and never descended into. */
export async function listWorkspace(session: WorkspaceSession, root: ResourceId)
  : Promise<{ entries: Listed[]; excluded: number; truncated: boolean }> {
  const entries: Listed[] = [];
  let excludedCount = 0, truncated = false;
  const walk = async (directory: string): Promise<void> => {
    const children = (await session.list(reference(root, directory || undefined)))
      .sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    for (const child of children) {
      const path = directory ? `${directory}/${child.name}` : child.name;
      if (!child.name || child.name.includes("/") || !validPath(path) || excluded(path)
        || (child.type !== RESOURCE_FILE && child.type !== RESOURCE_CONTAINER)) { excludedCount++; continue; }
      if (entries.length >= LIMITS.manifestMaxEntries) { truncated = true; return; }
      const id = { ...child.id, space: child.id.space || root.space };
      if (child.type === RESOURCE_CONTAINER) {
        entries.push({ path, kind: "container", etag: child.etag || "\"0\"", size: 0, id });
        if (path.split("/").length >= LIMITS.manifestMaxDepth) { truncated = true; continue; }
        await walk(path);
        if (entries.length >= LIMITS.manifestMaxEntries) { truncated = true; return; }
      } else entries.push({ path, kind: "file", etag: child.etag, size: child.size, id });
    }
  };
  await walk("");
  return { entries, excluded: excludedCount, truncated };
}

/** Bound concurrency for read-only CS3 work (dependency Stats and manifest Pass-1 hashes). */
const MANIFEST_HASH_CONCURRENCY = 5;

async function pool<T, R>(items: T[], width: number, work: (item: T) => Promise<R>): Promise<R[]> {
  const results = new Array<R>(items.length);
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(width, items.length) }, async () => {
    while (next < items.length) { const index = next++; results[index] = await work(items[index]!); }
  }));
  return results;
}

export interface ManifestHashLimits {
  outputMaxBytes: number;
  hydrateMaxFiles: number;
  hydrateMaxBytes: number;
}

/**
 * Pass-1 manifest hashing with bounded concurrency over HTTP/2 while preserving
 * deterministic `hydrateMaxFiles` / `hydrateMaxBytes` budget selection and
 * exact `unhydrated` ordering.
 */
export async function hashManifestFiles(
  session: Pick<WorkspaceSession, "hash">,
  root: ResourceId,
  fileEntries: readonly Listed[],
  limits: ManifestHashLimits = LIMITS,
  concurrency = MANIFEST_HASH_CONCURRENCY,
): Promise<{
  files: Array<{ entry: Listed; sha256: string }>;
  unhydrated: Array<{ path: string; size: number; reason: "too_large" | "too_many" | "budget" | "changing" }>;
  total: number;
}> {
  const width = Math.max(1, concurrency);
  const files: Array<{ entry: Listed; sha256: string }> = [];
  const unhydrated: Array<{ path: string; size: number; reason: "too_large" | "too_many" | "budget" | "changing" }> = [];
  let total = 0;
  let cursor = 0;
  while (cursor < fileEntries.length) {
    type Step =
      | { kind: "unhydrated"; entry: Listed; reason: "too_large" | "too_many" | "budget" }
      | { kind: "hash"; entry: Listed; hashIndex: number };
    const steps: Step[] = [];
    const batch: Listed[] = [];
    let batchBytes = 0;
    while (cursor < fileEntries.length && batch.length < width) {
      const entry = fileEntries[cursor]!;
      if (entry.size > limits.outputMaxBytes) {
        steps.push({ kind: "unhydrated", entry, reason: "too_large" });
        cursor++;
        continue;
      }
      if (files.length + batch.length >= limits.hydrateMaxFiles) {
        if (batch.length > 0) break;
        steps.push({ kind: "unhydrated", entry, reason: "too_many" });
        cursor++;
        continue;
      }
      if (total + batchBytes + entry.size > limits.hydrateMaxBytes) {
        if (batch.length > 0) break;
        steps.push({ kind: "unhydrated", entry, reason: "budget" });
        cursor++;
        continue;
      }
      steps.push({ kind: "hash", entry, hashIndex: batch.length });
      batch.push(entry);
      batchBytes += entry.size;
      cursor++;
    }
    const hashed = batch.length === 0 ? [] : await pool(batch, width, async entry => {
      try {
        return await session.hash(reference(root, entry.path), { etag: entry.etag, size: entry.size });
      } catch {
        return null;
      }
    });
    for (const step of steps) {
      if (step.kind === "unhydrated") {
        unhydrated.push({ path: step.entry.path, size: step.entry.size, reason: step.reason });
        continue;
      }
      const digest = hashed[step.hashIndex] ?? null;
      if (digest !== null) {
        files.push({ entry: step.entry, sha256: digest });
        total += step.entry.size;
      } else {
        unhydrated.push({ path: step.entry.path, size: step.entry.size, reason: "changing" });
      }
    }
  }
  return { files, unhydrated, total };
}

/** Who is calling, from headers alone. Controller and host headers are never mixed in one request. */
function callerOf(request: IncomingMessage): Caller {
  const header = (name: string) => request.headers[name];
  const hostSignal = HOST_REQUEST_HEADERS.some(name => header(name) !== undefined);
  const controller = header("x-atum-controller"), bearer = header("authorization");
  if (request.headers.cookie || request.headers.origin || request.headers["x-atum-principal"]) throw new WorkspaceError("not_eligible");
  if (!hostSignal) {
    if (!new RegExp(`^${UUID}$`).test(String(controller ?? "")) || typeof bearer !== "string" || !BEARER.test(bearer)) throw new WorkspaceError("not_eligible");
    return { kind: "controller", bearer, controller: String(controller) };
  }
  const computer = header("x-atum-computer"), incarnation = header("x-atum-incarnation"), credential = header("x-atum-runtime-credential");
  if (controller !== undefined || typeof bearer !== "string" || !HOST_BEARER.test(bearer) || typeof computer !== "string" || !HOST_UUID.test(computer)
    || typeof incarnation !== "string" || !HOST_UUID.test(incarnation) || typeof credential !== "string" || !HOST_CREDENTIAL.test(credential)
    || header(HOST_BRIDGE_HEADER) !== HOST_BRIDGE_VERSION) throw new WorkspaceError("not_eligible");
  return { kind: "host", headers: { authorization: bearer, "x-atum-computer": computer, "x-atum-incarnation": incarnation,
    "x-atum-runtime-credential": credential, [HOST_BRIDGE_HEADER]: HOST_BRIDGE_VERSION } };
}

export function workspaceBroker(config: WorkspaceBrokerConfig, requestImpl: typeof fetch = fetch) {
  const url = new URL(config.platformUrl);
  if ((url.protocol !== "https:" && !(config.allowInsecureTransport && url.protocol === "http:")) || url.pathname !== "/"
    || url.username || url.password || url.search || url.hash) throw Error("workspace_configuration_invalid");
  const now = config.now ?? Date.now;

  async function manifest(executor: string, da: Da, input: Record<string, any>, response: ServerResponse) {
    if (!manifestRequest(legacyShape(input)) || input.executorId !== executor) throw new WorkspaceError("invalid");
    {
      let authority = bound(checkedAuthority(active(await da(input)).authorization), input as any);
      const session = await workspaceSession(config.privateFiles, authority);
      const guard = async () => { bound(checkedAuthority(active(await da(input)).authorization), input as any); };
      const folder = await workspaceFolder(session, authority, guard);
      if (folder.activate) {
        authority = bound(checkedAuthority(active(await da({ executorId: executor, operation: "ws_place", ...termOf(input),
          grantId: input.grantId, taskId: input.taskId, step: "activate", resource: folder.resource,
          ...(folder.previous ? { previous: folder.previous } : {}) })).authorization), input as any);
      }
      const root = authority.workspace.resource;
      if (!root || !sameResource(root, folder.resource)) throw new WorkspaceError("unknown");
      const listing = await listWorkspace(session, root);
      // Pass one hashes each file of the hydration set with bounded concurrency, pinned to its
      // listed ETag, holding none of its bytes; pass two streams the same versions after the two JSON lines.
      const { files, unhydrated, total } = await hashManifestFiles(
        session,
        root,
        listing.entries.filter(item => item.kind === "file"),
      );
      const entries = [
        ...listing.entries.filter(item => item.kind === "container").map(item => ({ path: item.path, etag: item.etag, size: 0, sha256: ZERO, kind: "container" as const })),
        ...files.map(file => ({ path: file.entry.path, etag: file.entry.etag, size: file.entry.size, sha256: file.sha256, kind: "file" as const })),
      ].sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
      const head = Buffer.from(JSON.stringify({ entries, truncated: listing.truncated || unhydrated.length > 0, excluded: listing.excluded }) + "\n"
        + JSON.stringify({ v: 1, workspace: { resource: root, label: authority.workspace.label }, unhydrated: unhydrated.slice(0, LIMITS.manifestMaxEntries) }) + "\n");
      response.writeHead(200, { "content-type": WORKSPACE_TRANSFER_TYPE, "content-length": head.length + total });
      const write = async (chunk: Buffer) => { if (!response.write(chunk)) await new Promise(resolve => response.once("drain", resolve)); };
      await write(head);
      for (const entry of entries) if (entry.kind === "file") await session.pipe(reference(root, entry.path), { etag: entry.etag, size: entry.size }, write);
      response.end();
    }
  }

  async function read(executor: string, da: Da, input: Record<string, any>, response: ServerResponse) {
    if (!readRequest(legacyShape(input)) || input.executorId !== executor) throw new WorkspaceError("invalid");
    const answer = active(await da(input));
    const authority = bound(checkedAuthority(answer.authorization), input as any);
    const root = authority.workspace.resource;
    if (!root) throw new WorkspaceError("not_eligible");
    const session = await workspaceSession(config.privateFiles, authority);
    const folder = await session.stat(reference(root));
    if (!folder || folder.type !== RESOURCE_CONTAINER) throw new WorkspaceError("not_found");
    const listing = await listWorkspace(session, root);
    const wanted = input.resource as ResourceId;
    const candidates = sameResource(wanted, root)
      ? listing.entries.filter(item => item.kind === "file" && item.etag === input.etag)
      : listing.entries.filter(item => item.kind === "file" && sameResource(item.id, wanted));
    if (candidates.length !== 1) throw new WorkspaceError("not_found");
    const target = candidates[0]!;
    if (target.etag !== input.etag || target.size > LIMITS.outputMaxBytes) throw new WorkspaceError("conflict", 412);
    let bytes: Buffer;
    try { bytes = await session.download(reference(root, target.path), { etag: target.etag, size: target.size }); }
    catch { throw new WorkspaceError("conflict", 412); }
    const receipt = { resource: target.id, path: target.path, etag: target.etag, size: bytes.length, sha256: sha256(bytes) };
    response.writeHead(200, { "content-type": "application/octet-stream", "content-length": bytes.length,
      "x-atum-file-receipt": Buffer.from(JSON.stringify(receipt)).toString("base64url") });
    response.end(bytes);
    // Slow readers keep the payload alive until the socket flushes or closes.
    await finished(response, { cleanup: true });
  }

  async function stage(executor: string, da: Da, request: IncomingMessage, response: ServerResponse, formOk: (value: Record<string, any>) => boolean) {
    const input = headerJson(request.headers["x-atum-workspace-request"]) as Record<string, any>;
    if (!formOk(input) || !stageRequest(legacyShape(input)) || input.executorId !== executor || request.headers["content-type"] !== "application/octet-stream")
      throw new WorkspaceError("invalid");
    const bytes = await body(request, LIMITS.outputMaxBytes, input.size);
    if (sha256(bytes) !== input.sha256) throw new WorkspaceError("invalid");
    const authority = bound(checkedAuthority(active(await da(input)).authorization), input as any);
    const root = authority.workspace.resource;
    if (!root) throw new WorkspaceError("not_eligible");
    const guard = async () => { active(await da(input)); };
    let staged = false;
    try {
      const session = await workspaceSession(config.privateFiles, authority);
      const directory = `.atum/artifacts/${input.taskId}`, path = `${directory}/${input.artifactId}`;
      await session.ensureDirectories(root, directory, guard);
      const written = await session.upload(reference(root, path), bytes, { ifNotExist: true }, guard);
      if (written.state === "committed") staged = true;
      else if (written.state === "conflict") {
        // Already staged (a lost answer): the same bytes are the same artifact.
        const existing = await session.stat(reference(root, path));
        staged = !!existing && existing.type === RESOURCE_FILE && existing.size === bytes.length
          && await session.hash(reference(root, path), { etag: existing.etag, size: existing.size }) === input.sha256;
      }
    } catch (error) { if (error instanceof WorkspaceError) throw error; staged = false; }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({ artifactId: input.artifactId, staged }));
  }

  async function commit(executor: string, da: Da, input: Record<string, any>, response: ServerResponse) {
    if (!commitRequest(legacyShape(input)) || input.executorId !== executor) throw new WorkspaceError("invalid");
    const placements = input.placements as Placement[], dependencies = input.dependencies as Dependency[];
    // DA admits the placements; the dependency re-Stat is this broker's (below). The list stays
    // here: up to 5,000 entries would never fit the controller route's 8 KiB request bound, and
    // the input manifest hash already binds the inputs in DA's record.
    const admitted = await da({ ...input, dependencies: [] });
    if (admitted.state === "terminal") {
      // A finished commit runs nothing again: the identical request learns what it did.
      if (!commitResponse(admitted.result)) throw new WorkspaceError("unknown");
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify(admitted.result));
      return;
    }
    const authority = bound(checkedAuthority(active(admitted).authorization), input as any);
    const admissionId = admitted.admissionId as string;
    const artifacts = new Map<string, { sha256: string; size: number }>(
      (Array.isArray(admitted.artifacts) ? admitted.artifacts : []).map((item: any) => [String(item?.artifactId), { sha256: String(item?.sha256), size: Number(item?.size) }]));
    const step = (extra: Record<string, unknown>) => ({ executorId: executor, operation: "ws_place", ...termOf(input), grantId: input.grantId,
      taskId: input.taskId, admissionId, ...extra });
    let aborted = false;
    const guard = async () => {
      try { active(await da(step({ step: "guard" }))); }
      catch (error) { aborted = true; throw error; }
    };
    const outputs: Array<{ path: string; state: OutputState; placed: { resource: ResourceId; etag: string } | null; siblingPath: string | null }> = [];
    let changed: Array<{ path: string; expected: string; actual: string }> = [];
    const at = typeof admitted.commitAt === "number" ? admitted.commitAt : now();
    try {
      const root = authority.workspace.resource;
      if (!root) throw new WorkspaceError("not_eligible");
      const session = await workspaceSession(config.privateFiles, authority);
      await guard();
      const facts = await pool(dependencies, 8, async dependency => {
        if (!sameResource(dependency.resource, root)) return { path: dependency.path, expected: dependency.etag, actual: "absent" };
        const current = await session.stat(reference(root, dependency.path));
        return { path: dependency.path, expected: dependency.etag, actual: current && current.type === RESOURCE_FILE ? current.etag || "absent" : current?.etag || "absent" };
      });
      changed = facts.filter(fact => fact.actual !== fact.expected).sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
      const placementByPath = new Map<string, Placement>();
      for (const item of placements) {
        if (!placementByPath.has(item.path)) placementByPath.set(item.path, item);
      }
      const externalChecks = await pool(changed, 8, async fact => {
        const placement = placementByPath.get(fact.path);
        const artifact = placement && artifacts.get(placement.artifactId);
        if (!placement || !artifact) return fact;
        const current = await session.stat(reference(root, placement.path));
        if (current?.type === RESOURCE_FILE && current.size === artifact.size
          && await session.hash(reference(root, placement.path), { etag: current.etag, size: current.size }) === placement.sha256) {
          return null;
        }
        return fact;
      });
      changed = externalChecks.filter((fact): fact is NonNullable<typeof fact> => fact !== null);
      const date = new Date(at).toISOString().slice(0, 10);
      async function place(session: WorkspaceSession, root: ResourceId, item: Placement) {
        const notAttempted = { path: item.path, state: "not_attempted" as OutputState, placed: null, siblingPath: null };
        const artifact = artifacts.get(item.artifactId);
        if (!artifact || artifact.sha256 !== item.sha256) return notAttempted;
        const source = reference(root, `.atum/artifacts/${input.taskId}/${item.artifactId}`);
        const transfer = async (destination: Buffer, condition: Parameters<WorkspaceSession["transfer"]>[4]) => {
          const staged = await session.stat(source);
          if (!staged || staged.type !== RESOURCE_FILE || staged.size !== artifact.size) throw new WorkspaceError("not_found");
          return session.transfer(source, { etag: staged.etag, size: staged.size }, item.sha256, destination, condition, guard);
        };
        const matches = async (path: string, current: Cs3Info | null) => !!current && current.type === RESOURCE_FILE
          && current.size === artifact.size && await session.hash(reference(root, path), { etag: current.etag, size: current.size }) === item.sha256;
        const server: Cs3Info | null = await session.stat(reference(root, item.path));
        if (await matches(item.path, server)) return { path: item.path, state: "placed" as OutputState,
          placed: { resource: { ...server!.id, space: server!.id.space || root.space }, etag: server!.etag }, siblingPath: null };
        const decision = decidePlacement(item, { present: !!server, ...(server ? { etag: server.etag } : {}) }, changed.length > 0);
        if (decision.decision === "refused") return notAttempted;
        if (decision.decision === "place") {
          await session.ensureDirectories(root, directoryOf(item.path), guard);
          const written = await transfer(reference(root, item.path),
            item.mode === "create" ? { ifNotExist: true } : { ifMatch: item.baseEtag! });
          if (written.state === "committed") return { path: item.path, state: "placed" as OutputState, placed: { resource: written.resource, etag: written.etag }, siblingPath: null };
          if (written.state === "unknown") return { path: item.path, state: "unknown" as OutputState, placed: null, siblingPath: null };
          if (written.state === "refused") return notAttempted;
          // A conflict that arrived between the check and the write: keep both versions.
        }
        const sibling = siblingPath(item.path, date, input.taskId);
        if (!validPath(sibling) || excluded(sibling)) return notAttempted;
        await session.ensureDirectories(root, directoryOf(sibling), guard);
        if (await matches(sibling, await session.stat(reference(root, sibling))))
          return { path: item.path, state: "sibling" as OutputState, placed: null, siblingPath: sibling };
        const written = await transfer(reference(root, sibling), { ifNotExist: true });
        if (written.state === "committed") return { path: item.path, state: "sibling" as OutputState, placed: null, siblingPath: sibling };
        if (written.state === "unknown") return { path: item.path, state: "unknown" as OutputState, placed: null, siblingPath: null };
        return notAttempted;
      }
      for (const item of placements) {
        if (aborted) { outputs.push({ path: item.path, state: "not_attempted", placed: null, siblingPath: null }); continue; }
        try { outputs.push(await place(session, root, item)); }
        catch { outputs.push({ path: item.path, state: "unknown", placed: null, siblingPath: null }); }
      }
    } catch {
      // Nothing more is attempted; every placement not yet resolved is reported as such.
      for (const item of placements.slice(outputs.length)) outputs.push({ path: item.path, state: "unknown", placed: null, siblingPath: null });
    }
    const result = { result: commitResult(outputs.map(output => output.state), changed), dependencyCheck: { at, changed }, outputs };
    // DA records what happened, also after the lease ended. Its record keeps as much of the changed
    // list as fits the route's body bound; the controller's transaction manifest keeps all of it.
    const recorded = { ...result, dependencyCheck: { at, changed: [] as typeof changed } };
    for (const change of changed) {
      if (JSON.stringify(step({ step: "finish", result: { ...recorded, dependencyCheck: { at, changed: [...recorded.dependencyCheck.changed, change] } } })).length > 6144) break;
      recorded.dependencyCheck.changed.push(change);
    }
    // Incomplete readback is pending, not a terminal receipt. Identical replay can settle it.
    if (!outputs.some(output => output.state === "unknown")) {
      try {
        const receipt = await da(step({ step: "finish", result: recorded }));
        if (receipt.state !== "recorded") throw new WorkspaceError("unknown");
      } catch {
        // Placement proof without the durable receipt still needs identical-request replay.
        result.result = "unknown";
        for (const output of outputs) { output.state = "unknown"; output.placed = null; output.siblingPath = null; }
      }
    }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify(result));
  }

  async function record(executor: string, da: Da, request: IncomingMessage, response: ServerResponse, formOk: (value: Record<string, any>) => boolean) {
    const binding = headerJson(request.headers["x-atum-workspace-request"]) as Record<string, any>;
    if (!formOk(binding) || !recordRequest(legacyShape(binding)) || binding.executorId !== executor || request.headers["content-type"] !== "application/json")
      throw new WorkspaceError("invalid");
    const bytes = await body(request, 4 * 1024 * 1024);
    const manifest = json(bytes) as TransactionManifest;
    if (!transactionManifest(manifest) || manifest.taskId !== binding.taskId) throw new WorkspaceError("invalid");
    const recordSha256 = sha256(bytes);
    const recordStep = { executorId: executor, operation: "ws_place", ...termOf(binding), grantId: binding.grantId, taskId: binding.taskId,
      step: "record", recordSha256, summary: { result: manifest.result, inputManifestHash: manifest.inputManifestHash,
        outputs: manifest.outputs.map(output => ({ path: output.path, state: output.state })) } };
    const authority = bound(checkedAuthority(active(await da(recordStep)).authorization), binding as any);
    const root = authority.workspace.resource;
    if (!root || !sameResource(root, manifest.workspace.resource) || manifest.workspace.label !== authority.workspace.label
      || manifest.owner !== authority.principal || manifest.agent !== authority.agent || manifest.leaseGeneration !== authority.leaseGeneration)
      throw new WorkspaceError("invalid");
    const guard = async () => { active(await da(recordStep)); };
    let recorded = false;
    try {
      const session = await workspaceSession(config.privateFiles, authority);
      const path = `.atum/tasks/${binding.taskId}.json`;
      await session.ensureDirectories(root, ".atum/tasks", guard);
      const written = await session.upload(reference(root, path), bytes, { ifNotExist: true }, guard);
      if (written.state === "committed") recorded = true;
      else if (written.state === "conflict") {
        const existing = await session.stat(reference(root, path));
        recorded = !!existing && existing.size === bytes.length
          && await session.hash(reference(root, path), { etag: existing.etag, size: existing.size }) === recordSha256;
      }
    } catch (error) { if (error instanceof WorkspaceError) throw error; recorded = false; }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({ recorded }));
  }

  return async (request: IncomingMessage, response: ServerResponse, route: RegExpExecArray): Promise<void> => {
    response.setHeader("cache-control", "no-store");
    try {
      const [, executor, action] = route;
      const caller = callerOf(request);
      const expected = action === "stage" || action === "record" ? "PUT" : "POST";
      if (request.method !== expected) throw new WorkspaceError("invalid");
      const da = daClient(config, executor!, caller, requestImpl);
      const host = caller.kind === "host";
      // The body's form must be the caller's: a host step names its process, a controller step its lease.
      const formOk = (value: Record<string, any>) => host ? hostFieldsValid(value) && value.agent === executor : !("processCredentialId" in value);
      if (action === "stage") return await exclusive(() => stage(executor!, da, request, response, formOk));
      if (action === "record") return await exclusive(() => record(executor!, da, request, response, formOk));
      if (request.headers["content-type"] !== "application/json") throw new WorkspaceError("invalid");
      const readInput = async () => {
        const input = json(await body(request, action === "commit" ? 2 * 1024 * 1024 : 4096)) as Record<string, any>;
        if (!input || typeof input !== "object" || Array.isArray(input) || !formOk(input)) throw new WorkspaceError("invalid");
        return input;
      };
      if (action === "abandon") {
        const input = await readInput();
        if (!abandonRequest(legacyShape(input)) || input.executorId !== executor) throw new WorkspaceError("invalid");
        const answer = await da(input);
        if (answer.state !== "abandoned" || Object.keys(answer).length !== 1) throw new WorkspaceError("unknown");
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify(answer));
        return;
      }
      return await exclusive(async () => {
        const input = await readInput();
        if (action === "manifest") return manifest(executor!, da, input, response);
        if (action === "read") return read(executor!, da, input, response);
        return commit(executor!, da, input, response);
      });
    } catch (error) {
      // No provider response, key, ticket URL or exception text crosses this boundary.
      if (response.headersSent || response.destroyed) { response.destroy(); return; }
      const failure = error instanceof WorkspaceError ? error : new WorkspaceError("unknown");
      response.writeHead(failure.status, { "content-type": "application/json" });
      response.end(JSON.stringify(wsError(failure)));
    }
  };
}
