// Native Node 24 Google Drive v3 hot-index / cold-pointer sync & fail-closed purge engine
// (REQ-GBRAIN-LIVE-01 G2-B Part 2, Astra P0 Amendment #4).
// Zero rclone, zero refresh tokens on S2, zero new npm dependencies.
import { randomUUID } from 'node:crypto';
import { chmod, lstat, mkdir, open, readFile, readdir, realpath, rename, rm, statfs, unlink, writeFile } from 'node:fs/promises';
import { basename, dirname, join, relative, resolve, sep } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { overlapsCanonicalAtumDrive, resolveExistingRealPath } from './_helpers.mjs';
import {
  DEFAULT_CATALOGUE_MAX_ROWS,
  DEFAULT_GOOGLE_DRIVE_BASE,
  DEFAULT_MAX_FILE_BYTES,
  DEFAULT_MAX_FILES,
  DEFAULT_MAX_TOTAL_BYTES,
  GOOGLE_PROVENANCE_TAG,
  MAX_GBRAIN_SLUG_LENGTH,
  RESERVED_NATIVE_SOURCE_IDS,
  assertContainedPath,
  assertRealDirectoryUnder,
  boundStagedPath,
  buildGoogleCataloguePages,
  compareRelativePaths,
  deriveSlug,
  googleFileLink,
  hashSha256,
  hasValidStagedFileFrontmatter,
  inspectStagedFileContained,
  needsStagedPathBounding,
  parseGoogleCataloguePagePath,
  parseYamlFrontmatter,
  pathsOverlap,
  pruneStageTree,
  readFileContained,
  toStagedPath,
  validateRelativePath,
  validateRelativeSegment,
  writeStagedFileContained,
} from './projection.mjs';

export const GDRIVE_CHECKPOINT_SCHEMA = 'atum.drive-brain.gdrive-checkpoint/1';
// State v1 upgrade: a missing initialScan means list from scratch when the
// checkpoint has no token. Capture pendingStartPageToken before that listing.
// While paging, files and priorStagedFiles are disjoint. Once paging finishes,
// only files is needed. Elapsed slices keep the pending token until every
// item has a result (including cap exclusions), then delta replays scan-time
// edits. An incomplete delta never mutates the committed snapshot or stage.
export const GDRIVE_STATE_SCHEMA = 'atum.drive-brain.gdrive-state/1';
export const GDRIVE_CHECKPOINT_FILE = 'gdrive-checkpoint.json';
export const GDRIVE_STATE_FILE = 'gdrive-state.json';
export const GDRIVE_SOURCE_ID = 'gdrive';
export const GDRIVE_PURGE_SOURCES = Object.freeze(['gdrive', 'notes-g']);
export const DEFAULT_GDRIVE_ROOT_NAME = 'GoogleDrive';
export const DEFAULT_GDRIVE_MAX_ELAPSED_MS = 50 * 60 * 1000; // 50 minutes
export const DEFAULT_MIN_FREE_BYTES = 1024 * 1024 * 1024; // 1 GiB
export const DEFAULT_MIN_FREE_RATIO = 0.10; // 10%
export const GOOGLE_DRIVE_API_BASE = 'https://www.googleapis.com/drive/v3';
export const HOST_BRIDGE_HEADER = 'X-Atum-Host-Bridge-Contract';
export const HOST_BRIDGE_VERSION = 'atum.s2.host-bridge/1.0.0';
export const GDRIVE_LOOPBACK_TOKEN_PATH = '/v1/gdrive-index/token';
export const GDRIVE_LOOPBACK_CHECK_PATH = '/v1/gdrive-index/check';
const CANONICAL_OWNER_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export const GDRIVE_INDEX_STATES = Object.freeze([
  'loading',
  'empty',
  'ok',
  'partial',
  'denied',
  'offline',
  'quota',
  'error',
]);

const GOOGLE_FOLDER_MIME = 'application/vnd.google-apps.folder';
const GOOGLE_EXPORT_MAP = Object.freeze({
  'application/vnd.google-apps.document': { exportMime: 'text/plain', ext: '.md' },
  'application/vnd.google-apps.spreadsheet': { exportMime: 'text/csv', ext: '.md' },
  'application/vnd.google-apps.presentation': { exportMime: 'text/plain', ext: '.md' },
});
const HOT_UPLOAD_EXT_RE = /\.(?:md|txt)$/i;
const QUOTA_REASONS = new Set([
  'rateLimitExceeded',
  'userRateLimitExceeded',
  'quotaExceeded',
  'dailyLimitExceeded',
  'sharingRateLimitExceeded',
]);
const FILE_UNREADABLE_REASONS = new Set([
  'insufficientFilePermissions',
  'cannotDownloadFile',
  'fileNotDownloadable',
  'notFound',
]);
const DEFAULT_QUOTA_BACKOFF_MS = 60_000;
const GDRIVE_DOWNLOAD_CONCURRENCY = 4;
export const DEFAULT_GDRIVE_RETRY_MAX_ATTEMPTS = 3;
export const DEFAULT_GDRIVE_RETRY_BASE_DELAY_MS = 250;
export const DEFAULT_GDRIVE_RETRY_MAX_DELAY_MS = 30_000;
const DRIVE_LIST_FIELDS = 'nextPageToken,files(id,name,mimeType,size,modifiedTime,parents,trashed,webViewLink,md5Checksum)';
const DRIVE_CHANGES_FIELDS = 'nextPageToken,newStartPageToken,changes(fileId,removed,file(id,name,mimeType,size,modifiedTime,parents,trashed,webViewLink,md5Checksum))';

function emptyCounts() {
  return {
    hot: 0,
    cold: 0,
    cataloguePages: 0,
    skippedOversize: 0,
    skippedType: 0,
    remaining: 0,
    deleted: 0,
    totalHotBytes: 0,
  };
}

async function nearestExistingDir(targetPath) {
  let probe = resolve(targetPath);
  while (true) {
    try {
      return await realpath(probe);
    } catch {
      const parent = dirname(probe);
      if (parent === probe) return probe;
      probe = parent;
    }
  }
}

export async function assertGdriveStageIsolation(stageRoot, {
  stateDir = null,
  nativeDriveRoot = null,
  protectedPaths = [],
} = {}) {
  if (typeof stageRoot !== 'string' || !stageRoot || /[\x00-\x1f\x7f]/.test(stageRoot)) {
    throw Error('provenance_boundary_violation');
  }
  const candidates = [stageRoot, ...(stateDir ? [stateDir] : [])];
  const protectedList = [
    ...(nativeDriveRoot ? [nativeDriveRoot] : []),
    ...(Array.isArray(protectedPaths) ? protectedPaths : []),
  ].filter(p => typeof p === 'string' && p.length > 0);

  const resolvedProtected = [];
  for (const p of protectedList) {
    resolvedProtected.push(resolve(p), await resolveExistingRealPath(p));
  }

  for (const candidate of candidates) {
    const lex = resolve(candidate);
    const real = await resolveExistingRealPath(lex);
    if (overlapsCanonicalAtumDrive(lex) || overlapsCanonicalAtumDrive(real)) {
      throw Error('provenance_boundary_violation');
    }
    for (const prot of resolvedProtected) {
      if (pathsOverlap(lex, prot) || pathsOverlap(real, prot)) {
        throw Error('provenance_boundary_violation');
      }
    }
  }
}

export async function preflightGdriveDisk(targetPath, {
  statfsImpl = statfs,
  minFreeBytes = DEFAULT_MIN_FREE_BYTES,
  minFreeRatio = DEFAULT_MIN_FREE_RATIO,
} = {}) {
  const probe = await nearestExistingDir(targetPath);
  const st = await statfsImpl(probe);
  const bsize = Number(st?.bsize);
  const blocks = Number(st?.blocks);
  const bavail = Number(st?.bavail);
  if (!Number.isFinite(bsize) || bsize <= 0 || !Number.isFinite(blocks) || blocks <= 0 || !Number.isFinite(bavail) || bavail < 0) {
    const err = Error('insufficient_disk_space');
    err.code = 'insufficient_disk_space';
    throw err;
  }
  const totalBytes = blocks * bsize;
  const freeBytes = bavail * bsize;
  const freeRatio = totalBytes > 0 ? freeBytes / totalBytes : 0;
  if (freeBytes < minFreeBytes || freeRatio < minFreeRatio) {
    const err = Error('insufficient_disk_space');
    err.code = 'insufficient_disk_space';
    err.freeBytes = freeBytes;
    err.totalBytes = totalBytes;
    err.freeRatio = freeRatio;
    throw err;
  }
  return { ok: true, freeBytes, totalBytes, freeRatio };
}

function parseExplicitRetryAfterMs(response, nowMs = Date.now()) {
  const header = response?.headers?.get?.('retry-after');
  if (!header) return null;
  const trimmed = String(header).trim();
  if (!trimmed) return null;
  // Date.parse interprets "-1" as a date in 2001. Only parse HTTP dates here.
  // Keep overflowing digit strings above the retry cap, never wrap them into an immediate retry.
  if (/^\d+$/.test(trimmed)) return Number(trimmed) * 1000;
  if (!/^[a-z]{3,9}[, ]/i.test(trimmed) || !/\d\d:\d\d:\d\d/.test(trimmed)) return null;
  const parsedDate = Date.parse(trimmed);
  if (Number.isFinite(parsedDate)) {
    return Math.max(0, parsedDate - nowMs);
  }
  return null;
}

function parseRetryAfterMs(response, nowMs = Date.now()) {
  const explicit = parseExplicitRetryAfterMs(response, nowMs);
  if (explicit === null) return DEFAULT_QUOTA_BACKOFF_MS;
  return Math.min(3_600_000, Math.max(100, explicit));
}

function discardBody(body) {
  // Cancellation closes a ReadableStream immediately, but the producer's cleanup
  // promise may reject or never settle. It must not hold up abort or backoff.
  try { Promise.resolve(body?.cancel?.()).catch(() => {}); } catch { /* already closed */ }
}

const TRANSIENT_DRIVE_ERRORS = new Set([
  'ECONNRESET', 'ECONNREFUSED', 'EPIPE', 'ETIMEDOUT', 'EAI_AGAIN', 'ENETUNREACH', 'EHOSTUNREACH',
  'UND_ERR_CONNECT_TIMEOUT', 'UND_ERR_HEADERS_TIMEOUT', 'UND_ERR_BODY_TIMEOUT', 'UND_ERR_SOCKET',
]);

async function readJsonSafe(response, maxBytes = 1024 * 1024) {
  try {
    const bounded = await readBoundedUtf8(response, maxBytes);
    if (!bounded.ok) return null;
    return JSON.parse(bounded.content);
  } catch {
    return null;
  }
}

// Streaming bounded body read up to maxBytes + 1: an oversize Google export NEVER OOMs the process.
export async function readBoundedUtf8(response, maxBytes) {
  const contentLengthHeader = response.headers?.get?.('content-length');
  if (contentLengthHeader !== null && contentLengthHeader !== undefined && contentLengthHeader !== '') {
    const declared = Number(contentLengthHeader);
    if (Number.isFinite(declared) && declared > maxBytes) {
      discardBody(response.body);
      return { ok: false, reason: 'oversize', size: declared };
    }
  }
  const reader = response.body?.getReader?.();
  if (!reader) {
    const buf = Buffer.from(await response.arrayBuffer());
    if (buf.byteLength > maxBytes) return { ok: false, reason: 'oversize', size: buf.byteLength };
    if (buf.includes(0)) return { ok: false, reason: 'binary_nul', size: buf.byteLength };
    return { ok: true, content: buf.toString('utf8'), size: buf.byteLength };
  }
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = Buffer.isBuffer(value) ? value : Buffer.from(value);
      total += chunk.byteLength;
      if (total > maxBytes) {
        discardBody(reader);
        return { ok: false, reason: 'oversize', size: total };
      }
      if (chunk.includes(0)) {
        discardBody(reader);
        return { ok: false, reason: 'binary_nul', size: total };
      }
      chunks.push(chunk);
    }
    return { ok: true, content: Buffer.concat(chunks, total).toString('utf8'), size: total };
  } finally {
    try { reader.releaseLock(); } catch { /* already released */ }
  }
}

function sanitizeSegment(rawName, fallback = 'untitled') {
  let cleaned = String(rawName ?? '')
    .replace(/[/\\\x00-\x1f\x7f]/g, '_')
    .trim();
  while (cleaned.startsWith('.')) cleaned = cleaned.slice(1).trim();
  if (!cleaned || cleaned === '.' || cleaned === '..') cleaned = fallback;
  if (!validateRelativeSegment(cleaned)) cleaned = fallback;
  return cleaned;
}

function appendFileIdDisambiguator(fileName, fileId) {
  const shortId = String(fileId).replace(/[^A-Za-z0-9_-]/g, '').slice(0, 8) || 'dup';
  const dot = fileName.lastIndexOf('.');
  if (dot > 0 && dot < fileName.length - 1) {
    return `${fileName.slice(0, dot)}--${shortId}${fileName.slice(dot)}`;
  }
  return `${fileName}--${shortId}`;
}

export function classifyGoogleFile(file, maxFileBytes = DEFAULT_MAX_FILE_BYTES) {
  const mimeType = typeof file?.mimeType === 'string' ? file.mimeType : '';
  const name = typeof file?.name === 'string' ? file.name : '';
  if (mimeType === GOOGLE_FOLDER_MIME) {
    return { kind: 'folder' };
  }
  const exported = GOOGLE_EXPORT_MAP[mimeType];
  if (exported) {
    return {
      kind: 'hot',
      fetchMode: 'export',
      exportMime: exported.exportMime,
      stagedExt: exported.ext,
      mimeType,
    };
  }
  if (HOT_UPLOAD_EXT_RE.test(name)) {
    const declaredSize = file?.size !== undefined && file?.size !== null ? Number(file.size) : 0;
    if (Number.isFinite(declaredSize) && declaredSize > maxFileBytes) {
      return { kind: 'cold', reason: 'oversize', sizeBytes: declaredSize, mimeType };
    }
    return {
      kind: 'hot',
      fetchMode: 'media',
      stagedExt: null,
      declaredSize: Number.isFinite(declaredSize) ? declaredSize : 0,
      mimeType,
    };
  }
  const sizeBytes = file?.size !== undefined && file?.size !== null && Number.isFinite(Number(file.size))
    ? Number(file.size)
    : 0;
  return { kind: 'cold', reason: 'unsupported_type', sizeBytes, mimeType };
}

export function formatGoogleStagedDocument({
  originalPath,
  fileId,
  modifiedTime = '',
  rawContent,
  isText = false,
}) {
  const link = googleFileLink(fileId);
  const safePath = String(originalPath ?? '').replace(/[\r\n]/g, ' ');
  const safeModified = String(modifiedTime || 'unknown').replace(/[\r\n]/g, ' ');
  const header = [
    'Source: Google Drive',
    `Path: ${safePath}`,
    `Link: [Open in Google Drive](${link})`,
    `Modified: ${safeModified}`,
    `Provenance: ${GOOGLE_PROVENANCE_TAG}`,
  ].join('\n');

  if (isText) {
    const body = String(rawContent ?? '').replace(/^\uFEFF/, '');
    return `${header}\n\n${body}`;
  }
  const fm = parseYamlFrontmatter(rawContent);
  if (fm.hasFrontmatter) {
    const cleanedBody = fm.body.replace(/^(?:\r?\n)+/, '');
    if (fm.sanitizedFrontmatter) {
      return `${fm.sanitizedFrontmatter}\n\n${header}\n\n${cleanedBody}`;
    }
    return `${header}\n\n${cleanedBody}`;
  }
  return `${header}\n\n${fm.body}`;
}

async function syncDirectoryBestEffort(dirPath) {
  let dirHandle = null;
  try {
    dirHandle = await open(dirPath, 'r');
    await dirHandle.sync();
  } catch (error) {
    // Some non-POSIX/virtual filesystems reject fsync on directories (EINVAL/EBADF/EISDIR/EPERM).
    if (!['EINVAL', 'EBADF', 'EISDIR', 'EPERM', 'ENOTSUP'].includes(error?.code)) throw error;
  } finally {
    await dirHandle?.close().catch(() => {});
  }
}

async function writeJsonAtomic(filePath, data) {
  const dir = dirname(filePath);
  await mkdir(dir, { recursive: true, mode: 0o700 });
  const tmp = `${filePath}.${process.pid}.${randomUUID().slice(0, 8)}.tmp`;
  const payload = `${JSON.stringify(data, null, 2)}\n`;
  let handle = null;
  try {
    handle = await open(tmp, 'wx', 0o600);
    await handle.writeFile(payload, 'utf8');
    await handle.chmod(0o600);
    await handle.sync();
  } catch (error) {
    await handle?.close().catch(() => {});
    await unlink(tmp).catch(() => {});
    throw error;
  }
  await handle.close();
  await rename(tmp, filePath);
  await syncDirectoryBestEffort(dir);
}

async function readJsonIfPresent(filePath) {
  try {
    return JSON.parse(await readFile(filePath, 'utf8'));
  } catch (error) {
    if (error?.code === 'ENOENT') return null;
    return null;
  }
}

const LOCAL_BROKER_NON_PURGE_ERROR_CODES = new Set([
  'gdrive_broker_auth_failed',
  'gdrive_broker_host_auth_failed',
  'gdrive_broker_token_refused',
  'contract_version_refused',
  'address_refused',
  'route_refused',
  'credential_refused',
  'owner_mismatch',
]);

// Only explicit, unambiguous Google connection/revision denial reasons may trigger
// destructive Google Drive index purge. Bare or unrecognized 403 envelopes (e.g.
// Shell host-enrollment rejections or proxy refusals) MUST preserve the last good index.
const EXPLICIT_GOOGLE_DENIAL_REASONS = new Set([
  'google_connection_refused',
  'google_revision_mismatch',
  'not_eligible',
  'disconnected',
  'revoked',
  'revision_mismatch',
]);

function createBrokerClient({
  base,
  buildHeaders,
  buildTokenBody,
  buildCheckBody,
  tokenPath,
  checkPath,
  fetchImpl = fetch,
  timeoutMs = 15_000,
}) {
  const postBroker = async (path, body, { signal } = {}) => {
    const reqSignal = signal
      ? AbortSignal.any([signal, AbortSignal.timeout(timeoutMs)])
      : AbortSignal.timeout(timeoutMs);
    let response;
    try {
      response = await fetchImpl(`${base}${path}`, {
        method: 'POST',
        headers: buildHeaders(),
        body: JSON.stringify(body),
        redirect: 'error',
        cache: 'no-store',
        signal: reqSignal,
      });
    } catch (error) {
      if (signal?.aborted) throw Error('gdrive_sync_aborted');
      return { ok: false, offline: true, status: 0, reason: 'broker_unreachable' };
    }
    const parsed = await readJsonSafe(response, 64 * 1024);
    if (response.status === 401) {
      return {
        ok: false,
        authFailed: true,
        denied: false,
        error: true,
        status: 401,
        reason: typeof parsed?.error === 'string'
          ? parsed.error
          : (typeof parsed?.reason === 'string' ? parsed.reason : 'gdrive_broker_auth_failed'),
      };
    }
    if (response.status === 403) {
      const explicitReason = typeof parsed?.reason === 'string' ? parsed.reason : null;
      const errorCode = typeof parsed?.error === 'string' ? parsed.error : null;
      const code = explicitReason ?? errorCode ?? 'gdrive_broker_refused_unconfirmed';
      if (LOCAL_BROKER_NON_PURGE_ERROR_CODES.has(code)
        || !explicitReason
        || !EXPLICIT_GOOGLE_DENIAL_REASONS.has(explicitReason)) {
        return {
          ok: false,
          authFailed: true,
          denied: false,
          error: true,
          status: 403,
          reason: code,
        };
      }
      return {
        ok: false,
        denied: true,
        status: 403,
        reason: explicitReason,
      };
    }
    if (response.status === 429) {
      return { ok: false, quota: true, status: 429, retryAfterMs: parseRetryAfterMs(response) };
    }
    if (response.status >= 500) {
      return { ok: false, offline: true, status: response.status, reason: 'broker_unavailable' };
    }
    if (!response.ok) {
      return {
        ok: false,
        status: response.status,
        error: true,
        reason: typeof parsed?.reason === 'string' ? parsed.reason : `broker_http_${response.status}`,
      };
    }
    return { ok: true, status: response.status, body: parsed };
  };

  return {
    async mintToken({ signal } = {}) {
      const res = await postBroker(tokenPath, buildTokenBody(), { signal });
      if (!res.ok) return res;
      const body = res.body;
      if (!body || typeof body.accessToken !== 'string' || !body.accessToken
        || !Number.isSafeInteger(body.connectionRevision) || body.connectionRevision < 1) {
        return { ok: false, offline: true, status: 503, reason: 'invalid_broker_token_response' };
      }
      if ('refreshToken' in body || 'refresh_token' in body || 'refreshCiphertext' in body) {
        return { ok: false, error: true, status: 503, reason: 'unexpected_refresh_token' };
      }
      // Return only in-memory short-lived access token + revision + scopes.
      return {
        ok: true,
        accessToken: body.accessToken,
        expiresAt: typeof body.expiresAt === 'number' ? body.expiresAt : null,
        connectionRevision: body.connectionRevision,
        scopes: Array.isArray(body.scopes) ? [...body.scopes] : [],
      };
    },
    async checkRevision(connectionRevision, { signal } = {}) {
      const res = await postBroker(checkPath, buildCheckBody(connectionRevision), { signal });
      if (!res.ok) return res;
      const body = res.body;
      if (!body || body.state !== 'active' || body.connectionRevision !== connectionRevision) {
        return { ok: false, denied: true, status: 403, reason: 'revision_mismatch' };
      }
      return { ok: true, connectionRevision };
    },
  };
}

export function validateLoopbackBrokerBaseUrl(baseUrl) {
  let parsed;
  try {
    parsed = new URL(String(baseUrl ?? ''));
  } catch {
    throw Error('gdrive_broker_loopback_required');
  }
  const host = parsed.hostname.toLowerCase();
  if (parsed.protocol !== 'http:'
    || host !== '127.0.0.1'
    || parsed.username
    || parsed.password
    || parsed.search
    || parsed.hash
    || (parsed.pathname && parsed.pathname !== '/')) {
    throw Error('gdrive_broker_loopback_required');
  }
  return parsed.origin;
}

export function createLoopbackGoogleDriveBroker({
  baseUrl,
  owner,
  token,
  tokenPath = GDRIVE_LOOPBACK_TOKEN_PATH,
  checkPath = GDRIVE_LOOPBACK_CHECK_PATH,
  fetchImpl = fetch,
  timeoutMs = 15_000,
}) {
  const base = validateLoopbackBrokerBaseUrl(baseUrl);
  const normalizedOwner = typeof owner === 'string' ? owner.trim().toLowerCase() : '';
  if (!CANONICAL_OWNER_UUID_RE.test(normalizedOwner)) {
    throw Error('gdrive_broker_required');
  }
  if (typeof token !== 'string' || !token || /\s/.test(token)) {
    throw Error('gdrive_broker_required');
  }
  return createBrokerClient({
    base,
    buildHeaders: () => ({
      [HOST_BRIDGE_HEADER]: HOST_BRIDGE_VERSION,
      authorization: `Bearer ${token}`,
      'x-atum-owner': normalizedOwner,
      'content-type': 'application/json',
      accept: 'application/json',
    }),
    buildTokenBody: () => ({ owner: normalizedOwner }),
    buildCheckBody: connectionRevision => ({ owner: normalizedOwner, connectionRevision }),
    tokenPath,
    checkPath,
    fetchImpl,
    timeoutMs,
  });
}

export function createShellGoogleDriveBroker({
  baseUrl,
  hostSecret,
  computer,
  incarnation,
  runtimeCredential,
  owner,
  agent,
  generation,
  processCredentialId,
  tokenPath = '/api/matrix/v1/cloud/host/google-drive-index/token',
  checkPath = '/api/matrix/v1/cloud/host/google-drive-index/check',
  fetchImpl = fetch,
  timeoutMs = 15_000,
}) {
  const base = String(baseUrl ?? '').replace(/\/$/, '');
  const buildHeaders = () => ({
    [HOST_BRIDGE_HEADER]: HOST_BRIDGE_VERSION,
    authorization: `Bearer ${hostSecret}`,
    'x-atum-computer': computer,
    'x-atum-incarnation': incarnation,
    'x-atum-runtime-credential': runtimeCredential,
    'content-type': 'application/json',
    accept: 'application/json',
  });
  const baseBody = () => ({
    owner,
    agent,
    generation,
    operationId: randomUUID(),
    processCredentialId,
  });
  return createBrokerClient({
    base,
    buildHeaders,
    buildTokenBody: () => baseBody(),
    buildCheckBody: connectionRevision => ({ ...baseBody(), connectionRevision }),
    tokenPath,
    checkPath,
    fetchImpl,
    timeoutMs,
  });
}

function extractDriveErrorReason(parsed) {
  const first = parsed?.error?.errors?.[0];
  if (typeof first?.reason === 'string') return first.reason;
  if (typeof parsed?.error?.status === 'string') return parsed.error.status;
  return null;
}

function buildFolderPaths(foldersById, rootFolderId, rootName) {
  const cache = new Map();
  const resolveFolder = (folderId, visiting = new Set()) => {
    if (!folderId) return rootFolderId ? null : [rootName];
    if (rootFolderId && folderId === rootFolderId) return [rootName];
    if (cache.has(folderId)) return cache.get(folderId);
    if (visiting.has(folderId)) return null; // cycle guard
    const folder = foldersById[folderId];
    if (!folder) {
      return rootFolderId ? null : [rootName];
    }
    visiting.add(folderId);
    const parentId = Array.isArray(folder.parents) && folder.parents.length > 0 ? folder.parents[0] : null;
    const parentParts = resolveFolder(parentId, visiting);
    visiting.delete(folderId);
    if (!parentParts) {
      cache.set(folderId, null);
      return null;
    }
    const parts = [...parentParts, sanitizeSegment(folder.name, 'folder')];
    cache.set(folderId, parts);
    return parts;
  };
  return resolveFolder;
}

function computeFileLogicalPath(file, resolveFolder, rootFolderId, rootName) {
  const parents = Array.isArray(file.parents) ? file.parents : [];
  let folderParts = null;
  if (parents.length === 0) {
    folderParts = rootFolderId ? null : [rootName];
  } else {
    for (const parentId of parents) {
      const resolved = resolveFolder(parentId);
      if (resolved) {
        folderParts = resolved;
        break;
      }
    }
  }
  if (!folderParts) return null;
  const safeFile = sanitizeSegment(file.name, `file-${file.id}`);
  return {
    folder: folderParts.join('/'),
    originalPath: [...folderParts, safeFile].join('/'),
    safeName: safeFile,
  };
}

// Import walks the entire live stage, including files promoted before a
// failed first import. Recover only derived paths, never IDs from file bodies.
async function recoverStagedPaths(stageReal, previous, keep) {
  async function walk(dir) {
    for (const entry of await readdir(dir, { withFileTypes: true })) {
      if (entry.isSymbolicLink()) throw Error('stage_path_escape_rejected');
      const path = assertContainedPath(stageReal, join(dir, entry.name), 'stage_path_escape_rejected');
      if (entry.isDirectory()) {
        const child = await assertRealDirectoryUnder(dir, path);
        if (child) await walk(child);
        continue;
      }
      const rel = relative(stageReal, path);
      if (!entry.isFile() || !/\.mdx?$/i.test(rel) || previous.has(rel) || keep.has(rel)) continue;
      if (!validateRelativePath(rel)) throw Error('stage_path_escape_rejected');
      previous.set(rel, {
        originalPath: rel, slug: deriveSlug(rel), fileId: null,
        isCatalogue: Boolean(parseGoogleCataloguePagePath(rel)), recovered: true,
      });
    }
  }
  await walk(stageReal);
}

function sameStringArray(a, b) {
  const arrA = Array.isArray(a) ? a : [];
  const arrB = Array.isArray(b) ? b : [];
  if (arrA.length !== arrB.length) return false;
  for (let i = 0; i < arrA.length; i += 1) {
    if (arrA[i] !== arrB[i]) return false;
  }
  return true;
}

function isSameDriveFileMetadata(prev, next) {
  if (!prev || !next) return false;
  if (prev.name !== next.name) return false;
  if (prev.mimeType !== next.mimeType) return false;
  if ((prev.size ?? null) !== (next.size ?? null)) return false;
  if ((prev.modifiedTime ?? '') !== (next.modifiedTime ?? '')) return false;
  if ((prev.md5Checksum ?? null) !== (next.md5Checksum ?? null)) return false;
  if (!sameStringArray(prev.parents, next.parents)) return false;
  return true;
}

function cloneFileRecord(record) {
  return {
    ...record,
    parents: Array.isArray(record?.parents) ? [...record.parents] : [],
  };
}

function cloneFolderRecord(record) {
  return {
    ...record,
    parents: Array.isArray(record?.parents) ? [...record.parents] : [],
  };
}

function cloneRecordMap(map, cloner) {
  const out = {};
  if (map && typeof map === 'object') {
    for (const [id, rec] of Object.entries(map)) {
      if (rec && typeof rec === 'object') out[id] = cloner(rec);
    }
  }
  return out;
}

async function isStagedFilePresent(stageReal, relPath, contentHash, maxBytes) {
  if (!validateRelativePath(relPath)) throw Error('stage_path_escape_rejected');
  const target = assertContainedPath(stageReal, join(stageReal, relPath), 'stage_path_escape_rejected');
  try {
    // Even an in-tree symlink can redirect reuse to another document and is
    // subsequently unlinked by pruning. Check every component before opening.
    let parent = stageReal;
    for (const segment of relPath.split('/').slice(0, -1)) {
      parent = await assertRealDirectoryUnder(parent, join(parent, segment));
      if (!parent) return false;
    }
    const st = await lstat(target);
    if (!st.isFile() || st.nlink !== 1) throw Error('stage_path_escape_rejected');
    // Interrupted promotions can leave new bytes under the last committed path,
    // and legacy runs before strict YAML validation may have staged broken `---`
    // frontmatter at byte 0 that crashes `gbrain import`. Refuse reuse of either.
    const staged = await inspectStagedFileContained(target, stageReal, maxBytes);
    return staged.ok && staged.contentHash === contentHash && staged.frontmatterValid;
  } catch (error) {
    if (error?.code === 'ENOENT') return false;
    throw error;
  }
}

async function isStagedFileFrontmatterValid(stageReal, relPath, maxBytes) {
  if (!validateRelativePath(relPath)) throw Error('stage_path_escape_rejected');
  const target = assertContainedPath(stageReal, join(stageReal, relPath), 'stage_path_escape_rejected');
  try {
    let parent = stageReal;
    for (const segment of relPath.split('/').slice(0, -1)) {
      parent = await assertRealDirectoryUnder(parent, join(parent, segment));
      if (!parent) return true;
    }
    const st = await lstat(target);
    if (!st.isFile() || st.nlink !== 1) throw Error('stage_path_escape_rejected');
    return await hasValidStagedFileFrontmatter(target, stageReal, maxBytes);
  } catch (error) {
    if (error?.code === 'ENOENT') return true;
    throw error;
  }
}

function deriveHotStagedRelPath(
  originalPath,
  classification,
  fileId,
  usedFoldedPaths,
  reservedPrevPaths = null,
  usedSlugs = null,
  reservedPrevSlugs = null,
  occupiedFolders = null,
) {
  let baseCandidate;
  if (classification.fetchMode === 'export') {
    const ext = (classification.stagedExt || '.md').toLowerCase();
    baseCandidate = originalPath.toLowerCase().endsWith(ext)
      ? `${originalPath.slice(0, -ext.length)}${ext}`
      : `${originalPath}${ext}`;
  } else {
    baseCandidate = toStagedPath(originalPath);
  }
  if (!validateRelativePath(baseCandidate)) {
    throw Error('stage_path_escape_rejected');
  }
  const isBlocked = (cand, folded, slug) => usedFoldedPaths.has(folded)
    || (usedSlugs ? usedSlugs.has(slug) : false)
    || parseGoogleCataloguePagePath(cand) !== null
    || Boolean(reservedPrevPaths && reservedPrevPaths.has(folded) && reservedPrevPaths.get(folded)?.fileId !== fileId)
    || Boolean(reservedPrevSlugs && reservedPrevSlugs.has(slug) && reservedPrevSlugs.get(slug)?.fileId !== fileId);
  // Reserve generated `_google-catalogue(-part-N)?.md` paths for cold catalogue pages AND reserve
  // previously staged paths/slugs owned by other files so a newly processed file on a partial/capped run
  // never overwrites an unprocessed retained file's live stage path or GBrain slug.
  const boundedBase = boundStagedPath(baseCandidate, { originalPath, occupiedFolders });
  let candidate = boundedBase;
  let folded = candidate.toLowerCase();
  let slug = deriveSlug(candidate);
  if (isBlocked(candidate, folded, slug)) {
    const makeDisambiguated = (token) => {
      if (boundedBase === baseCandidate) {
        const parts = baseCandidate.split('/');
        const base = parts.pop();
        const plain = [...parts, appendFileIdDisambiguator(base, token)].join('/');
        if (!needsStagedPathBounding(plain)) {
          return plain;
        }
      }
      return boundStagedPath(baseCandidate, {
        originalPath,
        occupiedFolders,
        isCatalogue: false,
        disambiguator: token,
        forceBound: true,
      });
    };
    const initialToken = String(fileId).replace(/[^A-Za-z0-9_-]/g, '').slice(0, 8) || 'dup';
    candidate = makeDisambiguated(initialToken);
    folded = candidate.toLowerCase();
    slug = deriveSlug(candidate);
    let attempt = 0;
    while (isBlocked(candidate, folded, slug)) {
      attempt += 1;
      const retryToken = hashSha256(`${fileId}:${folded}:${attempt}`).slice(0, 8);
      candidate = makeDisambiguated(retryToken);
      folded = candidate.toLowerCase();
      slug = deriveSlug(candidate);
    }
  }
  usedFoldedPaths.add(folded);
  if (usedSlugs) usedSlugs.add(slug);
  return candidate;
}

function reserveCatalogueStagedPath(
  stagedPath,
  usedFoldedPaths,
  reservedPrevPaths = null,
  { originalPath = stagedPath, usedSlugs = null, reservedPrevSlugs = null, occupiedFolders = null } = {},
) {
  let candidate = stagedPath; // Already bounded by buildGoogleCataloguePages.
  let folded = candidate.toLowerCase();
  let slug = deriveSlug(candidate);
  const otherOwner = meta => meta && (!meta.isCatalogue || meta.originalPath !== originalPath);
  const isBlocked = (candFolded, candSlug) => usedFoldedPaths.has(candFolded)
    || (usedSlugs ? usedSlugs.has(candSlug) : false)
    || otherOwner(reservedPrevPaths?.get(candFolded))
    || otherOwner(reservedPrevSlugs?.get(candSlug));
  let attempt = 0;
  while (isBlocked(folded, slug)) {
    attempt += 1;
    candidate = boundStagedPath(stagedPath, {
      originalPath, isCatalogue: true, disambiguator: `cat${attempt}`, occupiedFolders,
    });
    folded = candidate.toLowerCase();
    slug = deriveSlug(candidate);
  }
  usedFoldedPaths.add(folded);
  if (usedSlugs) usedSlugs.add(slug);
  return candidate;
}

export class GdriveIndexer {
  #currentState = null;

  constructor({
    stageRoot,
    stateDir = null,
    nativeDriveRoot = null,
    protectedPaths = [],
    broker,
    gbrain = null,
    sourceId = GDRIVE_SOURCE_ID,
    purgeSourceIds = GDRIVE_PURGE_SOURCES,
    rootFolderId = null,
    rootName = DEFAULT_GDRIVE_ROOT_NAME,
    driveApiBase = GOOGLE_DRIVE_API_BASE,
    fetchImpl = fetch,
    statfsImpl = statfs,
    now = () => Date.now(),
    onStateChange = null,
    onGoogleNotesProvisioned = null,
    maxFileBytes = DEFAULT_MAX_FILE_BYTES,
    maxTotalBytes = DEFAULT_MAX_TOTAL_BYTES,
    maxFiles = DEFAULT_MAX_FILES,
    maxElapsedMs = DEFAULT_GDRIVE_MAX_ELAPSED_MS,
    catalogueMaxRows = DEFAULT_CATALOGUE_MAX_ROWS,
    minFreeBytes = DEFAULT_MIN_FREE_BYTES,
    minFreeRatio = DEFAULT_MIN_FREE_RATIO,
    pageSize = 1000,
    requestTimeoutMs = 30_000,
    maxRetryAttempts = DEFAULT_GDRIVE_RETRY_MAX_ATTEMPTS,
    retryBaseDelayMs = DEFAULT_GDRIVE_RETRY_BASE_DELAY_MS,
    retryMaxDelayMs = DEFAULT_GDRIVE_RETRY_MAX_DELAY_MS,
    sleepImpl = null,
    random = Math.random,
  }) {
    if (!stageRoot || typeof stageRoot !== 'string') throw Error('gdrive_stage_root_required');
    if (!broker || typeof broker.mintToken !== 'function' || typeof broker.checkRevision !== 'function') {
      throw Error('gdrive_broker_required');
    }
    this.stageRoot = resolve(stageRoot);
    this.stateDir = resolve(stateDir ?? join(dirname(this.stageRoot), `${basename(this.stageRoot)}-state`));
    this.checkpointPath = join(this.stateDir, GDRIVE_CHECKPOINT_FILE);
    this.statePath = join(this.stateDir, GDRIVE_STATE_FILE);
    this.nativeDriveRoot = nativeDriveRoot ? resolve(nativeDriveRoot) : null;
    this.protectedPaths = Array.isArray(protectedPaths) ? protectedPaths.map(p => resolve(p)) : [];
    this.broker = broker;
    this.gbrain = gbrain;
    this.sourceId = sourceId;
    this.purgeSourceIds = [...new Set([sourceId, ...(Array.isArray(purgeSourceIds) ? purgeSourceIds : GDRIVE_PURGE_SOURCES)])];
    if (RESERVED_NATIVE_SOURCE_IDS.includes(this.sourceId)
      || this.purgeSourceIds.some(id => RESERVED_NATIVE_SOURCE_IDS.includes(id))) {
      throw Error('provenance_boundary_violation');
    }
    this.rootFolderId = rootFolderId || null;
    this.rootName = sanitizeSegment(rootName, DEFAULT_GDRIVE_ROOT_NAME);
    this.driveApiBase = String(driveApiBase).replace(/\/$/, '');
    this.fetchImpl = fetchImpl;
    this.statfsImpl = statfsImpl;
    this.now = now;
    this.onStateChange = typeof onStateChange === 'function' ? onStateChange : null;
    this.onGoogleNotesProvisioned = typeof onGoogleNotesProvisioned === 'function' ? onGoogleNotesProvisioned : null;
    this.limits = {
      maxFileBytes,
      maxTotalBytes,
      maxFiles,
      maxElapsedMs,
      catalogueMaxRows,
    };
    this.diskPolicy = { minFreeBytes, minFreeRatio };
    this.pageSize = pageSize;
    this.requestTimeoutMs = requestTimeoutMs;
    this.retry = {
      maxAttempts: Number.isSafeInteger(maxRetryAttempts)
        ? Math.max(1, Math.min(5, maxRetryAttempts))
        : DEFAULT_GDRIVE_RETRY_MAX_ATTEMPTS,
      baseDelayMs: Number.isFinite(retryBaseDelayMs) && retryBaseDelayMs >= 0
        ? Math.round(retryBaseDelayMs)
        : DEFAULT_GDRIVE_RETRY_BASE_DELAY_MS,
      maxDelayMs: Number.isFinite(retryMaxDelayMs) && retryMaxDelayMs >= 0
        ? Math.round(retryMaxDelayMs)
        : DEFAULT_GDRIVE_RETRY_MAX_DELAY_MS,
      sleepImpl: typeof sleepImpl === 'function' ? sleepImpl : (ms, signal) => delay(ms, undefined, { signal }),
      random: typeof random === 'function' ? random : Math.random,
    };
  }

  #emitState(payload) {
    this.#currentState = payload;
    if (this.onStateChange) {
      try { this.onStateChange(payload); } catch { /* observer error never breaks sync */ }
    }
    return payload;
  }

  getState() {
    return this.#currentState;
  }

  async readCheckpoint() {
    return readJsonIfPresent(this.checkpointPath);
  }

  async #ensureStageDir({ create = true } = {}) {
    await assertGdriveStageIsolation(this.stageRoot, {
      stateDir: this.stateDir,
      nativeDriveRoot: this.nativeDriveRoot,
      protectedPaths: this.protectedPaths,
    });
    if (create) {
      await mkdir(dirname(this.stageRoot), { recursive: true, mode: 0o700 });
      await mkdir(this.stateDir, { recursive: true, mode: 0o700 });
    }
    let parentReal;
    try {
      parentReal = await realpath(dirname(this.stageRoot));
    } catch (error) {
      if (!create && error?.code === 'ENOENT') return null;
      throw error;
    }
    const stageTarget = join(parentReal, basename(this.stageRoot));
    return assertRealDirectoryUnder(parentReal, stageTarget, {
      create,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
  }

  async purge({ reason = 'denied', signal = undefined } = {}) {
    return this.#purgeSources(this.purgeSourceIds, reason, signal);
  }

  async #purgeSources(sourceIds, reason, signal) {
    await assertGdriveStageIsolation(this.stageRoot, {
      stateDir: this.stateDir,
      nativeDriveRoot: this.nativeDriveRoot,
      protectedPaths: this.protectedPaths,
    });
    const nowIso = new Date(this.now()).toISOString();

    // Purge GBrain Google sources FIRST. If hard removal fails, fail CLOSED: do NOT erase
    // state/reconciliation/provenance metadata and do NOT report `purged: true`!
    let purgedSources = [];
    if (this.gbrain && typeof this.gbrain.purgeGoogleSources === 'function') {
      try {
        const res = await this.gbrain.purgeGoogleSources(sourceIds, {
          stageDir: this.stageRoot,
          signal,
        });
        purgedSources = Array.isArray(res?.purgedSources) ? res.purgedSources : [...sourceIds];
      } catch (error) {
        this.#emitState({
          state: 'error',
          purged: false,
          purgeFailed: true,
          reason: error?.message || 'google_source_purge_failed',
          preservedLastGood: false,
        });
        throw error;
      }
    }

    const stageReal = await this.#ensureStageDir({ create: false });
    if (stageReal) {
      await pruneStageTree(stageReal, new Set());
    }
    await unlink(this.statePath).catch(err => {
      if (err?.code !== 'ENOENT') throw err;
    });

    const checkpoint = {
      schema: GDRIVE_CHECKPOINT_SCHEMA,
      state: 'denied',
      connectionRevision: null,
      rootFolderId: this.rootFolderId,
      pageToken: null,
      purgedAt: nowIso,
      reason,
      counts: emptyCounts(),
      updatedAt: nowIso,
    };
    await writeJsonAtomic(this.checkpointPath, checkpoint);

    return this.#emitState({
      state: 'denied',
      purged: true,
      purgedAt: nowIso,
      reason,
      purgedSources,
      preservedLastGood: false,
      counts: checkpoint.counts,
      checkpoint,
    });
  }

  async #purgeOrFailClosed(reason, { signal = undefined } = {}) {
    try {
      return await this.purge({ reason, signal });
    } catch (error) {
      return this.#emitState({
        state: 'error',
        purged: false,
        purgeFailed: true,
        reason: error?.message || 'google_source_purge_failed',
        preservedLastGood: false,
      });
    }
  }

  #driveFailure(error, signal, timeout, deadlineBounded) {
    if (signal?.aborted) throw Error('gdrive_sync_aborted');
    // The timer's original bound determines which budget expired, even when
    // the event loop wakes late. A transport error can race the abort event.
    const code = error?.cause?.code ?? error?.code;
    const timedOut = timeout.aborted && (
      error === timeout.reason || error?.cause === timeout.reason || code === 'ABORT_ERR'
      || (typeof code !== 'string' && (error?.name === 'AbortError' || error?.name === 'TimeoutError'))
    );
    if (timedOut && deadlineBounded) {
      return { ok: false, error: true, status: 0, reason: 'max_elapsed_ms', transient: false };
    }
    const transient = timedOut || TRANSIENT_DRIVE_ERRORS.has(code);
    return { ok: false, offline: true, status: 0, reason: 'drive_unreachable', transient };
  }

  async #driveFetch(pathAndQuery, accessToken, { signal, accept, timeoutMs, deadlineBounded }) {
    const timeout = AbortSignal.timeout(timeoutMs);
    const reqSignal = signal ? AbortSignal.any([signal, timeout]) : timeout;
    let response;
    try {
      response = await this.fetchImpl(`${this.driveApiBase}${pathAndQuery}`, {
        method: 'GET',
        headers: {
          authorization: `Bearer ${accessToken}`,
          accept,
        },
        redirect: 'error',
        cache: 'no-store',
        signal: reqSignal,
      });
    } catch (error) {
      return this.#driveFailure(error, signal, timeout, deadlineBounded);
    }
    return { ok: true, response, timeout, deadlineBounded };
  }

  #computeBackoffDelayMs(attempt) {
    if (this.retry.baseDelayMs <= 0 || this.retry.maxDelayMs <= 0) return 0;
    const rawRand = Number(this.retry.random());
    const boundedRand = Number.isFinite(rawRand) ? Math.min(1, Math.max(0, rawRand)) : 0;
    const raw = Math.round(this.retry.baseDelayMs * (2 ** attempt) * (1 + boundedRand * 0.25));
    return Math.min(this.retry.maxDelayMs, Math.max(0, raw));
  }

  // P1-GB8: Bounded jittered retry for strictly idempotent Google Drive GET calls
  // (startPageToken, files.list, changes.list, files.get?alt=media, files.export).
  // Retries ONLY HTTP 429, 5xx, and transient network errors up to `retry.maxAttempts`;
  // never retries mutating requests or HTTP 400/401/403/404.
  async #driveFetchWithRetry(pathAndQuery, accessToken, { signal, accept = 'application/json', deadlineMs = null } = {}) {
    let fetched = { ok: false, error: true, reason: 'max_elapsed_ms' };
    for (let attempt = 0; attempt < this.retry.maxAttempts; attempt += 1) {
      if (signal?.aborted) throw Error('gdrive_sync_aborted');
      // Recheck after sleeping. A delayed timer may wake well past the deadline.
      const remaining = deadlineMs === null ? Infinity : deadlineMs - this.now();
      if (remaining <= 0) return fetched;
      const deadlineBounded = deadlineMs !== null && remaining <= this.requestTimeoutMs;
      const timeoutMs = Math.max(1, Math.min(this.requestTimeoutMs, Math.ceil(remaining), 2_147_483_647));
      fetched = await this.#driveFetch(pathAndQuery, accessToken, {
        signal, accept, timeoutMs, deadlineBounded,
      });
      const { response } = fetched;
      if (signal?.aborted) {
        discardBody(response?.body);
        throw Error('gdrive_sync_aborted');
      }
      if (attempt + 1 >= this.retry.maxAttempts) return fetched;
      if (fetched.ok
        ? response.status !== 429 && !(response.status >= 500 && response.status <= 599)
        : !fetched.transient) return fetched;

      const waitMs = parseExplicitRetryAfterMs(response, this.now()) ?? this.#computeBackoffDelayMs(attempt);
      if (waitMs > Math.min(this.retry.maxDelayMs, 2_147_483_647)
        || (deadlineMs !== null && this.now() + waitMs >= deadlineMs)) return fetched;
      discardBody(response?.body);
      if (waitMs > 0) {
        try {
          await this.retry.sleepImpl(waitMs, signal);
        } catch (error) {
          if (signal?.aborted) throw Error('gdrive_sync_aborted');
          throw error;
        }
      }
    }
    return fetched;
  }

  async #driveBody(fetched, signal, maxBytes, json = false) {
    const { response, timeout, deadlineBounded } = fetched;
    let bounded;
    try {
      bounded = await readBoundedUtf8(response, maxBytes);
    } catch (error) {
      return this.#driveFailure(error, signal, timeout, deadlineBounded);
    }
    if (signal?.aborted) throw Error('gdrive_sync_aborted');
    if (timeout.aborted) return this.#driveFailure(timeout.reason, signal, timeout, deadlineBounded);
    if (!json) return bounded.ok ? bounded : { ...bounded, coldFallback: true };
    let data = null;
    if (bounded.ok) {
      try { data = JSON.parse(bounded.content); } catch { /* Caller handles malformed JSON. */ }
    }
    return { ok: true, data };
  }

  async #driveJson(pathAndQuery, accessToken, { signal, deadlineMs = null } = {}) {
    const fetched = await this.#driveFetchWithRetry(pathAndQuery, accessToken, { signal, accept: 'application/json', deadlineMs });
    if (!fetched.ok) return fetched;
    const { response } = fetched;
    if (response.status === 429) {
      discardBody(response.body);
      return { ok: false, quota: true, status: 429, retryAfterMs: parseRetryAfterMs(response, this.now()), reason: 'rate_limited' };
    }
    if (response.status === 401) {
      discardBody(response.body);
      return { ok: false, unauthorized: true, status: 401, reason: 'unauthorized' };
    }
    if (response.status === 403) {
      const body = await this.#driveBody(fetched, signal, 64 * 1024, true);
      if (!body.ok) return body;
      const errReason = extractDriveErrorReason(body.data);
      if (errReason && QUOTA_REASONS.has(errReason)) {
        return { ok: false, quota: true, status: 403, retryAfterMs: parseRetryAfterMs(response, this.now()), reason: errReason };
      }
      return { ok: false, forbidden: true, status: 403, reason: errReason ?? 'forbidden' };
    }
    if (response.status >= 500) {
      discardBody(response.body);
      return { ok: false, offline: true, status: response.status, reason: `drive_http_${response.status}` };
    }
    if (!response.ok) {
      discardBody(response.body);
      return { ok: false, error: true, status: response.status, reason: `drive_http_${response.status}` };
    }
    const body = await this.#driveBody(fetched, signal, 16 * 1024 * 1024, true);
    if (!body.ok) return body;
    const { data } = body;
    if (!data || typeof data !== 'object') {
      return { ok: false, error: true, status: 502, reason: 'invalid_drive_json' };
    }
    return { ok: true, data };
  }

  async #downloadOrExportFile(file, classification, accessToken, { signal, deadlineMs = null } = {}) {
    const encodedId = encodeURIComponent(file.id);
    const urlPath = classification.fetchMode === 'export'
      ? `/files/${encodedId}/export?mimeType=${encodeURIComponent(classification.exportMime)}`
      : `/files/${encodedId}?alt=media&supportsAllDrives=true`;
    const accept = classification.fetchMode === 'export' ? classification.exportMime : 'text/plain, text/markdown, */*';
    const fetched = await this.#driveFetchWithRetry(urlPath, accessToken, { signal, accept, deadlineMs });
    if (!fetched.ok) return fetched;
    const { response } = fetched;
    if (response.status === 429) {
      discardBody(response.body);
      return { ok: false, quota: true, status: 429, retryAfterMs: parseRetryAfterMs(response, this.now()), reason: 'rate_limited' };
    }
    if (response.status === 401) {
      discardBody(response.body);
      return { ok: false, unauthorized: true, status: 401, reason: 'unauthorized' };
    }
    if (response.status === 403) {
      const body = await this.#driveBody(fetched, signal, 64 * 1024, true);
      if (!body.ok) return body;
      const errReason = extractDriveErrorReason(body.data);
      if (errReason === 'exportSizeLimitExceeded') {
        return { ok: false, coldFallback: true, reason: 'oversize' };
      }
      if (errReason && QUOTA_REASONS.has(errReason)) {
        return { ok: false, quota: true, status: 403, retryAfterMs: parseRetryAfterMs(response, this.now()), reason: errReason };
      }
      if (errReason && FILE_UNREADABLE_REASONS.has(errReason)) {
        return { ok: false, coldFallback: true, reason: 'unreadable' };
      }
      return { ok: false, forbidden: true, status: 403, reason: errReason ?? 'forbidden' };
    }
    if (response.status === 404) {
      discardBody(response.body);
      return { ok: false, gone: true };
    }
    if (response.status >= 500) {
      discardBody(response.body);
      return { ok: false, offline: true, status: response.status, reason: `drive_http_${response.status}` };
    }
    if (!response.ok) {
      discardBody(response.body);
      return { ok: false, coldFallback: true, reason: `http_${response.status}` };
    }
    // Re-check actual downloaded/exported byte length via streaming bounded read (maxFileBytes cap).
    return this.#driveBody(fetched, signal, this.limits.maxFileBytes);
  }

  async #handleAuthFailure(connectionRevision, fallbackReason, { signal, preservedLastGood = true } = {}) {
    const check = await this.broker.checkRevision(connectionRevision, { signal });
    if (check.authFailed) {
      return this.#emitState({
        state: 'error',
        purged: false,
        reason: check.reason ?? 'gdrive_broker_auth_failed',
        preservedLastGood,
      });
    }
    if (check.denied) {
      return this.#purgeOrFailClosed(check.reason ?? 'disconnected', { signal });
    }
    if (check.quota) {
      return this.#emitState({
        state: 'quota',
        retryAfterMs: check.retryAfterMs ?? DEFAULT_QUOTA_BACKOFF_MS,
        reason: fallbackReason,
        preservedLastGood,
      });
    }
    if (check.offline) {
      return this.#emitState({
        state: 'offline',
        reason: fallbackReason,
        preservedLastGood,
      });
    }
    return this.#emitState({
      state: 'error',
      reason: fallbackReason,
      preservedLastGood,
    });
  }

  async #checkBeforeCommit(connectionRevision, signal, preservedOnPreMutationError) {
    const preCommitCheck = await this.broker.checkRevision(connectionRevision, { signal });
    if (!preCommitCheck.ok) {
      if (preCommitCheck.authFailed) {
        return this.#emitState({
          state: 'error',
          purged: false,
          reason: preCommitCheck.reason ?? 'gdrive_broker_auth_failed',
          preservedLastGood: preservedOnPreMutationError,
        });
      }
      if (preCommitCheck.denied) {
        return this.#purgeOrFailClosed(preCommitCheck.reason ?? 'pre_commit_revision_denied', { signal });
      }
      if (preCommitCheck.quota) {
        return this.#emitState({
          state: 'quota',
          retryAfterMs: preCommitCheck.retryAfterMs ?? DEFAULT_QUOTA_BACKOFF_MS,
          reason: preCommitCheck.reason ?? 'pre_commit_check_rate_limited',
          preservedLastGood: preservedOnPreMutationError,
        });
      }
      if (preCommitCheck.offline) {
        return this.#emitState({
          state: 'offline',
          reason: preCommitCheck.reason ?? 'pre_commit_check_unavailable',
          preservedLastGood: preservedOnPreMutationError,
        });
      }
      return this.#emitState({
        state: 'error',
        reason: preCommitCheck.reason ?? 'pre_commit_check_failed',
        preservedLastGood: preservedOnPreMutationError,
      });
    }
    return null;
  }

  async sync({ signal = undefined } = {}) {
    const startedAt = this.now();
    this.#emitState({ state: 'loading', startedAt: new Date(startedAt).toISOString() });

    // 1. Validate strict path isolation BEFORE calling the broker or touching disk.
    await assertGdriveStageIsolation(this.stageRoot, {
      stateDir: this.stateDir,
      nativeDriveRoot: this.nativeDriveRoot,
      protectedPaths: this.protectedPaths,
    });

    // 2. Obtain broker authorization BEFORE disk preflight so low disk NEVER blocks observing
    //    a disconnect/opt-out and purging stale Google data (which also frees disk space).
    const tokenRes = await this.broker.mintToken({ signal });
    if (!tokenRes.ok) {
      if (tokenRes.authFailed) {
        return this.#emitState({
          state: 'error',
          purged: false,
          reason: tokenRes.reason ?? 'gdrive_broker_auth_failed',
          preservedLastGood: true,
        });
      }
      if (tokenRes.denied) {
        return this.#purgeOrFailClosed(tokenRes.reason ?? 'not_eligible', { signal });
      }
      if (tokenRes.quota) {
        return this.#emitState({
          state: 'quota',
          retryAfterMs: tokenRes.retryAfterMs ?? DEFAULT_QUOTA_BACKOFF_MS,
          reason: tokenRes.reason ?? 'broker_rate_limited',
          preservedLastGood: true,
        });
      }
      if (tokenRes.offline) {
        return this.#emitState({
          state: 'offline',
          reason: tokenRes.reason ?? 'broker_unavailable',
          preservedLastGood: true,
        });
      }
      return this.#emitState({
        state: 'error',
        reason: tokenRes.reason ?? 'broker_error',
        preservedLastGood: true,
      });
    }

    const { accessToken, connectionRevision } = tokenRes;
    let prevCheckpoint = await readJsonIfPresent(this.checkpointPath);
    let prevState = await readJsonIfPresent(this.statePath);
    let priorScopePurged = false;

    // 2b. Purge prior revision (`gdrive` + `notes-g` + stage + state + checkpoint) BEFORE
    // disk preflight / replacement scan whenever connectionRevision changed — including an uncommitted
    // promoted revision (`prevState.stagedRevision`) whose post-import /check failed with 500!
    const priorRevisions = [
      prevCheckpoint?.connectionRevision,
      prevState?.stagedRevision,
      prevState?.connectionRevision,
    ].filter(Number.isSafeInteger);
    const revisionChanged = priorRevisions.some(rev => rev !== connectionRevision);
    const rootChanged = [prevState, prevCheckpoint].some(doc =>
      doc && (doc.rootFolderId ?? null) !== this.rootFolderId);
    if (revisionChanged || rootChanged || (prevCheckpoint?.state === 'denied' && prevState)) {
      try {
        // A partial replacement retains the old stage, and import walks it in
        // full. Clear the old scope first, even if the replacement times out.
        if (revisionChanged) await this.purge({ reason: 'connection_revision_changed', signal });
        else await this.#purgeSources([this.sourceId], 'drive_scope_changed', signal);
      } catch (error) {
        return this.#emitState({
          state: 'error',
          purged: false,
          purgeFailed: true,
          reason: error?.message || 'google_source_purge_failed',
          preservedLastGood: false,
        });
      }
      prevCheckpoint = null;
      prevState = null;
      priorScopePurged = true;
    }

    // 3. Preflight free disk space BEFORE creating/staging any new Google Drive bytes.
    await preflightGdriveDisk(this.stageRoot, {
      statfsImpl: this.statfsImpl,
      minFreeBytes: this.diskPolicy.minFreeBytes,
      minFreeRatio: this.diskPolicy.minFreeRatio,
    });

    const stageReal = await this.#ensureStageDir({ create: true });
    const stateDirReal = await realpath(this.stateDir);
    const preservedOnPreMutationError = !priorScopePurged;

    const canDelta = Boolean(
      prevCheckpoint
      && prevCheckpoint.schema === GDRIVE_CHECKPOINT_SCHEMA
      && (prevCheckpoint.state === 'ok' || prevCheckpoint.state === 'empty' || prevCheckpoint.state === 'partial')
      && prevCheckpoint.connectionRevision === connectionRevision
      && (prevCheckpoint.rootFolderId ?? null) === this.rootFolderId
      && typeof prevCheckpoint.pageToken === 'string'
      && prevCheckpoint.pageToken.length > 0
      && prevState
      && prevState.schema === GDRIVE_STATE_SCHEMA
      && prevState.connectionRevision === connectionRevision
      && (prevState.rootFolderId ?? null) === this.rootFolderId,
    );

    const canReusePriorState = Boolean(
      prevState
      && prevState.schema === GDRIVE_STATE_SCHEMA
      && prevState.connectionRevision === connectionRevision
      && (prevState.rootFolderId ?? null) === this.rootFolderId
      && prevCheckpoint?.state !== 'denied',
    );
    const prevInitialScan = !canDelta && canReusePriorState
      && prevState.initialScan && typeof prevState.initialScan === 'object'
      && typeof prevState.initialScan.pendingStartPageToken === 'string'
      && prevState.initialScan.pendingStartPageToken.length > 0
      ? prevState.initialScan
      : null;
    const resumeCompletedInitialEnum = Boolean(
      prevInitialScan && prevInitialScan.enumerationComplete === true,
    );
    const resumePartialInitialEnum = Boolean(
      prevInitialScan
      && prevInitialScan.enumerationComplete === false
      && typeof prevInitialScan.listCursor === 'string'
      && prevInitialScan.listCursor.length > 0,
    );

    const reusablePrevFiles = {};
    if (canReusePriorState && !canDelta && !resumeCompletedInitialEnum) {
      if (prevInitialScan?.priorStagedFiles && typeof prevInitialScan.priorStagedFiles === 'object') {
        for (const [fid, rec] of Object.entries(prevInitialScan.priorStagedFiles)) {
          if (rec && typeof rec === 'object' && typeof rec.stagedPath === 'string' && rec.stagedPath.length > 0) {
            reusablePrevFiles[fid] = rec;
          }
        }
      }
      if (prevState.files && typeof prevState.files === 'object') {
        for (const [fid, rec] of Object.entries(prevState.files)) {
          if (rec && typeof rec === 'object' && typeof rec.stagedPath === 'string' && rec.stagedPath.length > 0) {
            reusablePrevFiles[fid] = rec;
          }
        }
      }
    }

    const keepExistingScanMaps = canDelta || resumeCompletedInitialEnum || resumePartialInitialEnum;
    let foldersById = keepExistingScanMaps ? cloneRecordMap(prevState.folders, cloneFolderRecord) : {};
    let filesById = keepExistingScanMaps ? cloneRecordMap(prevState.files, cloneFileRecord) : {};
    const prevStagedByPath = new Map();
    if (prevState?.stagedByPath && typeof prevState.stagedByPath === 'object') {
      for (const [stagedPath, meta] of Object.entries(prevState.stagedByPath)) {
        prevStagedByPath.set(stagedPath, meta);
      }
    }

    let nextPageTokenToCommit = null;
    let pendingStartPageToken = null;
    let listCursor = null;
    let enumerationComplete = true;
    let truncatedReason = null;
    const dirtyFileIds = new Set();
    const explicitlyDeletedFileIds = new Set();
    const demotedToColdFileIds = new Set();
    let deletedCount = 0;

    const deadlineMs = startedAt + this.limits.maxElapsedMs;
    const isBudgetExceeded = () => this.now() >= deadlineMs;

    // 3. Enumerate either initial full scan (with resumable cursor/state for same connectionRevision &
    //    rootFolderId) or incremental changes.list delta.
    if (!canDelta) {
      let runFilesList = true;
      let usedSavedListCursor = false;
      let didResetSavedCursor = false;

      if (resumeCompletedInitialEnum) {
        pendingStartPageToken = prevInitialScan.pendingStartPageToken;
        nextPageTokenToCommit = pendingStartPageToken;
        enumerationComplete = true;
        listCursor = null;
        runFilesList = false;
      } else if (resumePartialInitialEnum) {
        pendingStartPageToken = prevInitialScan.pendingStartPageToken;
        nextPageTokenToCommit = pendingStartPageToken;
        listCursor = prevInitialScan.listCursor;
        usedSavedListCursor = true;
      } else {
        const startTokRes = await this.#driveJson('/changes/startPageToken?supportsAllDrives=true', accessToken, { signal, deadlineMs });
        if (!startTokRes.ok) {
          if (startTokRes.error && startTokRes.reason === 'max_elapsed_ms') {
            enumerationComplete = false;
            truncatedReason = 'max_elapsed_ms';
            nextPageTokenToCommit = null;
            pendingStartPageToken = null;
            listCursor = null;
            runFilesList = false;
          } else if (startTokRes.unauthorized || startTokRes.forbidden) {
            return this.#handleAuthFailure(connectionRevision, startTokRes.reason, { signal, preservedLastGood: preservedOnPreMutationError });
          } else {
            return this.#emitState({
              state: startTokRes.quota ? 'quota' : (startTokRes.offline ? 'offline' : 'error'),
              ...(startTokRes.quota ? { retryAfterMs: startTokRes.retryAfterMs } : {}),
              reason: startTokRes.reason,
              preservedLastGood: preservedOnPreMutationError,
            });
          }
        } else {
          const startPageToken = startTokRes.data?.startPageToken;
          if (typeof startPageToken !== 'string' || !startPageToken) {
            return this.#emitState({ state: 'error', reason: 'missing_start_page_token', preservedLastGood: preservedOnPreMutationError });
          }
          pendingStartPageToken = startPageToken;
          nextPageTokenToCommit = startPageToken;
        }
      }

      while (runFilesList) {
        if (signal?.aborted) throw Error('gdrive_sync_aborted');
        if (isBudgetExceeded()) {
          enumerationComplete = false;
          truncatedReason = 'max_elapsed_ms';
          nextPageTokenToCommit = null;
          break;
        }
        const params = new URLSearchParams({
          q: 'trashed = false',
          fields: DRIVE_LIST_FIELDS,
          pageSize: String(this.pageSize),
          supportsAllDrives: 'true',
          includeItemsFromAllDrives: 'true',
        });
        if (listCursor) params.set('pageToken', listCursor);
        const pageRes = await this.#driveJson(`/files?${params.toString()}`, accessToken, { signal, deadlineMs });
        if (!pageRes.ok) {
          if (pageRes.error && pageRes.reason === 'max_elapsed_ms') {
            enumerationComplete = false;
            truncatedReason = 'max_elapsed_ms';
            nextPageTokenToCommit = null;
            break;
          }
          // Saved /files nextPageToken expired or was rejected by Google Drive (HTTP 400):
          // reset cleanly ONCE to a fresh initial enumeration while still reusing unchanged prevState.files!
          if (pageRes.status === 400 && usedSavedListCursor && !didResetSavedCursor) {
            const freshTokRes = await this.#driveJson('/changes/startPageToken?supportsAllDrives=true', accessToken, { signal, deadlineMs });
            if (!freshTokRes.ok) {
              if (freshTokRes.error && freshTokRes.reason === 'max_elapsed_ms') {
                enumerationComplete = false;
                truncatedReason = 'max_elapsed_ms';
                nextPageTokenToCommit = null;
                pendingStartPageToken = null;
                listCursor = null;
                break;
              }
              if (freshTokRes.unauthorized || freshTokRes.forbidden) {
                return this.#handleAuthFailure(connectionRevision, freshTokRes.reason, { signal, preservedLastGood: preservedOnPreMutationError });
              }
              return this.#emitState({
                state: freshTokRes.quota ? 'quota' : (freshTokRes.offline ? 'offline' : 'error'),
                ...(freshTokRes.quota ? { retryAfterMs: freshTokRes.retryAfterMs } : {}),
                reason: freshTokRes.reason,
                preservedLastGood: preservedOnPreMutationError,
              });
            }
            const freshStartPageToken = freshTokRes.data?.startPageToken;
            if (typeof freshStartPageToken !== 'string' || !freshStartPageToken) {
              return this.#emitState({ state: 'error', reason: 'missing_start_page_token', preservedLastGood: preservedOnPreMutationError });
            }
            foldersById = {};
            filesById = {};
            dirtyFileIds.clear();
            pendingStartPageToken = freshStartPageToken;
            nextPageTokenToCommit = freshStartPageToken;
            listCursor = null;
            usedSavedListCursor = false;
            didResetSavedCursor = true;
            continue;
          }
          if (pageRes.unauthorized || pageRes.forbidden) {
            return this.#handleAuthFailure(connectionRevision, pageRes.reason, { signal, preservedLastGood: preservedOnPreMutationError });
          }
          return this.#emitState({
            state: pageRes.quota ? 'quota' : (pageRes.offline ? 'offline' : 'error'),
            ...(pageRes.quota ? { retryAfterMs: pageRes.retryAfterMs } : {}),
            reason: pageRes.reason,
            preservedLastGood: preservedOnPreMutationError,
          });
        }
        const items = Array.isArray(pageRes.data?.files) ? pageRes.data.files : [];
        for (const item of items) {
          if (!item || typeof item.id !== 'string' || item.trashed === true) continue;
          if (item.mimeType === GOOGLE_FOLDER_MIME) {
            foldersById[item.id] = {
              id: item.id,
              name: item.name ?? 'folder',
              parents: Array.isArray(item.parents) ? item.parents : [],
            };
          } else {
            const nextMeta = {
              id: item.id,
              name: item.name ?? item.id,
              mimeType: item.mimeType ?? '',
              size: item.size !== undefined && item.size !== null ? Number(item.size) : null,
              modifiedTime: item.modifiedTime ?? '',
              parents: Array.isArray(item.parents) ? item.parents : [],
              md5Checksum: item.md5Checksum ?? null,
            };
            const prev = reusablePrevFiles[item.id];
            const canCarryStaged = Boolean(
              prev
              && typeof prev.stagedPath === 'string'
              && prev.stagedPath.length > 0
              && typeof prev.contentHash === 'string'
              && prev.contentHash.length > 0
              && (Boolean(nextMeta.modifiedTime) || Boolean(nextMeta.md5Checksum))
              && isSameDriveFileMetadata(prev, nextMeta),
            );
            filesById[item.id] = {
              ...nextMeta,
              stagedPath: canCarryStaged ? prev.stagedPath : null,
              contentHash: canCarryStaged ? prev.contentHash : null,
              stagedBytes: canCarryStaged && Number.isFinite(prev.stagedBytes) ? prev.stagedBytes : 0,
              coldReason: null,
            };
            if (!canCarryStaged) {
              dirtyFileIds.add(item.id);
            }
          }
        }
        if (typeof pageRes.data?.nextPageToken === 'string' && pageRes.data.nextPageToken) {
          listCursor = pageRes.data.nextPageToken;
        } else {
          listCursor = null;
          break;
        }
      }
    } else {
      let changeCursor = prevCheckpoint.pageToken;
      while (true) {
        if (signal?.aborted) throw Error('gdrive_sync_aborted');
        if (isBudgetExceeded()) {
          enumerationComplete = false;
          truncatedReason = 'max_elapsed_ms';
          nextPageTokenToCommit = prevCheckpoint.pageToken;
          break;
        }
        const params = new URLSearchParams({
          pageToken: changeCursor,
          fields: DRIVE_CHANGES_FIELDS,
          pageSize: String(this.pageSize),
          supportsAllDrives: 'true',
          includeItemsFromAllDrives: 'true',
          includeRemoved: 'true',
        });
        const pageRes = await this.#driveJson(`/changes?${params.toString()}`, accessToken, { signal, deadlineMs });
        if (!pageRes.ok) {
          if (pageRes.error && pageRes.reason === 'max_elapsed_ms') {
            enumerationComplete = false;
            truncatedReason = 'max_elapsed_ms';
            nextPageTokenToCommit = prevCheckpoint.pageToken;
            break;
          }
          if (pageRes.unauthorized || pageRes.forbidden) {
            return this.#handleAuthFailure(connectionRevision, pageRes.reason, { signal, preservedLastGood: preservedOnPreMutationError });
          }
          return this.#emitState({
            state: pageRes.quota ? 'quota' : (pageRes.offline ? 'offline' : 'error'),
            ...(pageRes.quota ? { retryAfterMs: pageRes.retryAfterMs } : {}),
            reason: pageRes.reason,
            preservedLastGood: preservedOnPreMutationError,
          });
        }
        const changes = Array.isArray(pageRes.data?.changes) ? pageRes.data.changes : [];
        for (const change of changes) {
          const fid = change?.fileId ?? change?.file?.id;
          if (!fid || typeof fid !== 'string') continue;
          const file = change?.file;
          if (change?.removed === true || !file || file.trashed === true) {
            explicitlyDeletedFileIds.add(fid);
            if (fid in filesById) {
              delete filesById[fid];
              deletedCount += 1;
            }
            if (fid in foldersById) {
              delete foldersById[fid];
            }
            continue;
          }
          if (file.mimeType === GOOGLE_FOLDER_MIME) {
            foldersById[fid] = {
              id: fid,
              name: file.name ?? 'folder',
              parents: Array.isArray(file.parents) ? file.parents : [],
            };
          } else {
            const prev = filesById[fid];
            filesById[fid] = {
              id: fid,
              name: file.name ?? fid,
              mimeType: file.mimeType ?? '',
              size: file.size !== undefined && file.size !== null ? Number(file.size) : null,
              modifiedTime: file.modifiedTime ?? '',
              parents: Array.isArray(file.parents) ? file.parents : [],
              md5Checksum: file.md5Checksum ?? null,
              stagedPath: prev?.stagedPath ?? null,
              contentHash: prev?.contentHash ?? null,
              stagedBytes: prev?.stagedBytes ?? 0,
              coldReason: null,
            };
            dirtyFileIds.add(fid);
          }
        }
        if (typeof pageRes.data?.nextPageToken === 'string' && pageRes.data.nextPageToken) {
          changeCursor = pageRes.data.nextPageToken;
        } else {
          nextPageTokenToCommit = typeof pageRes.data?.newStartPageToken === 'string' && pageRes.data.newStartPageToken
            ? pageRes.data.newStartPageToken
            : changeCursor;
          break;
        }
      }
    }

    // No complete snapshot yet. A partly read changes feed may even contain
    // a removal followed by a restore. Replay it from the committed token
    // without applying any of its changes or importing the old stage again.
    if (!enumerationComplete) {
      const failure = await this.#checkBeforeCommit(connectionRevision, signal, preservedOnPreMutationError);
      if (failure) return failure;
      const updatedAt = new Date(this.now()).toISOString();
      const counts = { ...emptyCounts(), ...prevCheckpoint?.counts };
      if (!canDelta && pendingStartPageToken && listCursor) {
        // Store at most one record per ID across the two maps. Only staged
        // owners still absent from the new listing need a carry-forward slot.
        const priorStagedFiles = {};
        for (const [id, rec] of Object.entries(reusablePrevFiles)) {
          if (!Object.hasOwn(filesById, id) && prevStagedByPath.get(rec.stagedPath)?.fileId === id) {
            priorStagedFiles[id] = rec;
          }
        }
        counts.remaining = Math.max(counts.remaining, Object.keys(filesById).length);
        await writeJsonAtomic(this.statePath, {
          schema: GDRIVE_STATE_SCHEMA, connectionRevision, stagedRevision: connectionRevision,
          rootFolderId: this.rootFolderId, updatedAt, folders: foldersById, files: filesById,
          stagedByPath: Object.fromEntries(prevStagedByPath),
          stageReconciled: prevState?.stageReconciled === true,
          initialScan: {
            pendingStartPageToken, listCursor, enumerationComplete: false,
            ...(Object.keys(priorStagedFiles).length ? { priorStagedFiles } : {}),
          },
        });
      }
      const checkpoint = {
        schema: GDRIVE_CHECKPOINT_SCHEMA, state: 'partial', connectionRevision,
        rootFolderId: this.rootFolderId, pageToken: nextPageTokenToCommit,
        truncatedReason, counts, updatedAt,
      };
      await writeJsonAtomic(this.checkpointPath, checkpoint);
      return this.#emitState({
        state: 'partial', connectionRevision, mode: canDelta ? 'delta' : 'full',
        pageToken: nextPageTokenToCommit, truncatedReason, counts, checkpoint,
        preservedLastGood: preservedOnPreMutationError,
      });
    }

    // 4. Stage ALL candidate downloads/exports and catalogue pages into an isolated ephemeral
    //    candidate directory under stateDir so mid-run 429/500 errors NEVER mutate active stageReal!
    const candidateDir = join(stateDirReal, `.candidate-${process.pid}-${randomUUID().slice(0, 8)}`);
    const candidateReal = await assertRealDirectoryUnder(stateDirReal, candidateDir, {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });

    try {
      const resolveFolder = buildFolderPaths(foldersById, this.rootFolderId, this.rootName);
      const resolvedItems = [];
      const occupiedFolders = new Set();
      for (const file of Object.values(filesById)) {
        const loc = computeFileLogicalPath(file, resolveFolder, this.rootFolderId, this.rootName);
        if (!loc) continue;
        const bucket = loc.folder.match(/^[^/]+\/_long\/([a-f0-9]{12})(?:--cat\d+)?(?:\/|$)/i);
        if (bucket) occupiedFolders.add(bucket[1].toLowerCase());
        resolvedItems.push({ file, ...loc });
      }
      resolvedItems.sort((a, b) => {
        const cmp = compareRelativePaths(a.originalPath, b.originalPath);
        return cmp !== 0 ? cmp : (a.file.id < b.file.id ? -1 : a.file.id > b.file.id ? 1 : 0);
      });

      const counts = emptyCounts();
      counts.deleted = deletedCount;
      const coldEntries = [];
      const keepStagedPaths = new Set();
      const usedFoldedPaths = new Set();
      const usedSlugs = new Set();
      // Pre-seed reservations for all previously staged files that were NOT explicitly removed/trashed
      // so a newly processed file on a partial/capped run can never claim an unprocessed retained file's
      // live staged path or GBrain slug.
      const reservedPrevPaths = new Map();
      const reservedPrevSlugs = new Map();
      for (const [prevPath, prevMeta] of prevStagedByPath.entries()) {
        if (prevMeta?.fileId && explicitlyDeletedFileIds.has(prevMeta.fileId)) continue;
        if (prevMeta?.recovered) continue;
        reservedPrevPaths.set(prevPath.toLowerCase(), prevMeta);
        if (prevMeta?.slug) {
          reservedPrevSlugs.set(prevMeta.slug, prevMeta);
        }
      }
      const candidateWrittenPaths = new Set();
      const nextStagedByPath = {};
      const activeEntries = [];
      let partial = false;
      let idx = 0;
      while (idx < resolvedItems.length) {
        if (signal?.aborted) throw Error('gdrive_sync_aborted');

        // Assemble a bounded batch of up to GDRIVE_DOWNLOAD_CONCURRENCY dirty hot items while
        // keeping deterministic resolvedItems order, maxFiles/maxTotalBytes caps, and deadlineMs.
        const batchSteps = [];
        const dirtyDownloads = [];
        let batchHotCount = 0;
        let batchHotBytes = 0;
        let elapsedCutoffIdx = -1;
        const batchStart = idx;

        while (idx < resolvedItems.length && dirtyDownloads.length < GDRIVE_DOWNLOAD_CONCURRENCY) {
          if (signal?.aborted) throw Error('gdrive_sync_aborted');
          const item = resolvedItems[idx];
          const { file, folder, originalPath, safeName } = item;
          let classification = classifyGoogleFile(file, this.limits.maxFileBytes);
          // Replaying a large prefix of rejected exports can consume the whole
          // next slice. Reuse terminal results only within this frozen listing.
          if (resumeCompletedInitialEnum && classification.kind === 'hot'
            && file.fallbackLimit === this.limits.maxFileBytes && file.coldReason && file.coldReason !== 'cap_exceeded') {
            classification = {
              kind: 'cold', reason: file.coldReason, mimeType: file.mimeType,
              sizeBytes: file.fallbackSize,
            };
          }

          if (classification.kind === 'cold') {
            batchSteps.push({ kind: 'cold', item, classification });
            idx += 1;
            continue;
          }

          // Check time budget before downloading/exporting hot files.
          if (isBudgetExceeded()) {
            elapsedCutoffIdx = idx;
            break;
          }

          // If a batch is already queued and this item could hit maxFiles or maxTotalBytes,
          // flush the current batch first so exact counts (after gone/coldFallback/actual sizes)
          // decide this item deterministically before reserving any staged path or slug.
          // Drive does not declare the size of an export. Remember its actual
          // size after a cap hit until a change invalidates the file record.
          const expectedBytes = file.cappedBytes ?? classification.declaredSize ?? 0;
          const upperEstBytes = Math.max(expectedBytes, file.stagedBytes ?? 0);
          if (dirtyDownloads.length > 0 && (
            file.cappedBytes !== undefined
            || counts.hot + batchHotCount >= this.limits.maxFiles
            || counts.totalHotBytes + batchHotBytes + upperEstBytes > this.limits.maxTotalBytes
          )) {
            break;
          }

          const stagedRelPath = deriveHotStagedRelPath(
            originalPath,
            classification,
            file.id,
            usedFoldedPaths,
            reservedPrevPaths,
            usedSlugs,
            reservedPrevSlugs,
            occupiedFolders,
          );
          const prevMeta = prevStagedByPath.get(stagedRelPath);
          const alreadyStagedUnchanged = !dirtyFileIds.has(file.id)
            && Boolean(file.stagedPath)
            && file.stagedPath === stagedRelPath
            && Boolean(file.contentHash)
            && Boolean(prevMeta)
            && prevMeta.fileId === file.id
            && prevMeta.originalPath === originalPath
            && !prevMeta.isCatalogue
            && !prevMeta.recovered
            && await isStagedFilePresent(stageReal, stagedRelPath, file.contentHash, this.limits.maxFileBytes + 65_536);

          // Check maxFiles / maxTotalBytes caps BEFORE downloading new hot text bytes.
          const estimatedBytes = alreadyStagedUnchanged ? (file.stagedBytes ?? 0) : expectedBytes;
          if (counts.hot + batchHotCount >= this.limits.maxFiles
            || counts.totalHotBytes + batchHotBytes + estimatedBytes > this.limits.maxTotalBytes) {
            const hitReason = counts.hot + batchHotCount >= this.limits.maxFiles ? 'max_files' : 'max_total_bytes';
            batchSteps.push({
              kind: 'cap_exceeded',
              item,
              classification,
              stagedRelPath,
              alreadyStagedUnchanged,
              estimatedBytes,
              hitReason,
            });
            idx += 1;
            continue;
          }

          if (alreadyStagedUnchanged) {
            batchSteps.push({ kind: 'unchanged', item, stagedRelPath });
            batchHotCount += 1;
            batchHotBytes += file.stagedBytes ?? 0;
            idx += 1;
            continue;
          }

          const downloadIndex = dirtyDownloads.length;
          dirtyDownloads.push({ item, classification, index: idx });
          batchSteps.push({ kind: 'dirty', item, classification, stagedRelPath, downloadIndex });
          batchHotCount += 1;
          batchHotBytes += estimatedBytes;
          idx += 1;
        }

        const fetchedResults = new Array(dirtyDownloads.length);
        if (dirtyDownloads.length > 0) {
          const batchAbort = new AbortController();
          const batchSignal = signal ? AbortSignal.any([signal, batchAbort.signal]) : batchAbort.signal;
          const downloads = await Promise.allSettled(dirtyDownloads.map(async (dl, dlIdx) => {
            try {
              const fetched = await this.#downloadOrExportFile(dl.item.file, dl.classification, accessToken, {
                signal: batchSignal,
                deadlineMs,
              });
              // The deadline can expire between planning and starting a GET.
              // Keep the completed prefix and retry from the first unstarted item.
              if (fetched.error && fetched.reason === 'max_elapsed_ms') {
                if (elapsedCutoffIdx < 0 || dl.index < elapsedCutoffIdx) elapsedCutoffIdx = dl.index;
                return;
              }
              fetchedResults[dlIdx] = fetched;
              if (!fetched.ok && !fetched.gone && !fetched.coldFallback) {
                batchAbort.abort();
              }
            } catch (error) {
              if (signal?.aborted) throw Error('gdrive_sync_aborted');
              if (batchAbort.signal.aborted) {
                fetchedResults[dlIdx] = { ok: false, batchAborted: true };
                return;
              }
              batchAbort.abort();
              throw error;
            }
          }));
          if (signal?.aborted) throw Error('gdrive_sync_aborted');
          const rejected = downloads.find(result => result.status === 'rejected');
          if (rejected) throw rejected.reason;

          // Surface fatal auth/quota/offline/error outcomes in deterministic resolvedItems order.
          for (const fetched of fetchedResults) {
            if (!fetched || fetched.ok || fetched.batchAborted || fetched.gone || fetched.coldFallback) continue;
            if (fetched.unauthorized || fetched.forbidden) {
              return this.#handleAuthFailure(connectionRevision, fetched.reason, { signal, preservedLastGood: preservedOnPreMutationError });
            }
            return this.#emitState({
              state: fetched.quota ? 'quota' : (fetched.offline ? 'offline' : 'error'),
              ...(fetched.quota ? { retryAfterMs: fetched.retryAfterMs } : {}),
              reason: fetched.reason,
              preservedLastGood: preservedOnPreMutationError,
            });
          }
        }

        // Replay batch outcomes in strict resolvedItems order for deterministic accounting & staging.
        if (elapsedCutoffIdx >= 0) batchSteps.length = elapsedCutoffIdx - batchStart;
        for (const step of batchSteps) {
          const { file, folder, originalPath, safeName } = step.item;
          if (step.kind === 'cold') {
            const { classification } = step;
            if (file.stagedPath) demotedToColdFileIds.add(file.id);
            file.stagedPath = null;
            file.stagedBytes = 0;
            file.coldReason = classification.reason;
            if (classification.reason === 'oversize') counts.skippedOversize += 1;
            else counts.skippedType += 1;
            counts.cold += 1;
            coldEntries.push({
              sourcePath: originalPath,
              root: this.rootName,
              folder,
              name: safeName,
              fileId: file.id,
              mimeType: classification.mimeType,
              sizeBytes: classification.sizeBytes,
              modifiedTime: file.modifiedTime,
              reason: classification.reason,
            });
            continue;
          }

          // Earlier exports may have had no declared size. Charge unchanged
          // files against the actual preceding bytes, just like new downloads.
          if (step.kind === 'cap_exceeded' || (step.kind === 'unchanged'
            && counts.totalHotBytes + (file.stagedBytes ?? 0) > this.limits.maxTotalBytes)) {
            partial = true;
            truncatedReason = truncatedReason ?? step.hitReason ?? 'max_total_bytes';
            counts.remaining += 1;
            if (step.kind === 'unchanged' || step.alreadyStagedUnchanged) {
              const slug = deriveSlug(step.stagedRelPath);
              keepStagedPaths.add(step.stagedRelPath);
              nextStagedByPath[step.stagedRelPath] = prevStagedByPath.get(step.stagedRelPath);
              activeEntries.push({
                sourcePath: originalPath,
                stagedPath: step.stagedRelPath,
                slug,
                fileId: file.id,
                isCatalogue: false,
              });
              continue;
            }
            counts.cold += 1;
            file.stagedPath = null;
            file.stagedBytes = 0;
            file.coldReason = 'cap_exceeded';
            coldEntries.push({
              sourcePath: originalPath,
              root: this.rootName,
              folder,
              name: safeName,
              fileId: file.id,
              mimeType: step.classification.mimeType,
              sizeBytes: step.estimatedBytes,
              modifiedTime: file.modifiedTime,
              reason: 'cap_exceeded',
            });
            continue;
          }

          const { stagedRelPath } = step;
          if (step.kind === 'dirty') {
            const { classification } = step;
            const fetched = fetchedResults[step.downloadIndex];
            if (!fetched.ok) {
              if (fetched.gone) {
                explicitlyDeletedFileIds.add(file.id);
                delete filesById[file.id];
                counts.deleted += 1;
                continue;
              }
              if (fetched.coldFallback) {
                if (file.stagedPath) demotedToColdFileIds.add(file.id);
                file.stagedPath = null;
                file.stagedBytes = 0;
                file.coldReason = fetched.reason;
                file.fallbackLimit = this.limits.maxFileBytes;
                file.fallbackSize = fetched.size ?? file.size ?? 0;
                if (fetched.reason === 'oversize') counts.skippedOversize += 1;
                else counts.skippedType += 1;
                counts.cold += 1;
                coldEntries.push({
                  sourcePath: originalPath,
                  root: this.rootName,
                  folder,
                  name: safeName,
                  fileId: file.id,
                  mimeType: classification.mimeType,
                  sizeBytes: fetched.size ?? file.size ?? 0,
                  modifiedTime: file.modifiedTime,
                  reason: fetched.reason,
                });
                continue;
              }
              // Should already have returned above; fail closed if ever reached.
              return this.#emitState({
                state: 'error',
                reason: fetched.reason ?? 'download_failed',
                preservedLastGood: preservedOnPreMutationError,
              });
            }

            // Re-check maxFiles / maxTotalBytes against actual downloaded/exported size!
            if (counts.hot >= this.limits.maxFiles || counts.totalHotBytes + fetched.size > this.limits.maxTotalBytes) {
              const hitReason = counts.hot >= this.limits.maxFiles ? 'max_files' : 'max_total_bytes';
              partial = true;
              truncatedReason = truncatedReason ?? hitReason;
              counts.remaining += 1;
              counts.cold += 1;
              file.stagedPath = null;
              file.stagedBytes = 0;
              file.coldReason = 'cap_exceeded';
              file.cappedBytes = fetched.size;
              coldEntries.push({
                sourcePath: originalPath,
                root: this.rootName,
                folder,
                name: safeName,
                fileId: file.id,
                mimeType: classification.mimeType,
                sizeBytes: fetched.size,
                modifiedTime: file.modifiedTime,
                reason: 'cap_exceeded',
              });
              continue;
            }

            const formatted = formatGoogleStagedDocument({
              originalPath,
              fileId: file.id,
              modifiedTime: file.modifiedTime,
              rawContent: fetched.content,
              isText: classification.fetchMode === 'export' || /\.txt$/i.test(file.name),
            });
            await writeStagedFileContained(candidateReal, stagedRelPath, formatted);
            candidateWrittenPaths.add(stagedRelPath);
            file.stagedPath = stagedRelPath;
            file.stagedBytes = fetched.size;
            file.contentHash = hashSha256(formatted);
            file.coldReason = null;
            delete file.cappedBytes;
            delete file.fallbackLimit;
            delete file.fallbackSize;
          }

          const slug = deriveSlug(stagedRelPath);
          keepStagedPaths.add(stagedRelPath);
          counts.hot += 1;
          counts.totalHotBytes += file.stagedBytes ?? 0;
          nextStagedByPath[stagedRelPath] = {
            fileId: file.id,
            originalPath,
            slug,
            isCatalogue: false,
          };
          activeEntries.push({
            sourcePath: originalPath,
            stagedPath: stagedRelPath,
            slug,
            fileId: file.id,
            isCatalogue: false,
          });
        }
        // Replay the accepted prefix (including explicit cold demotions)
        // before deferring the rest. Only the unprocessed suffix is pending.
        if (elapsedCutoffIdx >= 0) {
          partial = true;
          truncatedReason = 'max_elapsed_ms';
          counts.remaining += resolvedItems.length - elapsedCutoffIdx;
          nextPageTokenToCommit = canDelta ? prevCheckpoint.pageToken : null;
          break;
        }
      }

      // 5. Generate and write cold catalogue pages into candidateReal using the SAME unified
      //    collision reservation set (`usedFoldedPaths`) as hot documents.
      if (coldEntries.length > 0) {
        const cataloguePages = buildGoogleCataloguePages(coldEntries, {
          maxRowsPerPage: this.limits.catalogueMaxRows,
          driveBase: DEFAULT_GOOGLE_DRIVE_BASE,
          occupiedFolders,
        });
        for (const page of cataloguePages) {
          const finalStagedPath = reserveCatalogueStagedPath(
            page.stagedPath,
            usedFoldedPaths,
            reservedPrevPaths,
            { originalPath: page.source, usedSlugs, reservedPrevSlugs, occupiedFolders },
          );
          const finalSlug = deriveSlug(finalStagedPath);
          await writeStagedFileContained(candidateReal, finalStagedPath, page.catalogueContent);
          candidateWrittenPaths.add(finalStagedPath);
          keepStagedPaths.add(finalStagedPath);
          counts.cataloguePages += 1;
          nextStagedByPath[finalStagedPath] = {
            fileId: null,
            originalPath: page.source,
            slug: finalSlug,
            isCatalogue: true,
          };
          activeEntries.push({
            sourcePath: page.source,
            stagedPath: finalStagedPath,
            slug: finalSlug,
            fileId: null,
            isCatalogue: true,
          });
        }
      }

      // 6. Gate inferred upstream deletions strictly on complete enumeration & processing (`!partial`).
      //    On a partial / capped / time-budgeted sync, preserve unprocessed previously staged pages
      //    in BOTH live stage and GBrain, deleting ONLY explicitly trashed/removed/demoted files!
      // Previous versions and interrupted promotions lack the completion
      // marker. Account for orphaned pages even if stagedByPath is empty.
      if (partial || !prevState?.stageReconciled) {
        await recoverStagedPaths(stageReal, prevStagedByPath, keepStagedPaths);
      }
      const removedEntries = [];
      const removedPaths = [];
      const activeSlugs = new Set(activeEntries.map(e => e.slug));
      for (const [prevPath, prevMeta] of prevStagedByPath.entries()) {
        if (keepStagedPaths.has(prevPath)) continue;
        const isExplicitRemoval = Boolean(
          prevMeta?.fileId
          && (explicitlyDeletedFileIds.has(prevMeta.fileId) || demotedToColdFileIds.has(prevMeta.fileId)),
        );
        // No page can exist for an over-limit slug. Never feed it back to
        // import (even on a capped run) or issue a delete for that slug.
        const overflow = prevMeta?.slug?.length > MAX_GBRAIN_SLUG_LENGTH;
        const shadowed = prevMeta?.recovered && activeSlugs.has(prevMeta.slug);
        if (partial && !isExplicitRemoval && !overflow && !shadowed) {
          const stagedFrontmatterOk = await isStagedFileFrontmatterValid(
            stageReal,
            prevPath,
            this.limits.maxFileBytes + 65_536,
          );
          if (stagedFrontmatterOk) {
            keepStagedPaths.add(prevPath);
          } else {
            // Evict only the poisoned bytes. A later delta must re-fetch the
            // file even if changes.list is empty. A rename may already have
            // put a fresh projection under another path for this same ID.
            const file = prevMeta?.fileId && filesById[prevMeta.fileId];
            if (file && (!file.stagedPath || file.stagedPath === prevPath)) {
              file.stagedPath = null;
              file.contentHash = null;
              file.stagedBytes = 0;
            }
            removedPaths.push(prevPath);
          }
          // The indexed page is still owned until confirmed removed or
          // replaced. Losing its slug here would strand it if Drive deletes
          // the item between eviction and the next successful download.
          nextStagedByPath[prevPath] = prevMeta;
          if (prevMeta?.slug) {
            activeSlugs.add(prevMeta.slug);
            activeEntries.push({
              sourcePath: prevMeta.originalPath ?? prevPath,
              stagedPath: prevPath,
              slug: prevMeta.slug,
              fileId: prevMeta.fileId ?? null,
              isCatalogue: Boolean(prevMeta.isCatalogue),
            });
          }
          continue;
        }
        removedPaths.push(prevPath);
        if (!overflow && prevMeta?.slug && !activeSlugs.has(prevMeta.slug)) {
          removedEntries.push({
            stagedPath: prevPath,
            sourcePath: prevMeta.originalPath ?? prevPath,
            slug: prevMeta.slug,
          });
        }
      }

      // 7a. Pre-commit `/check` gate: confirm connectionRevision BEFORE mutating live stage or GBrain.
      //     If this fails with 429/500, active live stage & GBrain remain 100% untouched (`preservedLastGood: true`).
      const failure = await this.#checkBeforeCommit(connectionRevision, signal, preservedOnPreMutationError);
      if (failure) return failure;

      // 7b. Durably record `stagedRevision` in state BEFORE promoting into live stage + GBrain so that
      //     even if post-import `/check` fails with 500/429 (leaving checkpoint uncommitted), a
      //     subsequent sync at a different connectionRevision ALWAYS detects and purges this revision!
      await writeJsonAtomic(this.statePath, {
        schema: GDRIVE_STATE_SCHEMA,
        connectionRevision,
        stagedRevision: connectionRevision,
        rootFolderId: this.rootFolderId,
        updatedAt: new Date(this.now()).toISOString(),
        folders: prevState?.folders ?? {},
        files: prevState?.files ?? {},
        stagedByPath: Object.fromEntries(prevStagedByPath),
        ...(prevState?.initialScan ? { initialScan: prevState.initialScan } : {}),
      });

      // Promote isolated candidate files atomically into live stageReal, then prune removed paths.
      for (const relPath of candidateWrittenPaths) {
        const candidateFile = assertContainedPath(candidateReal, join(candidateReal, relPath), 'stage_path_escape_rejected');
        const readBack = await readFileContained(candidateFile, candidateReal, this.limits.maxFileBytes + 65_536);
        if (!readBack.ok) throw Error('stage_path_escape_rejected');
        await writeStagedFileContained(stageReal, relPath, readBack.content);
      }

      if (!partial) {
        await pruneStageTree(stageReal, keepStagedPaths);
      } else {
        for (const removedPath of removedPaths) {
          if (!validateRelativePath(removedPath)) continue;
          const segments = removedPath.split('/');
          const fileName = segments.pop();
          // Verify EVERY parent directory component under stageReal via assertRealDirectoryUnder
          // BEFORE lstat/unlink so a symlinked parent directory can never redirect unlink outside stage!
          let currentDirReal = stageReal;
          let missingParent = false;
          for (const segment of segments) {
            const nextDirReal = await assertRealDirectoryUnder(currentDirReal, join(currentDirReal, segment), {
              create: false,
              errorCode: 'stage_path_escape_rejected',
            });
            if (!nextDirReal) {
              missingParent = true;
              break;
            }
            currentDirReal = nextDirReal;
          }
          if (missingParent) continue;
          const target = assertContainedPath(stageReal, join(currentDirReal, fileName), 'stage_path_escape_rejected');
          try {
            const st = await lstat(target);
            if (st.isSymbolicLink()) throw Error('stage_path_escape_rejected');
            if (st.isFile()) {
              const targetReal = await realpath(target);
              assertContainedPath(stageReal, targetReal, 'stage_path_escape_rejected');
              await unlink(targetReal);
            }
          } catch (error) {
            if (error?.message === 'stage_path_escape_rejected') throw error;
            if (error?.code !== 'ENOENT') throw error;
          }
        }
      }

      // 8. Import into GBrain `gdrive` (google-class) source and remove confirmed deletions.
      let importResult = null;
      if (this.gbrain && typeof this.gbrain.importStagedGoogleSource === 'function') {
        try {
          importResult = await this.gbrain.importStagedGoogleSource({
            sourceId: this.sourceId,
            stageDir: stageReal,
            activeEntries,
            removedEntries,
            signal,
          });
        } catch (error) {
          if (signal?.aborted || error?.message === 'native_import_aborted') {
            throw Error('gdrive_sync_aborted');
          }
          return this.#emitState({
            state: 'error',
            reason: error?.message || 'gbrain_import_failed',
            preservedLastGood: false,
          });
        }
      }

      // 9. Post-import committed checkpoint gate (Astra P0 Amendment #4):
      //    Confirm connectionRevision AFTER GBrain import and BEFORE committing durable checkpoint.
      //    Live stage & GBrain have already been mutated, so NEVER report `preservedLastGood: true` here!
      const confirmRes = await this.broker.checkRevision(connectionRevision, { signal });
      if (!confirmRes.ok) {
        if (confirmRes.authFailed) {
          return this.#emitState({
            state: 'error',
            purged: false,
            reason: confirmRes.reason ?? 'gdrive_broker_auth_failed',
            preservedLastGood: false,
          });
        }
        if (confirmRes.denied) {
          return this.#purgeOrFailClosed(confirmRes.reason ?? 'post_index_revision_denied', { signal });
        }
        if (confirmRes.quota) {
          return this.#emitState({
            state: 'quota',
            retryAfterMs: confirmRes.retryAfterMs ?? DEFAULT_QUOTA_BACKOFF_MS,
            reason: confirmRes.reason ?? 'post_index_check_rate_limited',
            preservedLastGood: false,
          });
        }
        if (confirmRes.offline) {
          return this.#emitState({
            state: 'offline',
            reason: confirmRes.reason ?? 'post_index_check_unavailable',
            preservedLastGood: false,
          });
        }
        return this.#emitState({
          state: 'error',
          reason: confirmRes.reason ?? 'post_index_check_failed',
          preservedLastGood: false,
        });
      }

      // 10. Commit durable state and checkpoint atomically ONLY after post-import `/check` succeeded.
      //     (M-B5: `notes-g` is no longer auto-provisioned; GDRIVE_PURGE_SOURCES retains `notes-g`
      //     so legacy `notes-g` rows on existing founder DBs still purge cleanly on disconnect.)
      const nowIso = new Date(this.now()).toISOString();
      const finalState = partial
        ? 'partial'
        : (counts.hot === 0 && counts.cold === 0 ? 'empty' : 'ok');

      const nextInitialScan = !canDelta && nextPageTokenToCommit === null
        ? { pendingStartPageToken, listCursor: null, enumerationComplete: true }
        : null;
      const nextStateDoc = {
        schema: GDRIVE_STATE_SCHEMA,
        connectionRevision,
        stagedRevision: connectionRevision,
        rootFolderId: this.rootFolderId,
        updatedAt: nowIso,
        folders: foldersById,
        files: filesById,
        stageReconciled: true,
        stagedByPath: nextStagedByPath,
        ...(nextInitialScan ? { initialScan: nextInitialScan } : {}),
      };
      const checkpoint = {
        schema: GDRIVE_CHECKPOINT_SCHEMA,
        state: finalState,
        connectionRevision,
        rootFolderId: this.rootFolderId,
        pageToken: nextPageTokenToCommit,
        ...(truncatedReason ? { truncatedReason } : {}),
        counts,
        updatedAt: nowIso,
      };

      await writeJsonAtomic(this.statePath, nextStateDoc);
      await writeJsonAtomic(this.checkpointPath, checkpoint);

      return this.#emitState({
        state: finalState,
        connectionRevision,
        pageToken: nextPageTokenToCommit,
        mode: canDelta ? 'delta' : 'full',
        ...(truncatedReason ? { truncatedReason } : {}),
        counts,
        importResult,
        checkpoint,
      });
    } finally {
      await rm(candidateDir, { recursive: true, force: true }).catch(() => {});
    }
  }
}
