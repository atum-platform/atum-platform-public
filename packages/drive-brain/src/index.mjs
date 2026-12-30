// Thin file-selection/provenance adapter; GBrain owns parsing, indexing and MCP.
import { createHash, randomUUID } from 'node:crypto';
import { execFile, spawn } from 'node:child_process';
import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { chmod, lstat, mkdir, readdir, readFile, realpath, rename, rm, unlink, writeFile } from 'node:fs/promises';
import { BlockList, createServer as createNetServer } from 'node:net';
import { basename, dirname, join, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { readPrivateFileSync } from './_helpers.mjs';
import { compareTags, gbrainEnvironment, provision, GbrainServer, sandboxed } from '../../local-brain/src/gbrain.mjs';
import { layout } from '../../local-brain/src/paths.mjs';
import { acquireFileLock, probeFileLock, withFileLock } from './file-lock.mjs';
import { verifyBinary } from '../../local-brain/scripts/fetch-gbrain.mjs';
import { readPin, platformKey } from '../../local-brain/src/pin.mjs';
import {
  CORPUS_DIGEST_SCHEMA,
  DEFAULT_BATCH_SIZE,
  DEFAULT_CATALOGUE_MAX_ROWS,
  DEFAULT_GOOGLE_DRIVE_BASE,
  DEFAULT_LIMITS,
  DEFAULT_MAX_ELAPSED_MS,
  DEFAULT_MAX_FILE_BYTES,
  DEFAULT_MAX_FILES,
  DEFAULT_MAX_TOTAL_BYTES,
  GOOGLE_CATALOGUE_FILE,
  GOOGLE_PROVENANCE_TAG,
  MAX_BOUNDED_SLUG_LENGTH,
  MAX_GBRAIN_SLUG_LENGTH,
  MAX_STAGED_SEGMENT_BYTES,
  PROVENANCE_CLASSES,
  RESERVED_NATIVE_SOURCE_IDS,
  RECONCILIATION_MANIFEST_FILE,
  RECONCILIATION_MANIFEST_SCHEMA,
  SUPPORTED_FILE_EXT,
  assertContainedPath,
  assertRealDirectoryUnder,
  boundStagedPath,
  buildGoogleCataloguePages,
  compareRelativePaths,
  compareScanEntries,
  compareScanKeys,
  compareScanPaths,
  computeCorpusDigest,
  createFrontmatterCollisionTracker,
  deriveSlug,
  extractSourceCitationPath,
  formatProjectedDocument,
  googleFileLink,
  hasValidStagedLeadingFrontmatter,
  isInsideRoot,
  legacyHashSlug,
  linkStagedFileContained,
  needsStagedPathBounding,
  normalizeLimits,
  normalizeRoots,
  normalizeScanCursor,
  normalizeSources,
  parseGoogleCataloguePagePath,
  parseYamlFrontmatter,
  pathsOverlap,
  pruneStageTree,
  readFileContained,
  readReconciliationManifest,
  reconcileManifest,
  followsDeletion,
  hasProjectorMarker,
  isProjectorPath,
  projectorContentSafe,
  scanDriveEntries,
  slugifySegment,
  toStagedPath,
  validateGoogleDeepLink,
  validateProvenanceClass,
  validateRelativePath,
  writeReconciliationManifest,
  writeStagedFileContained,
} from './projection.mjs';
import {
  DEFAULT_GDRIVE_MAX_ELAPSED_MS,
  DEFAULT_GDRIVE_ROOT_NAME,
  DEFAULT_MIN_FREE_BYTES,
  DEFAULT_MIN_FREE_RATIO,
  GDRIVE_CHECKPOINT_FILE,
  GDRIVE_CHECKPOINT_SCHEMA,
  GDRIVE_INDEX_STATES,
  GDRIVE_PURGE_SOURCES,
  GDRIVE_SOURCE_ID,
  GDRIVE_STATE_FILE,
  GDRIVE_LOOPBACK_CHECK_PATH,
  GDRIVE_LOOPBACK_TOKEN_PATH,
  GDRIVE_STATE_SCHEMA,
  GOOGLE_DRIVE_API_BASE,
  GdriveIndexer,
  assertGdriveStageIsolation,
  classifyGoogleFile,
  createLoopbackGoogleDriveBroker,
  createShellGoogleDriveBroker,
  formatGoogleStagedDocument,
  preflightGdriveDisk,
  readBoundedUtf8,
  validateLoopbackBrokerBaseUrl,
} from './gdrive-index.mjs';
import {
  DEFAULT_REFRESH_TIMEOUT_MS,
  MATRIX_CONTROL_STATE_FILE,
  MATRIX_CONTROL_STATE_SCHEMA,
  MATRIX_SOURCE_ID,
  MatrixControlError,
  MatrixMemoryControl,
  PROTECTED_NON_MATRIX_SOURCES,
  ensureDirectoryDurable,
  overlapsCanonicalAtumDrive,
  resolveExistingRealPath,
  revokeMatrixOAuthClients,
  syncDirectoryStrict,
  writeJsonAtomicDurable,
} from './control.mjs';
import {
  DEFAULT_MATRIX_WINDOW_MAX_MESSAGES,
  MATRIX_PROVENANCE_TAG,
  MATRIX_ROOM_KINDS,
  MATRIX_STATE_FILE,
  MATRIX_STATE_SCHEMA,
  MatrixBrainIndexer,
  assertMatrixStageIsolation,
  matchesRoomSlugPrefix,
  roomDirKey,
  roomSlugPrefixes,
} from './matrix-index.mjs';
import {
  DEFAULT_CONTROL_QUERY_TIMEOUT_MS,
  PostgresMemoryControl,
  ProviderError,
  principalId,
  readControl,
  setControl,
} from './privacy.mjs';

const run = promisify(execFile);
const PG_SUBPROCESS_CONCURRENCY = 4;

async function runBounded(items, concurrency, fn) {
  if (!Array.isArray(items) || items.length === 0) return [];
  const limit = Math.max(1, Math.min(concurrency, items.length));
  if (limit === 1) {
    const out = [];
    for (let i = 0; i < items.length; i += 1) {
      out.push(await fn(items[i], i));
    }
    return out;
  }
  const results = new Array(items.length);
  let nextIndex = 0;
  let firstError = null;
  const worker = async () => {
    while (firstError === null) {
      const idx = nextIndex;
      if (idx >= items.length) return;
      nextIndex += 1;
      try {
        results[idx] = await fn(items[idx], idx);
      } catch (error) {
        if (firstError === null) firstError = error;
        return;
      }
    }
  };
  await Promise.all(Array.from({ length: limit }, () => worker()));
  if (firstError !== null) throw firstError;
  return results;
}
const hash = text => createHash('sha256').update(text).digest('hex');
const validSource = /^[a-z0-9][a-z0-9_-]{0,63}$/;
const packageRoot = join(dirname(fileURLToPath(import.meta.url)), '..');
const SOURCE_PROVENANCE_FILE = 'source-provenance.json';
const SOURCE_PROVENANCE_LOCK_FILE = 'source-provenance.lock';
const PROVISION_LOCK_FILE = 'provision.lock';
const GDRIVE_LOCK_FILE = 'gdrive.lock';
const MATRIX_LOCK_FILE = 'matrix.lock';
const SOURCE_PROVENANCE_SCHEMA = 'atum.drive-brain.provenance/1';

export const NATIVE_NOTES_SOURCE = 'notes';
export const GOOGLE_NOTES_SOURCE = 'notes-g';

export async function findFreeLoopbackPort() {
  return new Promise((resolvePort, rejectPort) => {
    const srv = createNetServer();
    srv.once('error', rejectPort);
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address();
      const port = typeof addr === 'object' && addr ? addr.port : 0;
      srv.close(() => resolvePort(port));
    });
  });
}

// Strict page-absence vs database/infrastructure error classification:
// generic DB errors like `relation "pages" does not exist` or `column "..." does not exist`
// MUST NEVER be treated as page absence.
const NON_PAGE_ERROR_RE = /\b(?:relation|table|column|role|database|schema|function|operator|type|index|extension|source|tool|method|command|procedure|constraint|trigger|view)\b[^.\r\n]*\b(?:does not exist|not found|unknown)\b|\b(?:ECONNREFUSED|ETIMEDOUT|ENOTFOUND|ENOENT|SQLSTATE|PG::|invalid input syntax|permission denied|authentication failed|connection\s+(?:refused|reset|terminated|closed))\b/i;
const PAGE_NOT_FOUND_RE = /\bpage_not_found\b|\bpage\b(?:\s+(?:["'`][^"'`\r\n]+["'`]|[^\s"'`\r\n]+))?\s+(?:was\s+)?(?:not\s+found|does\s+not\s+exist)\b|\bno\s+such\s+page\b|\bcannot\s+find\s+page\b/i;

export const PIN_PATH = join(packageRoot, 'pin.json');
export const DEFAULT_SOURCE = 'drive-brain';
export const DEFAULT_POSTGRES_SOURCE = DEFAULT_SOURCE;
export const NATIVE_NOTES_SOURCE_ID = NATIVE_NOTES_SOURCE;
export const GOOGLE_NOTES_SOURCE_ID = GOOGLE_NOTES_SOURCE;
export {
  GDRIVE_LOCK_FILE,
  MATRIX_LOCK_FILE,
  SOURCE_PROVENANCE_FILE,
  SOURCE_PROVENANCE_SCHEMA,
  acquireFileLock,
  probeFileLock,
  withFileLock,
};

export {
  DEFAULT_BATCH_SIZE,
  DEFAULT_CATALOGUE_MAX_ROWS,
  DEFAULT_GOOGLE_DRIVE_BASE,
  DEFAULT_LIMITS,
  DEFAULT_MAX_ELAPSED_MS,
  DEFAULT_MAX_FILE_BYTES,
  DEFAULT_MAX_FILES,
  DEFAULT_MAX_TOTAL_BYTES,
  GOOGLE_CATALOGUE_FILE,
  GOOGLE_PROVENANCE_TAG,
  MAX_BOUNDED_SLUG_LENGTH,
  MAX_GBRAIN_SLUG_LENGTH,
  MAX_STAGED_SEGMENT_BYTES,
  PROVENANCE_CLASSES,
  RESERVED_NATIVE_SOURCE_IDS,
  RECONCILIATION_MANIFEST_FILE,
  RECONCILIATION_MANIFEST_SCHEMA,
  assertContainedPath,
  assertRealDirectoryUnder,
  boundStagedPath,
  buildGoogleCataloguePages,
  compareScanEntries,
  compareScanKeys,
  compareScanPaths,
  deriveSlug,
  extractSourceCitationPath,
  formatProjectedDocument,
  googleFileLink,
  hasValidStagedLeadingFrontmatter,
  legacyHashSlug,
  needsStagedPathBounding,
  normalizeScanCursor,
  normalizeSources,
  parseGoogleCataloguePagePath,
  parseYamlFrontmatter,
  pathsOverlap,
  readReconciliationManifest,
  scanDriveEntries,
  slugifySegment,
  toStagedPath,
  validateGoogleDeepLink,
  validateProvenanceClass,
  validateRelativePath,
  writeStagedFileContained,
  DEFAULT_GDRIVE_MAX_ELAPSED_MS,
  DEFAULT_GDRIVE_ROOT_NAME,
  DEFAULT_MIN_FREE_BYTES,
  DEFAULT_MIN_FREE_RATIO,
  GDRIVE_CHECKPOINT_FILE,
  GDRIVE_CHECKPOINT_SCHEMA,
  GDRIVE_INDEX_STATES,
  GDRIVE_PURGE_SOURCES,
  GDRIVE_SOURCE_ID,
  GDRIVE_STATE_FILE,
  GDRIVE_LOOPBACK_CHECK_PATH,
  GDRIVE_LOOPBACK_TOKEN_PATH,
  GDRIVE_STATE_SCHEMA,
  GOOGLE_DRIVE_API_BASE,
  GdriveIndexer,
  assertGdriveStageIsolation,
  classifyGoogleFile,
  createLoopbackGoogleDriveBroker,
  createShellGoogleDriveBroker,
  formatGoogleStagedDocument,
  preflightGdriveDisk,
  readBoundedUtf8,
  validateLoopbackBrokerBaseUrl,
  DEFAULT_CONTROL_QUERY_TIMEOUT_MS,
  DEFAULT_REFRESH_TIMEOUT_MS,
  MATRIX_CONTROL_STATE_FILE,
  MATRIX_CONTROL_STATE_SCHEMA,
  MATRIX_SOURCE_ID,
  MatrixControlError,
  MatrixMemoryControl,
  PROTECTED_NON_MATRIX_SOURCES,
  ensureDirectoryDurable,
  revokeMatrixOAuthClients,
  syncDirectoryStrict,
  writeJsonAtomicDurable,
  DEFAULT_MATRIX_WINDOW_MAX_MESSAGES,
  MATRIX_PROVENANCE_TAG,
  MATRIX_ROOM_KINDS,
  MATRIX_STATE_FILE,
  MATRIX_STATE_SCHEMA,
  MatrixBrainIndexer,
  assertMatrixStageIsolation,
  matchesRoomSlugPrefix,
  roomDirKey,
  roomSlugPrefixes,
  PostgresMemoryControl,
  ProviderError,
  principalId,
  readControl,
  setControl,
};

export async function readDriveBrainPin(path = PIN_PATH) {
  return readPin(path);
}

function parseDatabaseUrl(databaseUrl, { allowSocket = true } = {}) {
  if (typeof databaseUrl !== 'string' || !/^postgres(?:ql)?:\/\//i.test(databaseUrl)
    || /[\s\x00-\x1f]|%(?![\da-f]{2})/i.test(databaseUrl)) {
    throw Error('invalid_database_url');
  }
  let parsed;
  try {
    parsed = new URL(databaseUrl);
  } catch {
    throw Error('invalid_database_url');
  }
  if (!parsed.pathname || parsed.pathname === '/') {
    throw Error('invalid_database_url');
  }
  if (!parsed.hostname) {
    const hosts = parsed.searchParams.getAll('host');
    if (!allowSocket || hosts.length !== 1 || !hosts[0].startsWith('/') || /[,\x00-\x1f]/.test(hosts[0])
      || [...parsed.searchParams.keys()].some(k => /^(hostaddr|port|host)$/i.test(k) && k !== 'host')) {
      throw Error('invalid_database_url');
    }
  }
  // GBrain's vendored postgres.js looks up TLS keys case-sensitively.
  // Reject ambiguous duplicates instead of changing which value wins.
  for (const [key, value] of [...parsed.searchParams]) {
    const lower = key.toLowerCase();
    if (!isPgTlsKey(key) || lower === key) continue;
    if (parsed.searchParams.has(lower)) throw Error('invalid_database_url');
    parsed.searchParams.delete(key);
    parsed.searchParams.set(lower, value);
  }
  return parsed;
}

export function validateDatabaseUrl(databaseUrl, options) {
  parseDatabaseUrl(databaseUrl, options);
  return databaseUrl;
}

// Node checks mapped IPv6 against IPv4 subnets even after URL canonicalizes
// [::ffff:127.0.0.1] to [::ffff:7f00:1].
const loopback = new BlockList();
loopback.addSubnet('127.0.0.0', 8);
loopback.addAddress('::1', 'ipv6');

function isLoopbackPgHostname(hostname) {
  if (hostname.startsWith('[')) return loopback.check(hostname.slice(1, -1), 'ipv6');
  return hostname.toLowerCase() === 'localhost' || loopback.check(hostname);
}

function isPgTlsKey(key) {
  return /^(ssl|channel_binding$)/i.test(key);
}

/**
 * Resolve child-process Postgres TLS env overrides for GBrain (v0.60.843.0+, #11042).
 * Upstream enforces TLS 1.3 minimum on remote hosts while exempting loopback hosts;
 * explicitly pinning PGSSLMODE=disable for loopback URLs that omit sslmode/ssl/sslrootcert
 * keeps non-TLS localhost PG17 deterministic without ever weakening remote TLS or
 * overriding explicit URL TLS directives.
 */
function postgresTlsEnv(parsed) {
  if (parsed.hostname && !isLoopbackPgHostname(parsed.hostname)) return {};
  for (const key of parsed.searchParams.keys()) {
    if (isPgTlsKey(key)) return {};
    if (parsed.hostname && /^(host|hostaddr)$/i.test(key)) return {};
  }
  return { PGSSLMODE: 'disable' };
}

export function postgresTlsEnvForDatabaseUrl(databaseUrl) {
  return databaseUrl == null ? {} : postgresTlsEnv(parseDatabaseUrl(databaseUrl));
}

function postgresEnvironment(databaseUrl) {
  const parsed = parseDatabaseUrl(databaseUrl);
  const env = postgresTlsEnv(parsed);
  // postgres.js reads socket directories from PGHOST and treats unknown
  // query keys as server settings.
  if (!parsed.hostname) {
    env.PGHOST = parsed.searchParams.get('host');
    parsed.searchParams.delete('host');
  }
  return { ...env, GBRAIN_DATABASE_URL: parsed.href };
}

export function computeDatastoreId({ mode, databaseUrl = null, datastorePath = null }) {
  if (mode === 'postgres') {
    const parsed = parseDatabaseUrl(databaseUrl);
    if (!parsed.hostname) return hash(JSON.stringify(['postgres-socket', parsed.searchParams.get('host'), parsed.pathname]));
    const host = parsed.hostname.toLowerCase();
    const port = parsed.port || '5432';
    return hash(`postgres:${host}:${port}${parsed.pathname}`);
  }
  if (mode === 'pglite' && typeof datastorePath === 'string' && datastorePath) {
    return hash(`pglite:${resolve(datastorePath)}`);
  }
  throw Error('invalid_datastore_identity');
}

export function validateSource(source) {
  if (typeof source !== 'string' || !validSource.test(source)) {
    throw Error('invalid_brain_source');
  }
  return source;
}

export function driveLink(base, path) {
  const url = new URL(base);
  if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) throw Error('private_https_drive_base_required');
  return url.href.replace(/\/$/, '') + '/' + path.split('/').map(encodeURIComponent).join('/');
}

function parseJsonOutput(stdout) {
  const text = String(stdout ?? '').trim();
  if (!text) throw Error('native_json_output_missing');
  try {
    return JSON.parse(text);
  } catch {
    const match = text.match(/[\[{][\s\S]*[\]}]/);
    if (!match) throw Error('native_json_output_invalid');
    return JSON.parse(match[0]);
  }
}

function readPrivateDatabaseUrlFile(filePath) {
  return readPrivateFileSync(filePath, 'database_url_file_unsafe');
}

export async function loadServiceConfig(configPath) {
  const raw = JSON.parse(await readFile(configPath, 'utf8'));
  // Never allow a JSON config file to override the pinned binary manifest or embed a DSN.
  const { pinPath: _ignoredPinPath, ...config } = raw;
  if (config.databaseUrl !== undefined) {
    throw Error('database_url_file_or_env_required');
  }
  if (config.databaseUrlFile !== undefined) {
    if (typeof config.databaseUrlFile !== 'string' || !config.databaseUrlFile) {
      throw Error('invalid_database_url');
    }
    config.databaseUrl = readPrivateDatabaseUrlFile(config.databaseUrlFile);
  } else if (config.mode !== 'pglite' && process.env.GBRAIN_DATABASE_URL) {
    config.databaseUrl = process.env.GBRAIN_DATABASE_URL.trim();
  }
  if (config.sources !== undefined) {
    normalizeSources({
      sources: config.sources,
      driveBase: config.driveBase,
      exclude: config.exclude ?? [],
      defaultSource: DEFAULT_SOURCE,
    });
  }
  return config;
}

function resolveExistingRealPathSync(targetPath) {
  const resolved = resolve(targetPath);
  let probe = resolved;
  const suffix = [];
  while (true) {
    try {
      const real = realpathSync(probe);
      return suffix.length > 0 ? join(real, ...suffix.reverse()) : real;
    } catch {
      const parent = dirname(probe);
      if (parent === probe) return resolved;
      suffix.push(relative(parent, probe));
      probe = parent;
    }
  }
}

function normalizeOptionalDriveRoot(driveRoot) {
  if (driveRoot === undefined || driveRoot === null) return null;
  if (typeof driveRoot !== 'string' || !driveRoot || /[\x00-\x1f\x7f]/.test(driveRoot)) {
    throw Error('invalid_brain_roots');
  }
  return resolve(driveRoot);
}

function tryReadJsonFileSync(filePath) {
  try {
    return JSON.parse(readFileSync(filePath, 'utf8'));
  } catch {
    return null;
  }
}

async function tryReadJsonFile(filePath) {
  try {
    return JSON.parse(await readFile(filePath, 'utf8'));
  } catch {
    return null;
  }
}

function extractPersistedBindings(serviceRoot, sources, readJsonFn) {
  const bindings = new Map();
  const nativeDriveRoots = new Set();

  const recordBinding = (id, rawClass) => {
    if (typeof id !== 'string' || !id) return;
    const cls = rawClass === 'google' ? 'google' : (rawClass === 'native' || rawClass === undefined ? 'native' : null);
    if (!cls) return;
    const existing = bindings.get(id);
    if (existing && existing !== cls) {
      throw Error('provenance_boundary_violation');
    }
    bindings.set(id, cls);
  };

  const registry = readJsonFn(join(serviceRoot, SOURCE_PROVENANCE_FILE));
  if (registry && typeof registry === 'object') {
    if (registry.sources && typeof registry.sources === 'object') {
      for (const [id, meta] of Object.entries(registry.sources)) {
        if (meta && typeof meta === 'object' && (meta.provenanceClass === 'native' || meta.provenanceClass === 'google')) {
          recordBinding(id, meta.provenanceClass);
        }
      }
    }
    if (Array.isArray(registry.nativeDriveRoots)) {
      for (const p of registry.nativeDriveRoots) {
        if (typeof p === 'string' && p && !/[\x00-\x1f\x7f]/.test(p)) {
          nativeDriveRoots.add(resolve(p));
        }
      }
    }
  }

  for (const legacyFile of ['index-status.json', RECONCILIATION_MANIFEST_FILE]) {
    const doc = readJsonFn(join(serviceRoot, legacyFile));
    if (doc && typeof doc === 'object' && typeof doc.source === 'string' && doc.source) {
      recordBinding(doc.source, doc.provenanceClass);
    }
  }

  for (const src of sources) {
    const srcDir = join(serviceRoot, 'sources', src.id);
    for (const file of ['index-status.json', RECONCILIATION_MANIFEST_FILE]) {
      const doc = readJsonFn(join(srcDir, file));
      if (doc && typeof doc === 'object' && (doc.provenanceClass === 'native' || doc.provenanceClass === 'google')) {
        const id = typeof doc.source === 'string' && doc.source ? doc.source : src.id;
        recordBinding(id, doc.provenanceClass);
      }
    }
  }

  return { registry, bindings, nativeDriveRoots: [...nativeDriveRoots] };
}

async function readPersistedProvenanceState(serviceRoot, sources) {
  const cache = new Map();
  const paths = [
    join(serviceRoot, SOURCE_PROVENANCE_FILE),
    join(serviceRoot, 'index-status.json'),
    join(serviceRoot, RECONCILIATION_MANIFEST_FILE),
  ];
  for (const src of sources) {
    paths.push(
      join(serviceRoot, 'sources', src.id, 'index-status.json'),
      join(serviceRoot, 'sources', src.id, RECONCILIATION_MANIFEST_FILE),
    );
  }
  await Promise.all(paths.map(async (p) => {
    cache.set(p, await tryReadJsonFile(p));
  }));
  return extractPersistedBindings(serviceRoot, sources, p => cache.get(p) ?? null);
}

function readPersistedProvenanceStateSync(serviceRoot, sources) {
  return extractPersistedBindings(serviceRoot, sources, tryReadJsonFileSync);
}

function assertNoProvenanceClassConflict(sources, bindings) {
  for (const src of sources) {
    const boundClass = bindings.get(src.id);
    if (boundClass && boundClass !== src.provenanceClass) {
      throw Error('provenance_boundary_violation');
    }
  }
}

function validateProvenanceLayout({
  serviceRoot,
  gbrainHome,
  sources,
  driveRoot = null,
  extraNativeProtected = [],
  persistedNativeDriveRoots = [],
  stageDirForSource,
  resolveRealPath,
}) {
  const serviceRootReal = resolveRealPath(serviceRoot);
  const gbrainHomeReal = resolveRealPath(gbrainHome);
  const reservedEngineDirs = [
    gbrainHome,
    gbrainHomeReal,
    join(serviceRoot, 'import'),
    join(serviceRootReal, 'import'),
    join(serviceRoot, 'sources'),
    join(serviceRootReal, 'sources'),
  ];

  const nativeProtected = [];
  const googleRegions = [];
  const stageEntries = [];

  // Always protect explicit driveRoot, any configured legacy native paths, and persisted native Drive roots,
  // even when the active config contains ONLY Google sources.
  const fixedNativeRoots = [
    ...(driveRoot ? [driveRoot] : []),
    ...extraNativeProtected,
    ...persistedNativeDriveRoots,
  ];
  for (const rawProtected of fixedNativeRoots) {
    const protLex = resolve(rawProtected);
    const protReal = resolveRealPath(protLex);
    nativeProtected.push(protLex, protReal);
  }

  for (const src of sources) {
    const stageDir = stageDirForSource(src);
    const stageDirReal = resolveRealPath(stageDir);
    stageEntries.push({ id: src.id, provenanceClass: src.provenanceClass, lexical: stageDir, real: stageDirReal });

    if (src.provenanceClass === 'native') {
      nativeProtected.push(stageDir, stageDirReal);
      for (const rootEntry of src.roots) {
        const rootLex = resolve(rootEntry.path);
        const rootReal = resolveRealPath(rootLex);
        for (const [svc, rt] of [[serviceRoot, rootLex], [serviceRootReal, rootReal]]) {
          const driveParent = dirname(rt);
          if (
            svc === driveParent
            || svc.startsWith(driveParent + sep)
            || svc === rt
            || svc.startsWith(rt + sep)
            || rt.startsWith(svc + sep)
          ) {
            throw Error('index_must_be_outside_drive');
          }
        }
        nativeProtected.push(rootLex, rootReal, dirname(rootLex), dirname(rootReal));
      }
    } else {
      googleRegions.push(stageDir, stageDirReal);
      for (const rootEntry of src.roots) {
        const rootLex = resolve(rootEntry.path);
        const rootReal = resolveRealPath(rootLex);
        // Google input roots may live in a dedicated sibling dir or a private child like <serviceRoot>/gdrive,
        // NEVER equal to or a parent of serviceRoot, and NEVER overlapping engine internals (gbrain/, import/, sources/).
        for (const [svc, rt] of [[serviceRoot, rootLex], [serviceRootReal, rootReal]]) {
          if (rt === svc || svc.startsWith(rt + sep)) {
            throw Error('provenance_boundary_violation');
          }
        }
        for (const internalDir of reservedEngineDirs) {
          if (pathsOverlap(rootLex, internalDir) || pathsOverlap(rootReal, internalDir)) {
            throw Error('provenance_boundary_violation');
          }
        }
        googleRegions.push(rootLex, rootReal);
      }
    }
  }

  // Enforce strict provenance disjointness: zero overlap between ANY google root/stage and
  // EITHER the canonical owner Drive mount (/srv/atum/<owner>/drive) OR ANY protected native Drive root/stage.
  for (const gPath of googleRegions) {
    if (overlapsCanonicalAtumDrive(gPath)) {
      throw Error('provenance_boundary_violation');
    }
    for (const nPath of nativeProtected) {
      if (pathsOverlap(gPath, nPath)) {
        throw Error('provenance_boundary_violation');
      }
    }
  }

  // Enforce disjoint private stages across ALL sources.
  for (let i = 0; i < stageEntries.length; i += 1) {
    for (let j = i + 1; j < stageEntries.length; j += 1) {
      const a = stageEntries[i];
      const b = stageEntries[j];
      if (
        pathsOverlap(a.lexical, b.lexical)
        || pathsOverlap(a.real, b.real)
        || pathsOverlap(a.lexical, b.real)
        || pathsOverlap(a.real, b.lexical)
      ) {
        throw Error('provenance_boundary_violation');
      }
    }
  }
}

function isPageNotFoundText(text) {
  const normalized = String(text ?? '').trim();
  if (!normalized) return false;
  if (NON_PAGE_ERROR_RE.test(normalized)) return false;
  return PAGE_NOT_FOUND_RE.test(normalized);
}

function isPageNotFoundError(error) {
  const code = typeof error?.code === 'string' ? error.code : '';
  if (code && /^page_not_found$/i.test(code)) return true;
  const text = [code, error?.message, error?.stderr, error?.stdout]
    .filter(Boolean)
    .map(String)
    .join(' ');
  return isPageNotFoundText(text);
}

function classifyDeletePageResponse(result, expectedSlug) {
  if (!result || typeof result !== 'object' || Array.isArray(result)) {
    return { status: 'ambiguous' };
  }
  if (result.isError === true || result.error) {
    const errText = [
      typeof result.error === 'string' ? result.error : JSON.stringify(result.error ?? ''),
      typeof result.message === 'string' ? result.message : '',
      Array.isArray(result.content) ? result.content.map(c => c?.text ?? '').join(' ') : '',
    ].filter(Boolean).join(' ');
    if (isPageNotFoundText(errText)) {
      return { status: 'not_found' };
    }
    return { status: 'error' };
  }
  if (result.notFound === true || result.not_found === true || result.status === 'not_found') {
    return { status: 'not_found' };
  }
  const confirmedDeleted = result.deleted === true
    || result.purged === true
    || result.status === 'deleted'
    || result.status === 'soft_deleted'
    || result.status === 'purged'
    || (typeof result.deleted_slug === 'string' && result.deleted_slug === expectedSlug)
    || (typeof result.deletedCount === 'number' && result.deletedCount > 0)
    || (typeof result.deleted_count === 'number' && result.deleted_count > 0);
  if (!confirmedDeleted) {
    return { status: 'ambiguous' };
  }
  const returnedSlug = result.slug ?? result.deleted_slug ?? null;
  if (typeof returnedSlug === 'string' && returnedSlug.length > 0 && returnedSlug !== expectedSlug) {
    return { status: 'ambiguous' };
  }
  return { status: 'deleted' };
}

// Strict receipt verification for pinned GBrain c7a94f6e `delete_page` with `purge: true`.
// Rejects soft-delete-only receipts, `purge_held` receipts, errors, and mismatched slugs.
function classifyPurgePageResponse(result, expectedSlug) {
  if (!result || typeof result !== 'object' || Array.isArray(result)) {
    return { status: 'ambiguous' };
  }
  if (result.isError === true || result.error) {
    const errText = [
      typeof result.error === 'string' ? result.error : JSON.stringify(result.error ?? ''),
      typeof result.message === 'string' ? result.message : '',
      Array.isArray(result.content) ? result.content.map(c => c?.text ?? '').join(' ') : '',
    ].filter(Boolean).join(' ');
    if (isPageNotFoundText(errText)) {
      return { status: 'not_found' };
    }
    return { status: 'error' };
  }
  if (result.notFound === true || result.not_found === true || result.status === 'not_found') {
    return { status: 'not_found' };
  }
  if (result.purge_held === true || result.status === 'purge_held') {
    return { status: 'purge_held' };
  }
  const confirmedPurged = result.status === 'purged' || result.purged === true;
  if (!confirmedPurged) {
    return { status: 'ambiguous' };
  }
  const returnedSlug = result.slug ?? result.deleted_slug ?? null;
  if (typeof returnedSlug === 'string' && returnedSlug.length > 0 && returnedSlug !== expectedSlug) {
    return { status: 'ambiguous' };
  }
  return { status: 'purged' };
}

// GBrain 0.60.843.0 can print bracketed progress/warnings before its final JSON
// line on both exit 0 and 1. Never propagate JSON.parse errors containing stdout.
function parseMatrixImportOutput(stdout) {
  const text = String(stdout ?? '').trim();
  try {
    return JSON.parse(text);
  } catch {
    try {
      return JSON.parse(text.slice(text.lastIndexOf('\n') + 1));
    } catch {
      return null;
    }
  }
}

function classifyNativeImportPurgedFailures(result, matrixEntries) {
  if (!matrixEntries || result?.source_id !== MATRIX_SOURCE_ID || result.status !== 'partial'
    || !Array.isArray(result.failures) || !result.failures.length
    || result.errors !== result.failures.length) return null;
  const activePaths = new Set(matrixEntries.map(entry => entry.stagedPath));
  const purgedPaths = new Set();
  for (const item of result.failures) {
    if (typeof item?.error !== 'string' || !/^purged_content(?:\s*:|$)/.test(item.error)
      || !validateRelativePath(item.path) || !activePaths.has(item.path)) return null;
    purgedPaths.add(item.path);
  }
  return Object.freeze([...purgedPaths].sort());
}

function buildNativeImportError(result, matrixEntries) {
  const paths = classifyNativeImportPurgedFailures(result, matrixEntries);
  const err = Error(paths ? 'native_import_purged_content' : 'native_import_incomplete');
  err.code = err.message;
  if (paths) err.purgedContentPaths = paths;
  return err;
}

// Read supported Markdown/text documents with real nested relative paths, preserved
// YAML frontmatter (with reserved id/slug stripped), collision-safe .txt -> .md
// projection, and skip-and-count oversize files.
// Accepts either a legacy single `brain` directory string or a multi-root array.
export async function documents(brainOrRoots, driveBase, options = {}) {
  const roots = Array.isArray(brainOrRoots)
    ? normalizeRoots({ roots: brainOrRoots })
    : normalizeRoots({ brain: brainOrRoots });
  const limits = normalizeLimits(options);
  const scan = await scanDriveEntries(roots, driveBase, {
    driveLinkFn: driveLink,
    limits,
    exclude: options.exclude ?? [],
    signal: options.signal,
  });
  const fmTracker = createFrontmatterCollisionTracker(scan.warnings);
  const rows = [];

  for (const entry of scan.entries) {
    let readResult;
    try {
      readResult = await readFileContained(entry.absPath, entry.rootRealPath, limits.maxFileBytes);
    } catch (error) {
      if (error?.message === 'path_escape_rejected') {
        scan.metrics.skippedContainment += 1;
        scan.warnings.push({ kind: 'containment_rejected', path: entry.source });
        continue;
      }
      if (error?.code === 'ELOOP') {
        scan.metrics.skippedSymlink += 1;
        continue;
      }
      scan.metrics.skippedUnreadable += 1;
      scan.complete = false;
      if (!scan.truncatedReason) scan.truncatedReason = 'unreadable_entry';
      continue;
    }
    if (!readResult.ok) {
      if (readResult.reason === 'oversize') {
        scan.metrics.skippedOversize += 1;
        scan.skipped.push({ path: entry.source, reason: 'oversize', size: readResult.size, limit: limits.maxFileBytes });
      } else {
        scan.metrics.skippedUnsupported += 1;
        scan.skipped.push({ path: entry.source, reason: readResult.reason, size: readResult.size });
      }
      continue;
    }
    const projected = formatProjectedDocument({
      source: entry.source,
      link: entry.link,
      status: entry.status,
      rawContent: readResult.content,
      isText: entry.isText,
    });
    fmTracker.check(entry.source, projected.frontmatter);
    rows.push({
      path: entry.source,
      file: entry.stagedPath,
      slug: entry.slug,
      legacySlug: entry.legacySlug,
      root: entry.root,
      driveLink: entry.link,
      status: entry.status,
      content: projected.content,
    });
  }

  scan.metrics.collisions += fmTracker.count;
  if (options.report && typeof options.report === 'object') {
    Object.assign(options.report, {
      digest: scan.digest,
      complete: scan.complete,
      truncatedReason: scan.truncatedReason,
      metrics: scan.metrics,
      skipped: scan.skipped,
      warnings: scan.warnings,
    });
  }
  return rows;
}

export class DriveBrain {
  #postgresEnv;
  #indexingSources = new Set();
  #statCaches = new Map();
  #provenanceWriteChain = Promise.resolve();
  #lockRole = null;
  #secondaryLock = null;

  constructor({
    root,
    brain = null,
    roots = null,
    sources = null,
    driveRoot = null,
    driveBase = undefined,
    binary,
    databaseUrl = null,
    source = undefined,
    deleteMissing = false,
    cadenceMs = undefined,
    catalogueMaxRows = undefined,
    pinPath = PIN_PATH,
    exclude = [],
    maxFileBytes = undefined,
    maxFiles = undefined,
    maxTotalBytes = undefined,
    batchSize = undefined,
    maxElapsedMs = undefined,
  }) {
    this.paths = layout(resolve(root));
    this.gdriveLockFile = join(this.paths.root, GDRIVE_LOCK_FILE);
    this.matrixLockFile = join(this.paths.root, MATRIX_LOCK_FILE);
    this.driveRoot = normalizeOptionalDriveRoot(driveRoot);
    const extraNativeProtected = [];
    if (sources !== undefined && sources !== null) {
      if (typeof brain === 'string' && brain && !/[\x00-\x1f\x7f]/.test(brain)) {
        const resolvedBrain = resolve(brain);
        extraNativeProtected.push(resolvedBrain, dirname(resolvedBrain));
      }
      if (Array.isArray(roots)) {
        for (const item of roots) {
          if (item && typeof item.path === 'string' && item.path && !/[\x00-\x1f\x7f]/.test(item.path)) {
            const resolvedRt = resolve(item.path);
            extraNativeProtected.push(resolvedRt, dirname(resolvedRt));
          }
        }
      }
    }
    this.extraNativeProtected = extraNativeProtected;
    const normalized = normalizeSources({
      sources,
      source,
      brain,
      roots,
      driveBase,
      exclude,
      deleteMissing,
      cadenceMs,
      catalogueMaxRows,
      defaultSource: DEFAULT_SOURCE,
      limits: { maxFileBytes, maxFiles, maxTotalBytes, batchSize, maxElapsedMs },
    });
    this.isMultiSource = normalized.isMultiSource;
    this.sources = normalized.sources;
    this.sourcesById = new Map(this.sources.map(src => [src.id, src]));
    this.primarySource = this.sources.find(src => src.provenanceClass === 'native') ?? this.sources[0];

    // Validate every configured source's HTTPS base link up front.
    for (const src of this.sources) {
      driveLink(src.driveBase, src.roots[0].name);
    }

    // Fail-closed persisted provenance binding + outside-Drive boundary validation (lexical + existing realpaths).
    const persisted = readPersistedProvenanceStateSync(this.paths.root, this.sources);
    assertNoProvenanceClassConflict(this.sources, persisted.bindings);
    validateProvenanceLayout({
      serviceRoot: this.paths.root,
      gbrainHome: this.paths.gbrainHome,
      sources: this.sources,
      driveRoot: this.driveRoot,
      extraNativeProtected: this.extraNativeProtected,
      persistedNativeDriveRoots: persisted.nativeDriveRoots,
      stageDirForSource: src => this.getSourcePaths(src.id).stageDir,
      resolveRealPath: resolveExistingRealPathSync,
    });

    // Backwards-compatible properties bound to the primary source.
    this.source = this.primarySource.id;
    this.roots = this.primarySource.roots;
    this.brain = this.primarySource.roots[0].path;
    this.driveBase = this.primarySource.driveBase;
    this.exclude = this.primarySource.exclude;
    this.limits = this.primarySource.limits;

    this.binary = binary;
    this.pinPath = pinPath ?? PIN_PATH;
    this.#postgresEnv = databaseUrl ? postgresEnvironment(databaseUrl) : null;
    this.mode = this.#postgresEnv ? 'postgres' : 'pglite';
    this.datastoreId = computeDatastoreId({
      mode: this.mode,
      databaseUrl,
      datastorePath: this.paths.datastore,
    });
    this.child = null;
    this.exited = null;
    this.port = null;
    this.running = false;
  }

  getSource(sourceId = this.source) {
    const id = sourceId ?? this.source;
    const found = this.sourcesById.get(id);
    if (!found) throw Error('unknown_brain_source');
    return found;
  }

  getSourcePaths(sourceId = this.source) {
    const src = this.getSource(sourceId);
    if (!this.isMultiSource) {
      return {
        sourcesRoot: null,
        dir: this.paths.root,
        stageDir: join(this.paths.root, 'import'),
        receiptPath: join(this.paths.root, 'index-status.json'),
        receiptTmpPath: join(this.paths.root, 'index-status.tmp'),
        manifestDir: this.paths.root,
      };
    }
    const sourcesRoot = join(this.paths.root, 'sources');
    const dir = join(sourcesRoot, src.id);
    return {
      sourcesRoot,
      dir,
      stageDir: join(dir, 'import'),
      receiptPath: join(dir, 'index-status.json'),
      receiptTmpPath: join(dir, 'index-status.tmp'),
      manifestDir: dir,
    };
  }

  #statCacheFor(sourceId) {
    let cache = this.#statCaches.get(sourceId);
    if (!cache) {
      cache = new Map();
      this.#statCaches.set(sourceId, cache);
    }
    return cache;
  }

  async assertProvenanceBoundaries() {
    const persisted = await readPersistedProvenanceState(this.paths.root, this.sources);
    assertNoProvenanceClassConflict(this.sources, persisted.bindings);
    const uniquePaths = new Set([this.paths.root, this.paths.gbrainHome]);
    if (this.driveRoot) uniquePaths.add(this.driveRoot);
    for (const p of this.extraNativeProtected) uniquePaths.add(p);
    for (const p of persisted.nativeDriveRoots) uniquePaths.add(p);
    for (const src of this.sources) {
      uniquePaths.add(this.getSourcePaths(src.id).stageDir);
      for (const rootEntry of src.roots) {
        uniquePaths.add(rootEntry.path);
      }
    }
    const resolvedMap = new Map();
    for (const p of uniquePaths) {
      resolvedMap.set(resolve(p), await resolveExistingRealPath(p));
    }
    validateProvenanceLayout({
      serviceRoot: this.paths.root,
      gbrainHome: this.paths.gbrainHome,
      sources: this.sources,
      driveRoot: this.driveRoot,
      extraNativeProtected: this.extraNativeProtected,
      persistedNativeDriveRoots: persisted.nativeDriveRoots,
      stageDirForSource: src => this.getSourcePaths(src.id).stageDir,
      resolveRealPath: p => resolvedMap.get(resolve(p)) ?? resolve(p),
    });
    return persisted;
  }

  #assertOwnerLock(pgliteError) {
    if (!this.lock || this.#lockRole !== 'owner') {
      throw Error(this.mode === 'postgres' ? 'brain_owner_required' : pgliteError);
    }
  }

  #assertMatrixLock(pgliteError) {
    const allowed = Boolean(
      this.lock && (this.#lockRole === 'owner' || (this.#lockRole === 'matrix' && this.mode === 'postgres')),
    );
    if (!allowed) {
      throw Error(this.mode === 'postgres' ? 'brain_owner_required' : pgliteError);
    }
  }

  async #persistProvenanceBinding(src, stage = null, extraMeta = null) {
    const runWrite = async () => withFileLock(
      join(this.paths.root, SOURCE_PROVENANCE_LOCK_FILE),
      async () => {
        const persisted = await readPersistedProvenanceState(this.paths.root, this.sources);
        assertNoProvenanceClassConflict([src], persisted.bindings);
        const nowIso = new Date().toISOString();
        const existingSources = persisted.registry?.sources && typeof persisted.registry.sources === 'object'
          ? { ...persisted.registry.sources }
          : {};
        for (const [id, cls] of persisted.bindings.entries()) {
          if (!existingSources[id]) {
            existingSources[id] = { provenanceClass: cls, firstBoundAt: nowIso, updatedAt: nowIso };
          }
        }
        const prev = existingSources[src.id];
        if (prev && prev.provenanceClass && prev.provenanceClass !== src.provenanceClass) {
          throw Error('provenance_boundary_violation');
        }
        const stagePath = stage ?? this.getSourcePaths(src.id).stageDir;
        existingSources[src.id] = {
          provenanceClass: src.provenanceClass,
          stagePath,
          ...(prev?.matrixSource ? { matrixSource: true } : {}),
          ...(extraMeta && typeof extraMeta === 'object' ? extraMeta : {}),
          firstBoundAt: prev?.firstBoundAt ?? nowIso,
          updatedAt: nowIso,
        };

        const nativeDriveRoots = new Set(persisted.nativeDriveRoots);
        if (this.driveRoot) nativeDriveRoots.add(this.driveRoot);
        for (const p of this.extraNativeProtected) nativeDriveRoots.add(resolve(p));
        if (src.provenanceClass === 'native') {
          for (const rootEntry of src.roots) {
            const rt = resolve(rootEntry.path);
            nativeDriveRoots.add(rt);
            nativeDriveRoots.add(dirname(rt));
          }
        }

        const payload = {
          schema: SOURCE_PROVENANCE_SCHEMA,
          updatedAt: nowIso,
          sources: existingSources,
          nativeDriveRoots: [...nativeDriveRoots].sort(),
        };
        const dest = join(this.paths.root, SOURCE_PROVENANCE_FILE);
        await writeJsonAtomicDurable(dest, payload);
      },
    );
    const next = this.#provenanceWriteChain.then(runWrite, runWrite);
    this.#provenanceWriteChain = next.catch(() => {});
    return next;
  }

  async #ensureSourceDirs(sourcePaths, { create = true } = {}) {
    if (!this.isMultiSource) {
      const stageReal = await assertRealDirectoryUnder(this.paths.root, sourcePaths.stageDir, {
        create,
        mode: 0o700,
        errorCode: 'stage_path_escape_rejected',
      });
      return { dirReal: this.paths.root, stageReal };
    }
    const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, sourcePaths.sourcesRoot, {
      create,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    if (!sourcesRootReal) return { dirReal: null, stageReal: null };
    const dirReal = await assertRealDirectoryUnder(sourcesRootReal, sourcePaths.dir, {
      create,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    if (!dirReal) return { dirReal: null, stageReal: null };
    const stageReal = await assertRealDirectoryUnder(dirReal, sourcePaths.stageDir, {
      create,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    return { dirReal, stageReal };
  }

  #env(extra = {}) {
    // Deliberately excludes OpenRouter/OpenAI/Anthropic keys (0604 $0 default) and
    // any inherited PGSSLMODE/PGSSLROOTCERT from the host environment.
    return { ...gbrainEnvironment(this.paths), ...this.#postgresEnv, ...extra };
  }

  async #readPostgresProvisionState(tag) {
    let marker = null;
    if (existsSync(this.paths.provisionedMarker)) {
      marker = JSON.parse(await readFile(this.paths.provisionedMarker, 'utf8'));
    }
    if (marker?.state === 'ready' && marker.mode === 'postgres' && marker.datastoreId === this.datastoreId && marker.gbrainTag) {
      const order = compareTags(tag, marker.gbrainTag);
      if (order < 0) throw Error('gbrain_downgrade');
      return { marker, migrateOnly: true, alreadyReady: order === 0 && existsSync(this.paths.gbrainConfigFile) };
    }
    return { marker, migrateOnly: false, alreadyReady: false };
  }

  async #provisionPostgres(tag, { skipIfReady = false } = {}) {
    for (const dir of [this.paths.root, this.paths.gbrainHome, this.paths.gbrainConfigDir,
      this.paths.gbrainUserHome, this.paths.gbrainTmp]) {
      await mkdir(dir, { recursive: true, mode: 0o700 });
      await chmod(dir, 0o700);
    }
    const fastCheck = await this.#readPostgresProvisionState(tag);
    if (skipIfReady && fastCheck.alreadyReady) return;

    await withFileLock(join(this.paths.root, PROVISION_LOCK_FILE), async () => {
      const { marker, migrateOnly, alreadyReady } = await this.#readPostgresProvisionState(tag);
      if (skipIfReady && alreadyReady) return;
      const initArgs = migrateOnly
        ? ['init', '--migrate-only', '--json']
        : ['init', '--non-interactive', '--no-embedding', '--db-only', '--json'];
      try {
        await run(this.binary, initArgs, {
          cwd: this.paths.gbrainHome,
          env: this.#env(),
          timeout: 120_000,
          maxBuffer: 4 * 1024 * 1024,
        });
      } catch {
        // Upstream errors can contain connection strings; never relay raw text.
        throw Error('engine_init_failed');
      } finally {
        let config = {};
        try {
          config = JSON.parse(await readFile(this.paths.gbrainConfigFile, 'utf8'));
        } catch {
          /* failed or fresh init */
        }
        // Retain no database URL or AI credentials in the file plane.
        for (const key of ['database_url', 'database_path', 'openai_api_key', 'anthropic_api_key', 'openrouter_api_key']) {
          delete config[key];
        }
        delete config.provider_base_urls;
        await writeJsonAtomicDurable(this.paths.gbrainConfigFile, {
          ...config,
          engine: 'postgres',
          embedding_disabled: true,
          self_upgrade: { ...(config.self_upgrade ?? {}), mode: 'off', mode_prompted: true },
          mcp: { ...(config.mcp ?? {}), publish_skills: false },
          eval: { ...(config.eval ?? {}), capture: false },
        });
      }
      try {
        for (const [key, value] of [['search.cache.enabled', 'false'], ['sync.write_through', 'false']]) {
          await run(this.binary, ['config', 'set', key, value], {
            cwd: this.paths.gbrainHome,
            env: this.#env(),
            timeout: 30_000,
            maxBuffer: 1024 * 1024,
          });
        }
      } catch {
        throw Error('engine_config_failed');
      }
      await writeJsonAtomicDurable(this.paths.provisionedMarker, {
        state: 'ready',
        mode: 'postgres',
        datastoreId: this.datastoreId,
        gbrainTag: tag,
        provisionedAt: marker?.provisionedAt ?? new Date().toISOString(),
        updatedAt: new Date().toISOString(),
      });
    }, { timeoutMs: 30_000 });
  }

  async listSources({ signal = undefined } = {}) {
    if (signal?.aborted) throw Error('native_import_aborted');
    let listed;
    try {
      const { stdout } = await run(this.binary, ['sources', 'list', '--json'], {
        cwd: this.paths.gbrainHome,
        env: this.#env(),
        timeout: 30_000,
        maxBuffer: 4 * 1024 * 1024,
        ...(signal ? { signal } : {}),
      });
      listed = parseJsonOutput(stdout);
    } catch (error) {
      if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
        throw Error('native_import_aborted');
      }
      throw Error('source_registration_failed');
    }
    return Array.isArray(listed) ? listed : (listed?.sources ?? []);
  }

  async verifyDatastoreState(snapshot = null, { signal = undefined, sourceId = undefined } = {}) {
    if (this.mode === 'pglite' && this.child) {
      throw Error('stop_native_server_before_index');
    }
    const src = this.getSource(sourceId ?? snapshot?.sourceId ?? this.source);
    const sources = await this.listSources({ signal });
    const entry = sources.find(item => item?.id === src.id || item?.name === src.id);
    if (!entry) return false;
    const fileCount = snapshot?.entries?.length
      ?? snapshot?.rows?.length
      ?? (await this.snapshot({ signal, sourceId: src.id })).entries.length;
    if (fileCount > 0) {
      const pageCount = entry.page_count ?? entry.pageCount;
      if (typeof pageCount !== 'number' || !Number.isFinite(pageCount) || pageCount <= 0) {
        return false;
      }
    }
    return true;
  }

  async #ensureSource(stage, { signal = undefined, sourceId = this.source } = {}) {
    const src = this.getSource(sourceId ?? this.source);
    if (src.provenanceClass === 'google' && RESERVED_NATIVE_SOURCE_IDS.includes(src.id)) {
      throw Error('provenance_boundary_violation');
    }
    const persisted = await readPersistedProvenanceState(this.paths.root, this.sources);
    assertNoProvenanceClassConflict([src], persisted.bindings);
    if (src.id === 'default') {
      if (src.provenanceClass !== 'native') {
        throw Error('provenance_boundary_violation');
      }
      await this.#persistProvenanceBinding(src, stage);
      return;
    }
    if (signal?.aborted) throw Error('native_import_aborted');
    const sources = await this.listSources({ signal });
    const existing = sources.find(item => item?.id === src.id || item?.name === src.id);
    if (existing) {
      const engineClass = existing.provenanceClass ?? existing.provenance_class ?? null;
      if (engineClass && engineClass !== src.provenanceClass) {
        throw Error('provenance_boundary_violation');
      }
      const registeredPath = existing.local_path ?? existing.path ?? existing.dir ?? existing.source_path ?? null;
      if (typeof registeredPath === 'string' && registeredPath.length > 0) {
        const regLex = resolve(registeredPath);
        const regReal = await resolveExistingRealPath(regLex);
        if (src.provenanceClass === 'google' && (overlapsCanonicalAtumDrive(regLex) || overlapsCanonicalAtumDrive(regReal))) {
          throw Error('provenance_boundary_violation');
        }
        const stageLex = resolve(stage);
        const stageReal = await resolveExistingRealPath(stageLex);
        const matchesStage = regLex === stageLex || regReal === stageReal || regLex === stageReal || regReal === stageLex;
        if (!matchesStage) {
          // Only permit adopting a pre-existing legacy single-source native registration
          // (<serviceRoot>/import) inside this exact serviceRoot when upgrading to multi-source.
          const legacyImportReal = await resolveExistingRealPath(join(this.paths.root, 'import'));
          const isLegacyNativeUpgrade = src.provenanceClass === 'native'
            && (regReal === legacyImportReal || regLex === join(this.paths.root, 'import'))
            && persisted.bindings.get(src.id) !== 'google';
          if (!isLegacyNativeUpgrade) {
            throw Error('provenance_boundary_violation');
          }
        }
      } else {
        // Pre-existing engine source without a verifiable stage path requires independent
        // matching class metadata from the engine OR a matching prior trusted binding in
        // this service root; refuse adopting unverifiable existing registrations.
        const hasEngineClassMatch = engineClass === src.provenanceClass;
        const hasPriorTrustedBinding = persisted.bindings.get(src.id) === src.provenanceClass;
        if (!hasEngineClassMatch && !hasPriorTrustedBinding) {
          throw Error('provenance_boundary_violation');
        }
      }
      await this.#persistProvenanceBinding(src, stage);
      return;
    }
    try {
      await run(this.binary, ['sources', 'add', src.id, '--path', stage, '--no-federated', '--force'], {
        cwd: this.paths.gbrainHome,
        env: this.#env(),
        timeout: 30_000,
        maxBuffer: 4 * 1024 * 1024,
        ...(signal ? { signal } : {}),
      });
    } catch (error) {
      if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
        throw Error('native_import_aborted');
      }
      throw Error('source_registration_failed');
    }
    await this.#persistProvenanceBinding(src, stage);
  }

  async #runNativeImport(importDir, { signal = undefined, sourceId = this.source, matrixEntries = null } = {}) {
    if (signal?.aborted) throw Error('native_import_aborted');
    const effectiveSourceId = sourceId || this.source;
    // Always pass --source explicitly, INCLUDING `--source default`, so pinned GBrain never
    // falls back to routing an empty native `default` import into a sole non-default source (e.g. gdrive).
    const importArgs = ['import', importDir, '--source', effectiveSourceId, '--no-embed', '--json'];
    let stdout;
    try {
      ({ stdout } = await run(this.binary, importArgs, {
        cwd: this.paths.gbrainHome,
        env: this.#env(),
        timeout: 300_000,
        maxBuffer: 16 * 1024 * 1024,
        ...(signal ? { signal } : {}),
      }));
    } catch (error) {
      if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
        throw Error('native_import_aborted');
      }
      const parsed = matrixEntries && error?.code === 1 ? parseMatrixImportOutput(error.stdout) : null;
      throw buildNativeImportError(parsed, matrixEntries);
    }
    const result = matrixEntries ? parseMatrixImportOutput(stdout) : parseJsonOutput(stdout);
    const ok = result && !result.errors && (!matrixEntries || !result.failures?.length) && (
      result.status === 'success' ||
      (result.status === undefined && typeof result.imported === 'number')
    );
    if (!ok) throw buildNativeImportError(result, matrixEntries);
    return result;
  }

  async readReceipt(sourceId = this.source) {
    const { receiptPath } = this.getSourcePaths(sourceId);
    try {
      return JSON.parse(await readFile(receiptPath, 'utf8'));
    } catch {
      return null;
    }
  }

  async open({ lockRole = 'owner' } = {}) {
    if (lockRole !== 'owner' && lockRole !== 'gdrive' && lockRole !== 'matrix') {
      throw Error('brain_owner_required');
    }
    await mkdir(this.paths.root, { recursive: true, mode: 0o700 });
    if (await realpath(this.paths.root) !== this.paths.root) throw Error('real_index_root_required');
    await this.assertProvenanceBoundaries();
    let primaryLock = null;
    let secondaryLock = null;
    if (lockRole === 'gdrive' || lockRole === 'matrix') {
      primaryLock = await acquireFileLock(
        lockRole === 'gdrive' ? this.gdriveLockFile : this.matrixLockFile,
        {
          marker: 'drive-brain',
          heldErrorCode: lockRole === 'gdrive' ? 'gdrive_lock_held' : 'matrix_lock_held',
        },
      );
      if (this.mode !== 'postgres') {
        // Legacy PGLite datastore is single-writer; refuse concurrent access with the daemon.
        try {
          secondaryLock = await acquireFileLock(this.paths.lockFile, {
            marker: 'drive-brain',
            heldErrorCode: 'owner_lock_held',
          });
        } catch (error) {
          await primaryLock.release();
          throw error;
        }
      }
    } else {
      primaryLock = await acquireFileLock(this.paths.lockFile, {
        marker: 'drive-brain',
        heldErrorCode: 'owner_lock_held',
      });
    }
    this.lock = primaryLock;
    this.#secondaryLock = secondaryLock;
    this.#lockRole = lockRole;
    try {
      const pin = await readDriveBrainPin(this.pinPath);
      if (!(await verifyBinary(this.binary, pin.gbrain.assets[platformKey()])).ok) throw Error('pinned_binary_required');
      if (this.mode === 'postgres') {
        await this.#provisionPostgres(pin.gbrain.tag, { skipIfReady: lockRole === 'gdrive' || lockRole === 'matrix' });
      } else {
        await provision({ binary: this.binary, paths: this.paths, tag: pin.gbrain.tag });
        try {
          await run(this.binary, ['config', 'set', 'sync.write_through', 'false'], {
            cwd: this.paths.gbrainHome,
            env: this.#env(),
            timeout: 30_000,
            maxBuffer: 1024 * 1024,
          });
        } catch {
          throw Error('engine_config_failed');
        }
      }
    } catch (error) {
      await this.#secondaryLock?.release();
      this.#secondaryLock = null;
      await this.lock.release();
      this.lock = null;
      this.#lockRole = null;
      throw error;
    }
  }

  // Streaming metadata-only snapshot with incremental SHA-256 manifest digest (zero body buffering).
  // Automatically honors a persisted resume cursor (path + kind) from a prior cap-truncated partial receipt.
  async snapshot({
    signal = undefined,
    limits = undefined,
    now = undefined,
    resumeAfterPath = undefined,
    resumeAfterKind = undefined,
    resumeCursor = undefined,
    sourceId = undefined,
  } = {}) {
    await this.assertProvenanceBoundaries();
    const src = this.getSource(sourceId ?? this.source);
    const sourcePaths = this.getSourcePaths(src.id);
    const effectiveLimits = limits ? normalizeLimits({ ...src.limits, ...limits }) : src.limits;
    const previousReceipt = await this.readReceipt(src.id);
    let cursor = null;
    let cursorKindExplicit = false;
    if (resumeCursor !== undefined) {
      cursor = normalizeScanCursor(resumeCursor, resumeAfterKind);
      cursorKindExplicit = Boolean(
        (resumeCursor && typeof resumeCursor === 'object' && (resumeCursor.kind === 'regular' || resumeCursor.kind === 'catalogue'))
        || resumeAfterKind === 'regular'
        || resumeAfterKind === 'catalogue',
      );
    } else if (resumeAfterPath !== undefined) {
      cursor = normalizeScanCursor(resumeAfterPath, resumeAfterKind);
      cursorKindExplicit = Boolean(
        (resumeAfterPath && typeof resumeAfterPath === 'object' && (resumeAfterPath.kind === 'regular' || resumeAfterPath.kind === 'catalogue'))
        || resumeAfterKind === 'regular'
        || resumeAfterKind === 'catalogue',
      );
    } else if (this.#canResumeReceipt(src, previousReceipt)) {
      if (previousReceipt.resumeCursor && typeof previousReceipt.resumeCursor === 'object') {
        cursor = normalizeScanCursor(previousReceipt.resumeCursor, previousReceipt.resumeAfterKind);
        cursorKindExplicit = previousReceipt.resumeCursor.kind === 'regular'
          || previousReceipt.resumeCursor.kind === 'catalogue'
          || previousReceipt.resumeAfterKind === 'regular'
          || previousReceipt.resumeAfterKind === 'catalogue';
      } else if (typeof previousReceipt.resumeAfterPath === 'string' && previousReceipt.resumeAfterPath.length > 0) {
        cursor = normalizeScanCursor(previousReceipt.resumeAfterPath, previousReceipt.resumeAfterKind);
        cursorKindExplicit = previousReceipt.resumeAfterKind === 'regular'
          || previousReceipt.resumeAfterKind === 'catalogue';
      }
    }
    let claimedStagedBySource = null;
    let cycleSeen = null;
    if (cursor) {
      const manifest = await readReconciliationManifest(sourcePaths.manifestDir);
      if (!cursorKindExplicit && manifest?.entries?.[cursor.path]?.isCatalogue === true) {
        cursor = { path: cursor.path, kind: 'catalogue' };
      }
      cycleSeen = this.#canResumeReceipt(src, previousReceipt) && Array.isArray(previousReceipt.cycleSeenPaths)
        ? new Set(previousReceipt.cycleSeenPaths)
        : null;
      if (manifest?.entries && typeof manifest.entries === 'object') {
        claimedStagedBySource = new Map();
        for (const [sourcePath, item] of Object.entries(manifest.entries)) {
          if (!item || typeof item.stagedPath !== 'string') continue;
          if (cycleSeen ? !cycleSeen.has(sourcePath) : item.status !== 'active') continue;
          claimedStagedBySource.set(item.stagedPath.toLowerCase(), sourcePath);
        }
      }
    }
    const scan = await scanDriveEntries(src.roots, src.driveBase, {
      driveLinkFn: driveLink,
      limits: effectiveLimits,
      exclude: src.exclude,
      statCache: this.#statCacheFor(src.id),
      resumeAfterPath: cursor?.path ?? null,
      resumeAfterKind: cursor?.kind ?? null,
      resumeCursor: cursor,
      claimedStagedBySource,
      cycleSeenPaths: cycleSeen,
      provenanceClass: src.provenanceClass,
      catalogueMaxRows: src.catalogueMaxRows,
      signal,
      ...(now ? { now } : {}),
    });
    return {
      ...scan,
      sourceId: src.id,
      provenanceClass: src.provenanceClass,
    };
  }

  // A cursor from an older projection would skip the old prefix and then
  // certify the entire manifest with the new digest. Restart that cycle once.
  #canResumeReceipt(src, receipt) {
    return Boolean(
      receipt
      && receipt.digestSchema === CORPUS_DIGEST_SCHEMA
      && receipt.storageMode === this.mode
      && receipt.datastoreId === this.datastoreId
      && receipt.source === src.id,
    );
  }

  matchesReceipt(receipt, sourceId = this.source) {
    const src = this.getSource(sourceId);
    return Boolean(
      receipt
      && typeof receipt === 'object'
      && receipt.storageMode === this.mode
      && receipt.datastoreId === this.datastoreId
      && receipt.source === src.id
      && receipt.complete !== false
      && receipt.partial !== true
      && !receipt.resumeAfterPath
      && !receipt.resumeCursor
      && typeof receipt.digest === 'string'
      && receipt.digest.length > 0,
    );
  }

  // Readiness check: once this datastore has completed at least one full index cycle,
  // subsequent capped background refresh cycles must not drop /healthz back to 503.
  hasReadyReceipt(receipt, sourceId = this.source) {
    const src = this.getSource(sourceId);
    return this.matchesReceipt(receipt, src.id) || Boolean(
      receipt
      && typeof receipt === 'object'
      && receipt.storageMode === this.mode
      && receipt.datastoreId === this.datastoreId
      && receipt.source === src.id
      && typeof receipt.lastCompleteDigest === 'string'
      && receipt.lastCompleteDigest.length > 0,
    );
  }

  async hasMatchingReceipt(sourceId = this.source) {
    const src = this.getSource(sourceId);
    const { receiptPath } = this.getSourcePaths(src.id);
    try {
      const receipt = JSON.parse(await readFile(receiptPath, 'utf8'));
      return this.hasReadyReceipt(receipt, src.id);
    } catch {
      return false;
    }
  }

  async changed(snapshot, { sourceId = undefined } = {}) {
    const src = this.getSource(sourceId ?? snapshot?.sourceId ?? this.source);
    const { receiptPath, manifestDir } = this.getSourcePaths(src.id);
    try {
      const receipt = JSON.parse(await readFile(receiptPath, 'utf8'));
      if (!this.matchesReceipt(receipt, src.id)) return true;
      if (snapshot?.complete === false || snapshot?.resumed === true) return true;
      if (src.deleteMissing || src.provenanceClass === 'native') {
        const manifest = await readReconciliationManifest(manifestDir);
        // Retry pending deletes, and remove a generated page still retained from an older 1C pass.
        if (manifest?.entries && Object.entries(manifest.entries).some(([path, e]) => e?.status === 'delete_pending'
            || (e?.status === 'retained' && !src.deleteMissing && src.provenanceClass === 'native'
              && isProjectorPath(path) && e?.projectorOwned !== false))) {
          return true;
        }
      }
      return receipt.digest !== snapshot.digest;
    } catch (error) {
      if (error.code === 'ENOENT') return true;
      throw error;
    }
  }

  async readManifest(sourceId = this.source) {
    const { manifestDir } = this.getSourcePaths(sourceId);
    return readReconciliationManifest(manifestDir);
  }

  // Fast synchronous startup sweep of Brain/Work projects/ projector pages for native sources
  // before `brain.start()` in PG17 mode. Checks only manifest entries under Brain/Work projects/
  // so stale/removed or unrepaired Google-pointer projector pages are deleted without rescanning
  // the full corpus or putting an HTTP reverse proxy in front of native `gbrain serve`.
  async sweepWorkProjects({ signal = undefined } = {}) {
    this.#assertOwnerLock('stop_native_server_before_index');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_index');
    const summary = {};
    for (const src of this.sources) {
      if (src.provenanceClass !== 'native') continue;
      if (signal?.aborted) throw Error('native_import_aborted');
      const sourcePaths = this.getSourcePaths(src.id);
      const manifest = await readReconciliationManifest(sourcePaths.manifestDir);
      if (!manifest?.entries || typeof manifest.entries !== 'object') {
        summary[src.id] = { checked: 0, deleted: 0, pending: 0 };
        continue;
      }
      const brainRoot = src.roots.find(r => r.name === 'Brain')?.path ?? null;
      let brainRootReal = null;
      if (brainRoot) {
        try { brainRootReal = await realpath(brainRoot); } catch (error) {
          if (error?.code !== 'ENOENT' && error?.code !== 'ENOTDIR') throw error;
        }
      }
      const missingEntries = [];
      let checked = 0;
      for (const [sourcePath, prev] of Object.entries(manifest.entries)) {
        if (!isProjectorPath(sourcePath) || prev?.projectorOwned === false) continue;
        if (prev?.status !== 'active' && prev?.status !== 'delete_pending' && prev?.status !== 'retained') continue;
        checked += 1;
        let shouldDelete = false;
        if (prev.status === 'delete_pending' || prev.status === 'retained') {
          shouldDelete = true;
        } else if (!brainRootReal) {
          shouldDelete = true;
        } else {
          const candidatePath = join(brainRootReal, sourcePath.slice('Brain/'.length));
          try {
            const readRes = await readFileContained(candidatePath, brainRootReal, src.limits.maxFileBytes);
            if (!readRes.ok) shouldDelete = true;
            else if (hasProjectorMarker(readRes.content) && !projectorContentSafe(readRes.content)) shouldDelete = true;
          } catch (error) {
            if (error?.code !== 'ENOENT' && error?.code !== 'ENOTDIR') throw error;
            shouldDelete = true;
          }
        }
        if (shouldDelete) {
          missingEntries.push({
            sourcePath,
            slug: prev.slug,
            requireMarker: prev.projectorOwned !== true,
          });
        }
      }
      if (missingEntries.length === 0) {
        summary[src.id] = { checked, deleted: 0, pending: 0 };
        continue;
      }
      const delOutcome = await this.#deleteMissingPages(missingEntries, new Set(), src, { signal });
      const nowIso = new Date().toISOString();
      const updatedEntries = { ...manifest.entries };
      for (const item of missingEntries) {
        const prev = updatedEntries[item.sourcePath];
        if (!prev) continue;
        if (delOutcome.ownerWrittenPaths.has(item.sourcePath)) {
          updatedEntries[item.sourcePath] = { ...prev, projectorOwned: false };
        } else if (delOutcome.deletedPaths.has(item.sourcePath)) {
          updatedEntries[item.sourcePath] = {
            ...prev,
            ...(item.requireMarker ? { projectorOwned: true } : {}),
            status: 'deleted',
            deletedAt: prev.deletedAt ?? nowIso,
          };
        } else if (delOutcome.deletePendingPaths.has(item.sourcePath)) {
          updatedEntries[item.sourcePath] = {
            ...prev,
            status: 'delete_pending',
            deleteAttemptedAt: nowIso,
          };
        }
      }
      await writeReconciliationManifest(sourcePaths.manifestDir, {
        ...manifest,
        updatedAt: nowIso,
        entries: updatedEntries,
      });
      summary[src.id] = {
        checked,
        deleted: delOutcome.deletedPaths.size,
        pending: delOutcome.deletePendingPaths.size,
      };
    }
    return summary;
  }

  async #inspectPageOwnership(slug, source, engine = null, sourceId = this.source) {
    const effectiveSourceId = sourceId || this.source;
    const args = { slug, source_id: effectiveSourceId };
    let page = null;
    try {
      if (engine) {
        page = await engine.call('get_page', args);
      } else {
        const { stdout } = await run(this.binary, ['call', 'get_page', JSON.stringify(args)], {
          cwd: this.paths.gbrainHome,
          env: this.#env(),
          timeout: 30_000,
          maxBuffer: 4 * 1024 * 1024,
        });
        page = parseJsonOutput(stdout);
      }
    } catch (error) {
      if (isPageNotFoundError(error)) {
        return { state: 'not_found' };
      }
      // Fail CLOSED on any get_page failure: never delete without positive ownership verification.
      return { state: 'unknown' };
    }
    if (!page || typeof page !== 'object' || Array.isArray(page)) {
      return { state: 'unknown' };
    }
    if (page.isError === true || page.error) {
      const errText = [
        typeof page.error === 'string' ? page.error : JSON.stringify(page.error ?? ''),
        typeof page.message === 'string' ? page.message : '',
      ].filter(Boolean).join(' ');
      if (isPageNotFoundText(errText)) {
        return { state: 'not_found' };
      }
      return { state: 'unknown' };
    }
    // Verify returned source_id matches the expected source before permitting deletion.
    const returnedSourceId = page.source_id ?? page.sourceId ?? page.page?.source_id ?? page.page?.sourceId ?? null;
    if (typeof returnedSourceId !== 'string' || !returnedSourceId.trim()) {
      return { state: 'missing_source_id' };
    }
    if (returnedSourceId !== effectiveSourceId) {
      return { state: 'source_mismatch', expectedSource: effectiveSourceId, actualSource: returnedSourceId };
    }
    const text = page.compiled_truth ?? page.content ?? page.body ?? page.page?.compiled_truth ?? '';
    const citedPath = extractSourceCitationPath(text);
    if (!citedPath) {
      // Fail CLOSED when Source: citation is missing or unparseable.
      return { state: 'missing_citation' };
    }
    if (citedPath !== source) {
      return { state: 'owner_mismatch', owner: citedPath };
    }
    return { state: 'owned', owner: citedPath, sourceId: returnedSourceId, text };
  }

  async purge(source, { sourceId = undefined } = {}) {
    this.#assertOwnerLock('stop_native_server_before_purge');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_purge');
    await this.assertProvenanceBoundaries();
    const src = this.getSource(sourceId ?? this.source);
    const sourcePaths = this.getSourcePaths(src.id);
    if (!validateRelativePath(source) || !SUPPORTED_FILE_EXT.test(source)) {
      throw Error('brain_source_path_required');
    }
    const topSegment = source.split('/')[0];
    const allowedRoots = new Set(src.roots.map(r => r.name));
    if (src.provenanceClass === 'native') allowedRoots.add('Brain');
    if (!allowedRoots.has(topSegment)) {
      throw Error('brain_source_path_required');
    }

    // Verify private stage root is NOT a symlink BEFORE any realpath/unlink or deletion work.
    const { stageReal } = await this.#ensureSourceDirs(sourcePaths, { create: false });

    // Derive candidate slugs STRICTLY from verified path/manifest slug + legacy sha256(source).
    // NEVER use untrusted frontmatter id/slug values as purge targets!
    const manifest = await readReconciliationManifest(sourcePaths.manifestDir);
    const rawManifestEntry = manifest?.entries?.[source] ?? null;
    const manifestEntryValid = Boolean(
      rawManifestEntry
      && rawManifestEntry.sourcePath === source
      && typeof rawManifestEntry.stagedPath === 'string'
      && validateRelativePath(rawManifestEntry.stagedPath)
      && rawManifestEntry.stagedPath.split('/')[0] === topSegment
      && typeof rawManifestEntry.slug === 'string'
      && rawManifestEntry.slug === deriveSlug(rawManifestEntry.stagedPath),
    );
    const canonicalStagedPath = toStagedPath(source);
    const boundedCanonicalStagedPath = src.provenanceClass === 'google' ? boundStagedPath(canonicalStagedPath, {
      originalPath: source,
      isCatalogue: parseGoogleCataloguePagePath(source) !== null,
    }) : canonicalStagedPath;
    const stagedPath = manifestEntryValid ? rawManifestEntry.stagedPath : boundedCanonicalStagedPath;
    const realSlug = manifestEntryValid ? rawManifestEntry.slug : deriveSlug(boundedCanonicalStagedPath);
    const boundedCanonicalSlug = deriveSlug(boundedCanonicalStagedPath);
    const canonicalSlug = deriveSlug(canonicalStagedPath);
    const legacySlug = legacyHashSlug(source);

    const candidateSlugs = [];
    const addSlug = (candidate) => {
      if (typeof candidate === 'string' && candidate && !candidateSlugs.includes(candidate)) {
        candidateSlugs.push(candidate);
      }
    };
    addSlug(realSlug);
    addSlug(boundedCanonicalSlug);
    if (src.provenanceClass !== 'google' || canonicalSlug.length <= MAX_GBRAIN_SLUG_LENGTH) {
      addSlug(canonicalSlug);
    }
    addSlug(legacySlug);

    const purgedSlugs = [];
    const results = {};
    let anyDeleted = false;
    let hardErrors = 0;
    let refusedCount = 0;

    const handleDeleteResult = (slug, result) => {
      const outcome = classifyDeletePageResponse(result, slug);
      if (outcome.status === 'deleted') {
        results[slug] = result;
        anyDeleted = true;
        purgedSlugs.push(slug);
      } else if (outcome.status === 'not_found') {
        results[slug] = { deleted: false, notFound: true };
      } else {
        hardErrors += 1;
        results[slug] = { deleted: false, unconfirmed: true, reason: outcome.status };
      }
    };

    const purgeOneSlug = async (slug, engine = null, prefetchedOwnership = null) => {
      const ownership = prefetchedOwnership ?? await this.#inspectPageOwnership(slug, source, engine, src.id);
      if (ownership.state === 'not_found') {
        results[slug] = { deleted: false, notFound: true };
        return;
      }
      if (ownership.state === 'source_mismatch') {
        refusedCount += 1;
        results[slug] = {
          deleted: false,
          refused: true,
          sourceMismatch: true,
          expectedSource: ownership.expectedSource,
          actualSource: ownership.actualSource,
        };
        return;
      }
      if (ownership.state === 'missing_source_id') {
        refusedCount += 1;
        results[slug] = { deleted: false, refused: true, reason: 'missing_source_id' };
        return;
      }
      if (ownership.state === 'owner_mismatch') {
        refusedCount += 1;
        results[slug] = { deleted: false, refused: true, ownerMismatch: true, owner: ownership.owner };
        return;
      }
      if (ownership.state === 'missing_citation') {
        refusedCount += 1;
        results[slug] = { deleted: false, refused: true, reason: 'missing_citation' };
        return;
      }
      if (ownership.state !== 'owned') {
        // Fail CLOSED when get_page failed or ownership could not be positively verified.
        hardErrors += 1;
        refusedCount += 1;
        results[slug] = { deleted: false, refused: true, reason: 'ownership_unverified' };
        return;
      }
      const args = { slug, force: true, source_id: src.id };
      try {
        if (engine) {
          handleDeleteResult(slug, await engine.call('delete_page', args));
        } else {
          const { stdout } = await run(this.binary, ['call', 'delete_page', JSON.stringify(args)], {
            cwd: this.paths.gbrainHome,
            env: this.#env(),
            timeout: 60_000,
            maxBuffer: 4 * 1024 * 1024,
          });
          handleDeleteResult(slug, parseJsonOutput(stdout));
        }
      } catch (error) {
        if (isPageNotFoundError(error)) {
          results[slug] = { deleted: false, notFound: true };
        } else {
          hardErrors += 1;
        }
      }
    };

    if (this.mode === 'postgres') {
      const ownerships = await runBounded(
        candidateSlugs,
        PG_SUBPROCESS_CONCURRENCY,
        (slug) => this.#inspectPageOwnership(slug, source, null, src.id),
      );
      for (let i = 0; i < candidateSlugs.length; i += 1) {
        await purgeOneSlug(candidateSlugs[i], null, ownerships[i]);
      }
    } else {
      const engine = new GbrainServer({ binary: this.binary, paths: this.paths });
      try {
        await engine.start();
        for (const slug of candidateSlugs) {
          await purgeOneSlug(slug, engine);
        }
      } finally {
        await engine.stop();
      }
    }

    if (hardErrors > 0) {
      throw Error('native_purge_failed');
    }

    if (refusedCount > 0) {
      return {
        deleted: anyDeleted,
        refused: true,
        slug: realSlug,
        source: src.id,
        sourcePath: source,
        realSlug,
        legacySlug,
        purgedSlugs,
        results,
      };
    }

    // Clean up any staged copy inside verified non-symlink stage dir (never touching Drive).
    if (stageReal) {
      const stagedFile = assertContainedPath(stageReal, join(stageReal, stagedPath), 'stage_path_escape_rejected');
      try {
        const st = await lstat(stagedFile);
        if (st.isSymbolicLink()) {
          throw Error('stage_path_escape_rejected');
        }
        if (st.isFile()) {
          const realFile = await realpath(stagedFile);
          if (!isInsideRoot(realFile, stageReal)) {
            throw Error('stage_path_escape_rejected');
          }
          await unlink(realFile);
        }
      } catch (error) {
        if (error?.message === 'stage_path_escape_rejected') throw error;
        /* staged copy already absent */
      }
    }

    if (manifest && manifest.entries?.[source]) {
      const updated = {
        ...manifest,
        updatedAt: new Date().toISOString(),
        entries: {
          ...manifest.entries,
          [source]: {
            ...manifest.entries[source],
            status: 'purged',
            purgedAt: new Date().toISOString(),
          },
        },
      };
      await writeReconciliationManifest(sourcePaths.manifestDir, updated);
    }

    return {
      deleted: anyDeleted,
      slug: purgedSlugs[0] ?? realSlug,
      source: src.id,
      sourcePath: source,
      realSlug,
      legacySlug,
      purgedSlugs,
      results,
    };
  }

  async #deleteMissingPages(missingEntries, activeSlugs, src, { signal = undefined } = {}) {
    const deletedPaths = new Set();
    const deletePendingPaths = new Set();
    const ownerWrittenPaths = new Set();
    const deletedSlugs = [];
    const warnings = [];
    let deleteErrors = 0;

    if (missingEntries.length === 0) {
      return { deletedPaths, deletePendingPaths, ownerWrittenPaths, deletedSlugs, warnings, deleteErrors };
    }

    const deleteOne = async (item, engine = null, prefetchedOwnership = null) => {
      if (signal?.aborted) throw Error('native_import_aborted');
      const { sourcePath, slug } = item;
      if (!slug || typeof slug !== 'string') {
        deletedPaths.add(sourcePath);
        return;
      }
      // Never delete a slug that is actively owned by another surviving entry in the same source.
      if (activeSlugs.has(slug)) {
        deletedPaths.add(sourcePath);
        return;
      }
      const ownership = prefetchedOwnership ?? await this.#inspectPageOwnership(slug, sourcePath, engine, src.id);
      if (ownership.state === 'not_found') {
        deletedPaths.add(sourcePath);
        return;
      }
      if (ownership.state === 'owner_mismatch') {
        warnings.push({ kind: 'delete_missing_owner_mismatch', path: sourcePath, slug, owner: ownership.owner });
        deletedPaths.add(sourcePath);
        return;
      }
      if (ownership.state === 'owned' && item.requireMarker
          && !hasProjectorMarker(ownership.text, { anywhereLine: true })) {
        // Recorded before provenance was tracked and not projector-written: owner writing, policy 1C.
        ownerWrittenPaths.add(sourcePath);
        return;
      }
      if (ownership.state !== 'owned') {
        deletePendingPaths.add(sourcePath);
        deleteErrors += 1;
        warnings.push({
          kind: 'delete_missing_unverified',
          path: sourcePath,
          slug,
          reason: ownership.state,
          ...(ownership.actualSource ? { actualSource: ownership.actualSource } : {}),
        });
        return;
      }
      const args = { slug, force: true, source_id: src.id };
      try {
        let deleteResult;
        if (engine) {
          deleteResult = await engine.call('delete_page', args);
        } else {
          const { stdout } = await run(this.binary, ['call', 'delete_page', JSON.stringify(args)], {
            cwd: this.paths.gbrainHome,
            env: this.#env(),
            timeout: 60_000,
            maxBuffer: 4 * 1024 * 1024,
            ...(signal ? { signal } : {}),
          });
          deleteResult = parseJsonOutput(stdout);
        }
        const outcome = classifyDeletePageResponse(deleteResult, slug);
        if (outcome.status === 'deleted') {
          deletedPaths.add(sourcePath);
          deletedSlugs.push(slug);
        } else if (outcome.status === 'not_found') {
          deletedPaths.add(sourcePath);
        } else {
          deletePendingPaths.add(sourcePath);
          deleteErrors += 1;
          warnings.push({ kind: 'delete_missing_unconfirmed', path: sourcePath, slug, reason: outcome.status });
        }
      } catch (error) {
        if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
          throw Error('native_import_aborted');
        }
        if (isPageNotFoundError(error)) {
          deletedPaths.add(sourcePath);
        } else {
          deletePendingPaths.add(sourcePath);
          deleteErrors += 1;
          warnings.push({ kind: 'delete_missing_error', path: sourcePath, slug });
        }
      }
    };

    if (this.mode === 'postgres') {
      const ownerships = await runBounded(
        missingEntries,
        PG_SUBPROCESS_CONCURRENCY,
        (item) => {
          if (!item?.slug || typeof item.slug !== 'string' || activeSlugs.has(item.slug)) {
            return null;
          }
          return this.#inspectPageOwnership(item.slug, item.sourcePath, null, src.id);
        },
      );
      for (let i = 0; i < missingEntries.length; i += 1) {
        await deleteOne(missingEntries[i], null, ownerships[i]);
      }
    } else {
      const engine = new GbrainServer({ binary: this.binary, paths: this.paths });
      try {
        await engine.start();
        for (const item of missingEntries) {
          await deleteOne(item, engine);
        }
      } finally {
        await engine.stop();
      }
    }

    return { deletedPaths, deletePendingPaths, ownerWrittenPaths, deletedSlugs, warnings, deleteErrors };
  }

  async index(snapshot = null, {
    signal = undefined,
    limits = undefined,
    now = () => Date.now(),
    sourceId = undefined,
  } = {}) {
    this.#assertOwnerLock('stop_native_server_before_index');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_index');
    const src = this.getSource(sourceId ?? snapshot?.sourceId ?? this.source);
    if (this.#indexingSources.has(src.id) || (this.mode === 'pglite' && this.#indexingSources.size > 0)) {
      throw Error('index_already_running');
    }
    if (signal?.aborted) throw Error('native_import_aborted');
    await this.assertProvenanceBoundaries();
    this.#indexingSources.add(src.id);
    const startedAt = now();
    try {
      const sourcePaths = this.getSourcePaths(src.id);
      const effectiveLimits = limits ? normalizeLimits({ ...src.limits, ...limits }) : src.limits;
      const storedReceipt = await this.readReceipt(src.id);
      // Resume state (cursor, visited paths) only from a receipt this source may resume.
      const resumable = this.#canResumeReceipt(src, storedReceipt);
      const previousReceipt = resumable ? storedReceipt
        : (storedReceipt ? { ...storedReceipt, resumeCursor: null, resumeAfterPath: null, cycleSeenPaths: undefined } : null);
      const scan = snapshot ?? await this.snapshot({ signal, limits: effectiveLimits, now, sourceId: src.id });
      const entries = scan.entries ?? [];
      const metrics = { ...(scan.metrics ?? {}) };
      const skipped = [...(scan.skipped ?? [])];
      const warnings = [...(scan.warnings ?? [])];
      const resumed = Boolean(scan.resumed);
      let complete = scan.complete !== false;
      let truncatedReason = scan.truncatedReason ?? null;
      let resumeCursor = normalizeScanCursor(scan.resumeCursor ?? scan.resumeAfterPath, scan.resumeAfterKind);

      // Verify private stage directory hierarchy is NOT a symlink BEFORE chmod/mkdir/writes.
      const { dirReal, stageReal } = await this.#ensureSourceDirs(sourcePaths, { create: true });

      // Sweep crash-orphaned `.import-batch-*` directories left by a killed prior run.
      // Safe under the owner lock + `#indexingSources` guard; never follow symlinks.
      for (const entry of await readdir(dirReal, { withFileTypes: true })) {
        if (!entry.name.startsWith('.import-batch-') || entry.isSymbolicLink() || !entry.isDirectory()) continue;
        const orphanPath = assertContainedPath(dirReal, join(dirReal, entry.name), 'stage_path_escape_rejected');
        await rm(orphanPath, { recursive: true, force: true }).catch(() => {});
      }

      // Ensure named source is registered against its own persistent stage path.
      await this.#ensureSource(stageReal, { signal, sourceId: src.id });
      if (signal?.aborted) throw Error('native_import_aborted');

      const fmTracker = createFrontmatterCollisionTracker(warnings);
      const stagedEntries = [];
      const keepStagedPaths = new Set();
      const batchSize = effectiveLimits.batchSize;
      const nativeTotals = { imported: 0, skipped: 0, errors: 0, batches: 0 };
      let nativeResult = null;
      let truncatedDuringIndex = false;

      const stageEntryIntoPersistent = async (entry) => {
        let stagedContent;
        let stagedSize;
        if (entry.isCatalogue && typeof entry.catalogueContent === 'string') {
          stagedContent = entry.catalogueContent;
          stagedSize = entry.size;
        } else {
          // Read one file at a time with read-time containment + O_NOFOLLOW + size cap.
          let readResult;
          try {
            readResult = await readFileContained(entry.absPath, entry.rootRealPath, effectiveLimits.maxFileBytes);
          } catch (error) {
            if (error?.message === 'path_escape_rejected') {
              metrics.skippedContainment = (metrics.skippedContainment ?? 0) + 1;
              warnings.push({ kind: 'containment_rejected', path: entry.source });
              skipped.push({ path: entry.source, reason: 'containment' });
              return null;
            }
            if (error?.code === 'ELOOP') {
              metrics.skippedSymlink = (metrics.skippedSymlink ?? 0) + 1;
              skipped.push({ path: entry.source, reason: 'symlink' });
              return null;
            }
            metrics.skippedUnreadable = (metrics.skippedUnreadable ?? 0) + 1;
            skipped.push({ path: entry.source, reason: 'unreadable' });
            complete = false;
            truncatedReason = truncatedReason ?? 'unreadable_entry';
            warnings.push({ kind: 'unreadable_entry', path: entry.source, code: error?.code ?? 'unreadable' });
            return null;
          }

          if (!readResult.ok) {
            if (readResult.reason === 'oversize') {
              metrics.skippedOversize = (metrics.skippedOversize ?? 0) + 1;
              skipped.push({ path: entry.source, reason: 'oversize', size: readResult.size, limit: effectiveLimits.maxFileBytes });
            } else {
              metrics.skippedUnsupported = (metrics.skippedUnsupported ?? 0) + 1;
              skipped.push({ path: entry.source, reason: readResult.reason, size: readResult.size });
            }
            return null;
          }

          if (src.provenanceClass === 'native' && isProjectorPath(entry.source)) {
            entry.projectorOwned = hasProjectorMarker(readResult.content);
            if (entry.projectorOwned && !projectorContentSafe(readResult.content)) {
              // Never index a projector note that still carries a Google Workspace pointer;
              // it counts as missing, so its existing page is deleted below.
              skipped.push({ path: entry.source, reason: 'projector_unrepaired' });
              return null;
            }
          }
          const projected = formatProjectedDocument({
            source: entry.source,
            link: entry.link,
            status: entry.status,
            rawContent: readResult.content,
            isText: entry.isText,
            provenanceClass: src.provenanceClass,
          });
          fmTracker.check(entry.source, projected.frontmatter);
          stagedContent = projected.content;
          stagedSize = readResult.size;
        }

        // Write-time containment validation into persistent stage once (unchanged files skipped).
        await writeStagedFileContained(stageReal, entry.stagedPath, stagedContent);
        keepStagedPaths.add(entry.stagedPath);
        stagedEntries.push({
          ...entry,
          size: stagedSize,
        });
        // A full batch can contain hundreds of MiB. Keep only metadata for
        // the partial-scan fallback, never every projected document body.
        return { stagedPath: entry.stagedPath, bytes: Buffer.byteLength(stagedContent) };
      };

      if (entries.length === 0) {
        // Only prune stale staged files after a COMPLETE non-resumed full scan!
        if (complete && !resumed) {
          await pruneStageTree(stageReal, keepStagedPaths);
          nativeResult = await this.#runNativeImport(stageReal, { signal, sourceId: src.id });
        } else {
          nativeResult = { status: complete ? 'success' : 'partial', imported: 0, skipped: 0, errors: 0, batches: 0 };
        }
      } else if (complete && !resumed && entries.length <= batchSize) {
        // Direct incremental single-batch path: write each changed file ONCE into stageReal
        // and invoke native `gbrain import` directly without creating `.import-batch-*` copies.
        const stagedInPass = [];
        for (const entry of entries) {
          if (signal?.aborted) throw Error('native_import_aborted');
          if (now() - startedAt > effectiveLimits.maxElapsedMs) {
            complete = false;
            truncatedDuringIndex = true;
            truncatedReason = truncatedReason ?? 'max_elapsed_ms';
            warnings.push({ kind: 'index_truncated', reason: 'max_elapsed_ms', limit: effectiveLimits.maxElapsedMs });
            break;
          }
          const staged = await stageEntryIntoPersistent(entry);
          if (staged) stagedInPass.push(staged);
        }

        if (complete) {
          // Complete non-resumed scan: prune removed staged files first so direct stageReal
          // import only sees active files, eliminating the ephemeral batch directory entirely.
          await pruneStageTree(stageReal, keepStagedPaths);
          if (stagedInPass.length > 0) {
            const directResult = await this.#runNativeImport(stageReal, { signal, sourceId: src.id });
            nativeTotals.imported += typeof directResult.imported === 'number' ? directResult.imported : stagedInPass.length;
            nativeTotals.skipped += typeof directResult.skipped === 'number' ? directResult.skipped : 0;
            nativeTotals.batches += 1;
          } else {
            await this.#runNativeImport(stageReal, { signal, sourceId: src.id });
          }
        } else if (stagedInPass.length > 0) {
          // Mid-pass truncation (max_elapsed_ms or unreadable_entry): hard-link ONLY the staged
          // subset into an ephemeral batch dir so unrelated persistent files are not re-imported.
          const batchDir = join(dirReal, `.import-batch-${process.pid}-0`);
          await rm(batchDir, { recursive: true, force: true });
          const batchDirReal = await assertRealDirectoryUnder(dirReal, batchDir, {
            create: true,
            mode: 0o700,
            errorCode: 'stage_path_escape_rejected',
          });
          try {
            for (const item of stagedInPass) {
              await linkStagedFileContained(batchDirReal, item.stagedPath, stageReal, item.bytes);
            }
            const batchResult = await this.#runNativeImport(batchDirReal, { signal, sourceId: src.id });
            nativeTotals.imported += typeof batchResult.imported === 'number' ? batchResult.imported : stagedInPass.length;
            nativeTotals.skipped += typeof batchResult.skipped === 'number' ? batchResult.skipped : 0;
            nativeTotals.batches += 1;
          } finally {
            await rm(batchDir, { recursive: true, force: true }).catch(() => {});
          }
        }

        nativeResult = { status: complete ? 'success' : 'partial', ...nativeTotals };
      } else {
        // Multi-batch or partial/resumed run: stage once into persistent stageReal and hard-link
        // each bounded batch into an ephemeral batch dir (zero double-write content I/O).
        for (let offset = 0, batchIndex = 0; offset < entries.length; offset += batchSize, batchIndex += 1) {
          if (signal?.aborted) throw Error('native_import_aborted');
          if (now() - startedAt > effectiveLimits.maxElapsedMs) {
            complete = false;
            truncatedDuringIndex = true;
            truncatedReason = truncatedReason ?? 'max_elapsed_ms';
            warnings.push({ kind: 'index_truncated', reason: 'max_elapsed_ms', limit: effectiveLimits.maxElapsedMs });
            break;
          }

          const batch = entries.slice(offset, offset + batchSize);
          const batchDir = join(dirReal, `.import-batch-${process.pid}-${batchIndex}`);
          await rm(batchDir, { recursive: true, force: true });
          const batchDirReal = await assertRealDirectoryUnder(dirReal, batchDir, {
            create: true,
            mode: 0o700,
            errorCode: 'stage_path_escape_rejected',
          });

          let batchStagedCount = 0;
          let hitElapsedDuringBatch = false;
          try {
            for (const entry of batch) {
              if (signal?.aborted) throw Error('native_import_aborted');
              if (now() - startedAt > effectiveLimits.maxElapsedMs) {
                complete = false;
                truncatedDuringIndex = true;
                truncatedReason = truncatedReason ?? 'max_elapsed_ms';
                warnings.push({ kind: 'index_truncated', reason: 'max_elapsed_ms', limit: effectiveLimits.maxElapsedMs });
                hitElapsedDuringBatch = true;
                break;
              }
              const staged = await stageEntryIntoPersistent(entry);
              if (!staged) continue;
              await linkStagedFileContained(batchDirReal, staged.stagedPath, stageReal, staged.bytes);
              batchStagedCount += 1;
            }

            if (batchStagedCount > 0) {
              const batchResult = await this.#runNativeImport(batchDirReal, { signal, sourceId: src.id });
              nativeTotals.imported += typeof batchResult.imported === 'number' ? batchResult.imported : batchStagedCount;
              nativeTotals.skipped += typeof batchResult.skipped === 'number' ? batchResult.skipped : 0;
              nativeTotals.batches += 1;
            }
          } finally {
            await rm(batchDir, { recursive: true, force: true }).catch(() => {});
          }

          if (hitElapsedDuringBatch) {
            break;
          }
        }

        nativeResult = { status: complete ? 'success' : 'partial', ...nativeTotals };
      }

      metrics.collisions = (scan.metrics?.collisions ?? 0) + fmTracker.count;

      // Track all source paths observed across the current cycle so a completed resumed cycle
      // cleanly transitions removed files (retained for policy 1C, or deleted for deleteMissing: true),
      // prunes their staged copies, and computes the exact same corpus digest as a fresh uncapped scan.
      const cycleSeenSet = new Set(
        resumed && Array.isArray(previousReceipt?.cycleSeenPaths)
          ? previousReceipt.cycleSeenPaths
          : [],
      );
      for (const entry of stagedEntries) {
        cycleSeenSet.add(entry.source);
      }

      const previousManifest = await readReconciliationManifest(sourcePaths.manifestDir);
      let deletedPaths = null;
      let deletePendingPaths = null;
      let deletedSlugs = [];
      const provenance = new Map();

      // Deletion parity for upstream-following sources (deleteMissing: true) runs STRICTLY on a complete cycle
      // with full cycle visibility (never on a manual partial cursor lacking cycleSeenPaths).
      // Native sources keep policy 1C except for generated paths (followsDeletion).
      const canRunDeletion = (src.deleteMissing || src.provenanceClass === 'native')
        && complete
        && (!resumed || Array.isArray(previousReceipt?.cycleSeenPaths))
        && previousManifest?.entries
        && typeof previousManifest.entries === 'object';
      if (canRunDeletion) {
        const activeInCycle = resumed
          ? cycleSeenSet
          : new Set(stagedEntries.map(e => e.source));
        const activeSlugs = new Set(stagedEntries.map(e => e.slug));
        if (resumed) {
          for (const [sourcePath, prev] of Object.entries(previousManifest.entries)) {
            if (activeInCycle.has(sourcePath) && typeof prev?.slug === 'string') {
              activeSlugs.add(prev.slug);
            }
          }
        }
        const missingEntries = [];
        for (const [sourcePath, prev] of Object.entries(previousManifest.entries)) {
          if (activeInCycle.has(sourcePath)) continue;
          if (src.deleteMissing) {
            if (prev?.status === 'active' || prev?.status === 'delete_pending') {
              missingEntries.push({ sourcePath, slug: prev.slug });
            }
            continue;
          }
          // Native: projector-owned pages only, including ones an older 1C pass retained. Provenance
          // is the indexed page's own: its recorded flag, or for an entry recorded before provenance
          // was tracked, the marker in its indexed text. An incoming file never vouches for it.
          const owned = prev?.projectorOwned;
          if (src.provenanceClass !== 'native' || !isProjectorPath(sourcePath) || owned === false) continue;
          if (prev?.status === 'active' || prev?.status === 'delete_pending' || prev?.status === 'retained') {
            missingEntries.push({ sourcePath, slug: prev.slug, requireMarker: owned !== true });
          }
        }
        if (missingEntries.length > 0) {
          const delOutcome = await this.#deleteMissingPages(missingEntries, activeSlugs, src, { signal });
          deletedPaths = delOutcome.deletedPaths;
          deletePendingPaths = delOutcome.deletePendingPaths;
          for (const item of missingEntries) {
            if (delOutcome.ownerWrittenPaths.has(item.sourcePath)) provenance.set(item.sourcePath, false);
            else if (item.requireMarker && deletedPaths.has(item.sourcePath)) provenance.set(item.sourcePath, true);
          }
          deletedSlugs = delOutcome.deletedSlugs;
          warnings.push(...delOutcome.warnings);
          if (delOutcome.deleteErrors > 0) {
            complete = false;
            truncatedReason = truncatedReason ?? 'delete_missing_failed';
            warnings.push({ kind: 'delete_missing_failed', pending: deletePendingPaths.size });
          }
        }
      }

      // Persist deterministic per-source reconciliation manifest.
      const nextManifest = reconcileManifest(previousManifest, {
        entries: stagedEntries,
        source: src.id,
        provenanceClass: src.provenanceClass,
        deleteMissing: src.deleteMissing,
        datastoreId: this.datastoreId,
        complete,
        cycleSeenPaths: resumed ? cycleSeenSet : null,
        deletedPaths,
        deletePendingPaths,
        deletesPath: (sourcePath, entry) => followsDeletion(src, sourcePath, entry),
        provenance,
      });
      await writeReconciliationManifest(sourcePaths.manifestDir, nextManifest);

      // Rebuild / prune private projection after ANY complete cycle (full or resumed completion).
      if (complete) {
        const activeStagedPaths = new Set(
          Object.values(nextManifest.entries)
            .filter(entry => entry.status === 'active' && typeof entry.stagedPath === 'string')
            .map(entry => entry.stagedPath),
        );
        await pruneStageTree(stageReal, activeStagedPaths);
      }

      // Update resume cursor strictly for sequential cap truncation (max_files / max_total_bytes / max_elapsed_ms);
      // clear to null once a full or resumed pass reaches the end cleanly, or on non-cap errors like missing_root.
      const isCapTruncated = truncatedReason === 'max_files'
        || truncatedReason === 'max_total_bytes'
        || truncatedReason === 'max_elapsed_ms';
      const priorReceiptCursor = normalizeScanCursor(
        previousReceipt?.resumeCursor ?? previousReceipt?.resumeAfterPath,
        previousReceipt?.resumeAfterKind,
      );
      if (complete) {
        resumeCursor = null;
      } else if (truncatedDuringIndex) {
        if (stagedEntries.length > 0) {
          const lastStaged = stagedEntries[stagedEntries.length - 1];
          resumeCursor = { kind: lastStaged.isCatalogue ? 'catalogue' : 'regular', path: lastStaged.source };
        } else {
          resumeCursor = priorReceiptCursor;
        }
      } else if (isCapTruncated) {
        if (stagedEntries.length > 0) {
          const lastStaged = stagedEntries[stagedEntries.length - 1];
          resumeCursor = { kind: lastStaged.isCatalogue ? 'catalogue' : 'regular', path: lastStaged.source };
        } else {
          resumeCursor = normalizeScanCursor(scan.resumeCursor ?? scan.resumeAfterPath, scan.resumeAfterKind) ?? priorReceiptCursor;
        }
      } else {
        resumeCursor = null;
      }
      const resumeAfterPath = resumeCursor?.path ?? null;
      const resumeAfterKind = resumeCursor?.kind ?? null;

      // NEVER advance completed receipt digest on a partial or truncated run so the next poll
      // immediately resumes and finishes the unindexed tail.
      const lastCompleteDigest = previousReceipt?.complete && typeof previousReceipt.digest === 'string'
        ? previousReceipt.digest
        : (previousReceipt?.lastCompleteDigest ?? null);
      const completedDigest = complete
        ? (resumed
          ? computeCorpusDigest(Object.values(nextManifest.entries).filter(e => e.status === 'active'))
          : scan.digest)
        : null;

      const receipt = {
        digestSchema: CORPUS_DIGEST_SCHEMA,
        digest: completedDigest,
        ...(complete ? {} : {
          partialDigest: scan.digest,
          ...(lastCompleteDigest ? { lastCompleteDigest } : {}),
          ...(resumeCursor ? { cycleSeenPaths: [...cycleSeenSet].sort() } : {}),
        }),
        resumeAfterPath,
        resumeAfterKind,
        resumeCursor,
        indexedAt: new Date().toISOString(),
        files: stagedEntries.length,
        complete,
        partial: !complete,
        ...(truncatedReason ? { truncatedReason } : {}),
        mode: this.mode,
        storageMode: this.mode,
        datastoreId: this.datastoreId,
        source: src.id,
        provenanceClass: src.provenanceClass,
        deleteMissing: src.deleteMissing,
        deletionPolicy: src.deleteMissing ? 'delete-missing' : 'retain-1C',
        ...(src.deleteMissing ? { deletedCount: deletedSlugs.length, deletedSlugs } : {}),
        metrics,
        warnings,
        skipped,
        manifestFile: RECONCILIATION_MANIFEST_FILE,
        native: nativeResult,
      };
      await writeFile(sourcePaths.receiptTmpPath, JSON.stringify(receipt) + '\n', { mode: 0o600 });
      await rename(sourcePaths.receiptTmpPath, sourcePaths.receiptPath);
      return receipt;
    } finally {
      this.#indexingSources.delete(src.id);
    }
  }

  async indexAll({ signal = undefined, limits = undefined, now = () => Date.now() } = {}) {
    const receipts = {};
    for (const src of this.sources) {
      receipts[src.id] = await this.index(null, { signal, limits, now, sourceId: src.id });
    }
    return receipts;
  }

  #collectProtectedNativePaths(persistedNativeDriveRoots = []) {
    const protectedPaths = [
      ...(this.driveRoot ? [this.driveRoot] : []),
      ...this.extraNativeProtected,
      ...persistedNativeDriveRoots,
    ];
    for (const src of this.sources) {
      if (src.provenanceClass === 'native') {
        protectedPaths.push(this.getSourcePaths(src.id).stageDir);
        for (const rt of src.roots) {
          protectedPaths.push(rt.path, dirname(rt.path));
        }
      }
    }
    return [...new Set(protectedPaths.map(p => resolve(p)))];
  }

  async getProtectedNativePaths() {
    const persisted = await this.assertProvenanceBoundaries();
    const matrixStage = persisted.registry?.sources?.[MATRIX_SOURCE_ID]?.stagePath;
    return [
      ...this.#collectProtectedNativePaths(persisted.nativeDriveRoots),
      ...(typeof matrixStage === 'string' && matrixStage ? [resolve(matrixStage)] : []),
      this.paths.gbrainHome,
    ];
  }

  async getProtectedPathsForMatrix({ gdriveStageRoot = null } = {}) {
    const persisted = await this.assertProvenanceBoundaries();
    const out = [
      ...this.#collectProtectedNativePaths(persisted.nativeDriveRoots),
      this.paths.gbrainHome,
      ...(gdriveStageRoot ? [resolve(gdriveStageRoot)] : []),
    ];
    for (const src of this.sources) {
      if (src.id === MATRIX_SOURCE_ID) continue;
      out.push(resolve(this.getSourcePaths(src.id).stageDir));
      for (const rt of src.roots) {
        out.push(resolve(rt.path));
      }
    }
    const registrySources = persisted.registry?.sources;
    if (registrySources && typeof registrySources === 'object') {
      for (const [id, meta] of Object.entries(registrySources)) {
        if (id === MATRIX_SOURCE_ID) continue;
        if (typeof meta?.stagePath === 'string' && meta.stagePath) {
          out.push(resolve(meta.stagePath));
        }
      }
    }
    return [...new Set(out)];
  }

  async #assertSafeExternalStageDir(stageDir, protectedPaths, { create = false } = {}) {
    await assertGdriveStageIsolation(stageDir, {
      nativeDriveRoot: this.driveRoot,
      protectedPaths,
    });
    const resolvedStage = resolve(stageDir);
    let parentReal;
    try {
      const parentStat = await lstat(dirname(resolvedStage));
      if (parentStat.isSymbolicLink() || !parentStat.isDirectory()) {
        throw Error('stage_path_escape_rejected');
      }
      parentReal = await realpath(dirname(resolvedStage));
    } catch (error) {
      if (!create && error?.code === 'ENOENT') return null;
      if (error?.message === 'stage_path_escape_rejected') throw error;
      throw error;
    }
    const stageReal = await assertRealDirectoryUnder(parentReal, join(parentReal, basename(resolvedStage)), {
      create,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    if (!stageReal) return null;
    await assertGdriveStageIsolation(stageReal, {
      nativeDriveRoot: this.driveRoot,
      protectedPaths,
    });
    return stageReal;
  }

  async #verifyExistingGoogleEngineSource(existing, expectedId, persistedBindings, {
    expectedStageReal = null,
    protectedPaths = [],
  } = {}) {
    if (!existing) return;
    // Never adopt or purge another source via display-name collision.
    if (typeof existing.id === 'string' && existing.id !== expectedId) {
      throw Error('provenance_boundary_violation');
    }
    const engineClass = existing.provenanceClass ?? existing.provenance_class ?? null;
    if (engineClass && engineClass !== 'google') {
      throw Error('provenance_boundary_violation');
    }
    const boundClass = persistedBindings.get(expectedId) ?? null;
    if (boundClass && boundClass !== 'google') {
      throw Error('provenance_boundary_violation');
    }
    // Fail closed: an already-existing engine source MUST carry verified Google provenance
    // (either from engine metadata or from a prior trusted Google binding in this serviceRoot).
    if (engineClass !== 'google' && boundClass !== 'google') {
      throw Error('provenance_boundary_violation');
    }
    // Require exact registered local_path from GBrain sources list (never fall back to
    // alternate aliases like path/dir/source_path) matching the expected Google stage path;
    // never adopt or hard-delete an existing engine source with missing or mismatched local_path.
    const registeredPath = existing.local_path ?? null;
    if (typeof registeredPath !== 'string' || !registeredPath.trim()) {
      throw Error('provenance_boundary_violation');
    }
    if (typeof expectedStageReal !== 'string' || !expectedStageReal.trim()) {
      throw Error('provenance_boundary_violation');
    }
    const regLex = resolve(registeredPath);
    const regReal = await resolveExistingRealPath(regLex);
    if (overlapsCanonicalAtumDrive(regLex) || overlapsCanonicalAtumDrive(regReal)) {
      throw Error('provenance_boundary_violation');
    }
    for (const prot of protectedPaths) {
      if (pathsOverlap(regLex, prot) || pathsOverlap(regReal, prot)) {
        throw Error('provenance_boundary_violation');
      }
    }
    const stageLex = resolve(expectedStageReal);
    const stageReal = await resolveExistingRealPath(stageLex);
    const matchesStage = regLex === stageLex || regReal === stageReal || regLex === stageReal || regReal === stageLex;
    if (!matchesStage) {
      throw Error('provenance_boundary_violation');
    }
  }

  async #inspectSourceSlug(sourceId, slug, engine = null, {
    signal = undefined,
    includeDeleted = false,
    failErrorCode = 'native_purge_failed',
    cliSourceId = null,
  } = {}) {
    if (!slug || typeof slug !== 'string') return { state: 'not_found' };
    const getArgs = includeDeleted
      ? { slug, source_id: sourceId, include_deleted: true }
      : { slug, source_id: sourceId };
    let page = null;
    try {
      page = await this.#callEngineTool('get_page', getArgs, engine, { signal, sourceId: cliSourceId });
    } catch (error) {
      if (error?.message === 'native_import_aborted' || signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
        throw Error('native_import_aborted');
      }
      if (isPageNotFoundError(error)) return { state: 'not_found' };
      throw Error(failErrorCode);
    }
    if (!page || typeof page !== 'object' || Array.isArray(page)) {
      throw Error(failErrorCode);
    }
    if (page.isError === true || page.error) {
      const errText = [
        typeof page.error === 'string' ? page.error : JSON.stringify(page.error ?? ''),
        typeof page.message === 'string' ? page.message : '',
      ].filter(Boolean).join(' ');
      if (isPageNotFoundText(errText)) return { state: 'not_found' };
      throw Error(failErrorCode);
    }
    const returnedSourceId = page.source_id ?? page.sourceId ?? page.page?.source_id ?? page.page?.sourceId ?? null;
    if (typeof returnedSourceId !== 'string' || returnedSourceId !== sourceId) {
      // Fail closed: NEVER delete a page whose source_id does not match the target source.
      return { state: 'refused' };
    }
    return { state: 'owned', slug };
  }

  async #deleteSourceSlugChecked(sourceId, slug, engine = null, { signal = undefined, prefetched = null } = {}) {
    if (!slug || typeof slug !== 'string') return { deleted: false, notFound: true };
    const inspection = prefetched ?? await this.#inspectSourceSlug(sourceId, slug, engine, {
      signal,
      failErrorCode: 'native_purge_failed',
    });
    if (inspection.state === 'not_found') return { deleted: false, notFound: true };
    if (inspection.state === 'refused') return { deleted: false, refused: true };
    const delArgs = { slug, force: true, source_id: sourceId };
    let deleteResult;
    try {
      deleteResult = await this.#callEngineTool('delete_page', delArgs, engine, {
        signal,
        timeoutMs: 60_000,
      });
    } catch (error) {
      if (error?.message === 'native_import_aborted' || signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
        throw Error('native_import_aborted');
      }
      if (isPageNotFoundError(error)) return { deleted: false, notFound: true };
      throw Error('native_purge_failed');
    }
    const outcome = classifyDeletePageResponse(deleteResult, slug);
    if (outcome.status === 'deleted') return { deleted: true, slug };
    if (outcome.status === 'not_found') return { deleted: false, notFound: true };
    throw Error('native_purge_failed');
  }

  // Provision the native-provenance `notes` GBrain source idempotently so host-only
  // native note-write OAuth client registration succeeds on fresh deployments without manual setup.
  async ensureNotesSource({ signal = undefined } = {}) {
    this.#assertOwnerLock('stop_native_server_before_index');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_index');
    if (signal?.aborted) throw Error('native_import_aborted');

    const persisted = await this.assertProvenanceBoundaries();
    if (persisted.bindings.get(NATIVE_NOTES_SOURCE) === 'google') {
      throw Error('provenance_boundary_violation');
    }
    const configured = this.sourcesById.get(NATIVE_NOTES_SOURCE);
    if (configured && configured.provenanceClass !== 'native') {
      throw Error('provenance_boundary_violation');
    }

    const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, join(this.paths.root, 'sources'), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    const notesDirReal = await assertRealDirectoryUnder(sourcesRootReal, join(sourcesRootReal, NATIVE_NOTES_SOURCE), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    const stageReal = await assertRealDirectoryUnder(notesDirReal, join(notesDirReal, 'stage'), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });

    const sources = await this.listSources({ signal });
    const existing = sources.find(item => item?.id === NATIVE_NOTES_SOURCE || item?.name === NATIVE_NOTES_SOURCE);
    if (!existing) {
      try {
        await run(this.binary, ['sources', 'add', NATIVE_NOTES_SOURCE, '--path', stageReal, '--no-federated', '--force'], {
          cwd: this.paths.gbrainHome,
          env: this.#env(),
          timeout: 30_000,
          maxBuffer: 4 * 1024 * 1024,
          ...(signal ? { signal } : {}),
        });
      } catch (error) {
        if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
          throw Error('native_import_aborted');
        }
        throw Error('source_registration_failed');
      }
    }
    await this.#persistProvenanceBinding({ id: NATIVE_NOTES_SOURCE, provenanceClass: 'native', roots: [] }, stageReal);
    return {
      sourceId: NATIVE_NOTES_SOURCE,
      stagePath: stageReal,
      created: !existing,
    };
  }

  // Provision the Google-provenance `notes-g` GBrain source idempotently with verified Google
  // provenance metadata & stagePath so both Google-latched note writes AND disconnect/revision
  // purges (`purgeGoogleSources`) succeed end-to-end.
  async ensureGoogleNotesSource({ signal = undefined } = {}) {
    if (!this.lock) throw Error(this.mode === 'postgres' ? 'brain_owner_required' : 'stop_native_server_before_index');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_index');
    if (signal?.aborted) throw Error('native_import_aborted');

    const persisted = await this.assertProvenanceBoundaries();
    if (persisted.bindings.get(GOOGLE_NOTES_SOURCE) === 'native') {
      throw Error('provenance_boundary_violation');
    }
    const configured = this.sourcesById.get(GOOGLE_NOTES_SOURCE);
    if (configured && configured.provenanceClass !== 'google') {
      throw Error('provenance_boundary_violation');
    }
    const protectedPaths = [
      ...this.#collectProtectedNativePaths(persisted.nativeDriveRoots),
      this.paths.gbrainHome,
    ];

    const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, join(this.paths.root, 'sources'), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    const notesGDirReal = await assertRealDirectoryUnder(sourcesRootReal, join(sourcesRootReal, GOOGLE_NOTES_SOURCE), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    const stageReal = await assertRealDirectoryUnder(notesGDirReal, join(notesGDirReal, 'stage'), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    if (overlapsCanonicalAtumDrive(stageReal)) {
      throw Error('provenance_boundary_violation');
    }
    for (const prot of protectedPaths) {
      if (pathsOverlap(stageReal, prot)) {
        throw Error('provenance_boundary_violation');
      }
    }

    const sources = await this.listSources({ signal });
    const existing = sources.find(item => item?.id === GOOGLE_NOTES_SOURCE || item?.name === GOOGLE_NOTES_SOURCE);
    if (existing) {
      await this.#verifyExistingGoogleEngineSource(existing, GOOGLE_NOTES_SOURCE, persisted.bindings, {
        expectedStageReal: stageReal,
        protectedPaths,
      });
    } else {
      try {
        await run(this.binary, ['sources', 'add', GOOGLE_NOTES_SOURCE, '--path', stageReal, '--no-federated', '--force'], {
          cwd: this.paths.gbrainHome,
          env: this.#env(),
          timeout: 30_000,
          maxBuffer: 4 * 1024 * 1024,
          ...(signal ? { signal } : {}),
        });
      } catch (error) {
        if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
          throw Error('native_import_aborted');
        }
        throw Error('source_registration_failed');
      }
    }
    await this.#persistProvenanceBinding({ id: GOOGLE_NOTES_SOURCE, provenanceClass: 'google', roots: [] }, stageReal);
    return {
      sourceId: GOOGLE_NOTES_SOURCE,
      stagePath: stageReal,
      created: !existing,
    };
  }

  // Import an externally-staged Google-class directory (e.g. from GdriveIndexer) into a dedicated
  // google-class GBrain source (`gdrive`), applying upstream deletions and recording active slugs.
  async importStagedGoogleSource({
    sourceId = GDRIVE_SOURCE_ID,
    stageDir,
    activeEntries = [],
    removedEntries = [],
    signal = undefined,
  } = {}) {
    if (!this.lock) throw Error(this.mode === 'postgres' ? 'brain_owner_required' : 'stop_native_server_before_index');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_index');
    if (signal?.aborted) throw Error('native_import_aborted');
    const validatedId = validateSource(sourceId);
    if (RESERVED_NATIVE_SOURCE_IDS.includes(validatedId)) {
      throw Error('provenance_boundary_violation');
    }

    const persisted = await this.assertProvenanceBoundaries();
    if (persisted.bindings.get(validatedId) === 'native') {
      throw Error('provenance_boundary_violation');
    }
    const configured = this.sourcesById.get(validatedId);
    if (configured && configured.provenanceClass !== 'google') {
      throw Error('provenance_boundary_violation');
    }
    const protectedPaths = [
      ...this.#collectProtectedNativePaths(persisted.nativeDriveRoots),
      this.paths.gbrainHome,
    ];
    const stageReal = await this.#assertSafeExternalStageDir(stageDir, protectedPaths, { create: false });
    if (!stageReal) {
      throw Error('stage_path_escape_rejected');
    }

    const googleSrcMeta = { id: validatedId, provenanceClass: 'google', roots: [] };
    const sources = await this.listSources({ signal });
    const existing = sources.find(item => item?.id === validatedId || item?.name === validatedId);
    if (existing) {
      await this.#verifyExistingGoogleEngineSource(existing, validatedId, persisted.bindings, {
        expectedStageReal: stageReal,
        protectedPaths,
      });
    } else {
      try {
        await run(this.binary, ['sources', 'add', validatedId, '--path', stageReal, '--no-federated', '--force'], {
          cwd: this.paths.gbrainHome,
          env: this.#env(),
          timeout: 30_000,
          maxBuffer: 4 * 1024 * 1024,
          ...(signal ? { signal } : {}),
        });
      } catch (error) {
        if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
          throw Error('native_import_aborted');
        }
        throw Error('source_registration_failed');
      }
    }
    await this.#persistProvenanceBinding(googleSrcMeta, stageReal);

    const nativeResult = await this.#runNativeImport(stageReal, { signal, sourceId: validatedId });

    const activeSlugs = new Set(activeEntries.map(entry => entry?.slug).filter(Boolean));
    const slugsToDelete = [];
    for (const item of removedEntries) {
      const slug = typeof item === 'string' ? item : item?.slug;
      if (slug && !activeSlugs.has(slug) && !slugsToDelete.includes(slug)) {
        slugsToDelete.push(slug);
      }
    }

    const deletedSlugs = [];
    if (slugsToDelete.length > 0) {
      if (this.mode === 'postgres') {
        const inspections = await runBounded(
          slugsToDelete,
          PG_SUBPROCESS_CONCURRENCY,
          (slug) => this.#inspectSourceSlug(validatedId, slug, null, {
            signal,
            failErrorCode: 'native_purge_failed',
          }),
        );
        for (let i = 0; i < slugsToDelete.length; i += 1) {
          if (inspections[i].state !== 'owned') continue;
          const outcome = await this.#deleteSourceSlugChecked(validatedId, slugsToDelete[i], null, {
            signal,
            prefetched: inspections[i],
          });
          if (outcome.deleted) deletedSlugs.push(slugsToDelete[i]);
        }
      } else {
        const engine = new GbrainServer({ binary: this.binary, paths: this.paths });
        try {
          await engine.start();
          for (const slug of slugsToDelete) {
            const outcome = await this.#deleteSourceSlugChecked(validatedId, slug, engine, { signal });
            if (outcome.deleted) deletedSlugs.push(slug);
          }
        } finally {
          await engine.stop();
        }
      }
    }

    // Persist active Google slugs under verified non-symlink <serviceRoot>/sources/<sourceId>/reconciliation-manifest.json
    // so fail-closed purge always knows every indexed page in this source.
    const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, join(this.paths.root, 'sources'), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    const metaDirReal = await assertRealDirectoryUnder(sourcesRootReal, join(sourcesRootReal, validatedId), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    const nowIso = new Date().toISOString();
    const manifestEntries = {};
    for (const entry of activeEntries) {
      if (!entry?.slug || !entry?.stagedPath) continue;
      const key = entry.sourcePath ?? entry.stagedPath;
      manifestEntries[key] = {
        sourcePath: key,
        stagedPath: entry.stagedPath,
        slug: entry.slug,
        status: 'active',
        lastSeenAt: nowIso,
      };
    }
    await writeReconciliationManifest(metaDirReal, {
      schema: RECONCILIATION_MANIFEST_SCHEMA,
      source: validatedId,
      provenanceClass: 'google',
      deleteMissing: true,
      datastoreId: this.datastoreId,
      updatedAt: nowIso,
      complete: true,
      entries: manifestEntries,
    });

    return {
      sourceId: validatedId,
      imported: typeof nativeResult.imported === 'number' ? nativeResult.imported : activeEntries.length,
      deletedSlugs,
      native: nativeResult,
    };
  }

  // Fail-closed purge of Google-derived GBrain sources (e.g. `gdrive` and `notes-g`).
  // Refuses touching `default`, `drive-brain`, any native source, or any unbound existing engine source!
  async purgeGoogleSources(sourceIds = GDRIVE_PURGE_SOURCES, {
    stageDir = null,
    signal = undefined,
  } = {}) {
    if (!this.lock) throw Error(this.mode === 'postgres' ? 'brain_owner_required' : 'stop_native_server_before_purge');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_purge');
    if (signal?.aborted) throw Error('native_import_aborted');

    const normalizedIds = [...new Set((Array.isArray(sourceIds) ? sourceIds : GDRIVE_PURGE_SOURCES).map(validateSource))];
    const persisted = await this.assertProvenanceBoundaries();
    const protectedPaths = [
      ...this.#collectProtectedNativePaths(persisted.nativeDriveRoots),
      this.paths.gbrainHome,
    ];
    for (const id of normalizedIds) {
      if (RESERVED_NATIVE_SOURCE_IDS.includes(id) || persisted.bindings.get(id) === 'native') {
        throw Error('provenance_boundary_violation');
      }
      const configured = this.sourcesById.get(id);
      if (configured && configured.provenanceClass !== 'google') {
        throw Error('provenance_boundary_violation');
      }
    }

    // Verify external stageDir containment BEFORE pruning or comparing against engine sources.
    const externalStageReal = stageDir
      ? await this.#assertSafeExternalStageDir(stageDir, protectedPaths, { create: false })
      : null;

    // Verify ALL target sources in the engine carry verified Google provenance AND a matching
    // expected Google stage path BEFORE any destructive action.
    const existingSources = await this.listSources({ signal });
    const existingById = new Map();
    for (const id of normalizedIds) {
      const match = existingSources.find(s => s?.id === id || s?.name === id);
      if (match) {
        const persistedStagePath = persisted.registry?.sources?.[id]?.stagePath;
        const configuredSrc = this.sourcesById.get(id);
        const expectedStageReal = (typeof persistedStagePath === 'string' && persistedStagePath.trim())
          ? persistedStagePath
          : (id === GDRIVE_SOURCE_ID && externalStageReal)
            ? externalStageReal
            : (configuredSrc && configuredSrc.provenanceClass === 'google')
              ? this.getSourcePaths(id).stageDir
              : null;
        await this.#verifyExistingGoogleEngineSource(match, id, persisted.bindings, {
          expectedStageReal,
          protectedPaths,
        });
        existingById.set(id, match);
      }
    }

    const purgedSources = [];
    const deletedSlugsBySource = {};

    const isSourceNotFoundError = (error) => {
      if (error?.code === 4) return true;
      const text = [error?.stderr, error?.stdout, error?.message].filter(Boolean).map(String).join(' ');
      return /\bsource\s+["'][^"']+["']\s+not\s+found\b|\bsource_not_found\b/i.test(text);
    };

    const collectLocalSlugsForSource = async (id) => {
      const slugs = new Set();
      const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, join(this.paths.root, 'sources'), {
        create: false,
        errorCode: 'stage_path_escape_rejected',
      });
      const srcDirReal = sourcesRootReal
        ? await assertRealDirectoryUnder(sourcesRootReal, join(sourcesRootReal, id), {
          create: false,
          errorCode: 'stage_path_escape_rejected',
        })
        : null;
      if (srcDirReal) {
        const manifest = await readReconciliationManifest(srcDirReal);
        if (manifest?.entries && typeof manifest.entries === 'object') {
          for (const entry of Object.values(manifest.entries)) {
            if (typeof entry?.slug === 'string' && entry.slug) slugs.add(entry.slug);
          }
        }
      }
      const engineEntry = existingById.get(id);
      if (engineEntry?.pages && typeof engineEntry.pages === 'object') {
        for (const slug of Object.keys(engineEntry.pages)) {
          if (slug) slugs.add(slug);
        }
      }
      return [...slugs];
    };

    const purgeOneSource = async (id, engine = null) => {
      const localSlugs = await collectLocalSlugsForSource(id);
      const deleted = [];
      let cascadedViaRemove = false;

      if (existingById.has(id)) {
        // Pinned GBrain `sources remove <id> --yes --confirm-destructive` cascade-deletes
        // all pages, chunks, and versions for the verified source in one native operation,
        // eliminating N+1 per-slug subprocess spawns. Fail CLOSED on any error other than
        // true source_not_found — never erase reconciliation/provenance metadata while data remains!
        try {
          await run(this.binary, ['sources', 'remove', id, '--yes', '--confirm-destructive'], {
            cwd: this.paths.gbrainHome,
            env: this.#env(),
            timeout: 30_000,
            maxBuffer: 2 * 1024 * 1024,
            ...(signal ? { signal } : {}),
          });
          cascadedViaRemove = true;
          deleted.push(...localSlugs);
        } catch (error) {
          if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
            throw Error('native_import_aborted');
          }
          if (!isSourceNotFoundError(error)) {
            throw Error('google_source_purge_failed');
          }
        }
      }

      if (!cascadedViaRemove && localSlugs.length > 0) {
        const inspections = engine === null && this.mode === 'postgres'
          ? await runBounded(
            localSlugs,
            PG_SUBPROCESS_CONCURRENCY,
            (slug) => this.#inspectSourceSlug(id, slug, null, {
              signal,
              failErrorCode: 'native_purge_failed',
            }),
          )
          : null;
        for (let i = 0; i < localSlugs.length; i += 1) {
          if (inspections && inspections[i].state !== 'owned') continue;
          const outcome = await this.#deleteSourceSlugChecked(id, localSlugs[i], engine, {
            signal,
            prefetched: inspections ? inspections[i] : null,
          });
          if (outcome.deleted) deleted.push(localSlugs[i]);
        }
      }

      // Only AFTER GBrain hard-removal succeeded, verify the full directory hierarchy with
      // assertRealDirectoryUnder before pruning per-source stage/reconciliation files.
      const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, join(this.paths.root, 'sources'), {
        create: false,
        errorCode: 'stage_path_escape_rejected',
      });
      const srcDirReal = sourcesRootReal
        ? await assertRealDirectoryUnder(sourcesRootReal, join(sourcesRootReal, id), {
          create: false,
          errorCode: 'stage_path_escape_rejected',
        })
        : null;
      if (srcDirReal) {
        for (const sub of ['import', 'stage']) {
          const subStageReal = await assertRealDirectoryUnder(srcDirReal, join(srcDirReal, sub), {
            create: false,
            errorCode: 'stage_path_escape_rejected',
          });
          if (subStageReal) {
            await pruneStageTree(subStageReal, new Set());
          }
        }
        await unlink(join(srcDirReal, RECONCILIATION_MANIFEST_FILE)).catch(() => {});
        await unlink(join(srcDirReal, 'index-status.json')).catch(() => {});
      }
      deletedSlugsBySource[id] = deleted;
      if (existingById.has(id) || deleted.length > 0) {
        purgedSources.push(id);
      }
    };

    if (this.mode === 'postgres') {
      for (const id of normalizedIds) {
        await purgeOneSource(id, null);
      }
    } else {
      const engine = new GbrainServer({ binary: this.binary, paths: this.paths });
      try {
        await engine.start();
        for (const id of normalizedIds) {
          await purgeOneSource(id, engine);
        }
      } finally {
        await engine.stop();
      }
    }

    if (externalStageReal) {
      await pruneStageTree(externalStageReal, new Set());
    }

    return { purgedSources, deletedSlugsBySource };
  }

  async #callEngineTool(method, args, engine = null, { signal = undefined, timeoutMs = 30_000, sourceId = null } = {}) {
    if (signal?.aborted) throw Error('native_import_aborted');
    if (engine) {
      return engine.call(method, args);
    }
    const callArgs = sourceId
      ? ['call', '--source', sourceId, method, JSON.stringify(args)]
      : ['call', method, JSON.stringify(args)];
    try {
      const invocation = this.mode === 'pglite' ? sandboxed(this.binary, callArgs) : { command: this.binary, args: callArgs };
      const { stdout } = await run(invocation.command, invocation.args, {
        cwd: this.paths.gbrainHome,
        env: this.#env(),
        timeout: timeoutMs,
        maxBuffer: 8 * 1024 * 1024,
        ...(signal ? { signal } : {}),
      });
      return parseJsonOutput(stdout);
    } catch (error) {
      if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
        throw Error('native_import_aborted');
      }
      throw error;
    }
  }

  // Pinned GBrain c7a94f6e source-scoped hard-delete (`delete_page` with `purge: true`).
  // Never calls brain-wide `purge_deleted_pages`, which would sweep tombstones across Drive/Google.
  async #purgeMatrixSlugChecked(slug, { signal = undefined, prefetched = null } = {}) {
    if (!slug || typeof slug !== 'string') return { purged: false, notFound: true };
    const inspection = prefetched ?? await this.#inspectSourceSlug(MATRIX_SOURCE_ID, slug, null, {
      signal,
      includeDeleted: true,
      failErrorCode: 'matrix_redaction_purge_failed',
      cliSourceId: MATRIX_SOURCE_ID,
    });
    if (inspection.state === 'not_found') return { purged: false, notFound: true };
    if (inspection.state === 'refused') return { purged: false, refused: true };
    const delArgs = {
      slug,
      source_id: MATRIX_SOURCE_ID,
      force: true,
      purge: true,
      request_id: randomUUID(),
    };
    let deleteResult;
    try {
      deleteResult = await this.#callEngineTool('delete_page', delArgs, null, {
        signal,
        timeoutMs: 60_000,
        sourceId: MATRIX_SOURCE_ID,
      });
    } catch (error) {
      if (error?.message === 'native_import_aborted') throw error;
      if (isPageNotFoundError(error)) return { purged: false, notFound: true };
      throw Error('matrix_redaction_purge_failed');
    }
    const outcome = classifyPurgePageResponse(deleteResult, slug);
    if (outcome.status === 'purged') return { purged: true, slug };
    if (outcome.status === 'not_found') return { purged: false, notFound: true };
    throw Error('matrix_redaction_purge_failed');
  }

  async searchSource(sourceId, query, { limit = 20, signal = undefined } = {}) {
    const validatedId = validateSource(sourceId);
    const args = { query: String(query ?? ''), source_id: validatedId, limit };
    if (this.mode === 'postgres') {
      return this.#callEngineTool('search', args, null, { signal, sourceId: validatedId });
    }
    const engine = new GbrainServer({ binary: this.binary, paths: this.paths });
    try {
      await engine.start();
      return await this.#callEngineTool('search', args, engine, { signal, sourceId: validatedId });
    } finally {
      await engine.stop();
    }
  }

  // Pinned GBrain c7a94f6e `get_versions`: scope via CLI `--source <id>`, NEVER pass `source_id`
  // inside JSON params without `known_as_of`, and strictly require an array response (fail closed
  // on any unrecognized/malformed object — never coerce unknown shapes to empty history!).
  async #readVerifiedPageVersions(sourceId, slug, engine = null, { signal = undefined, limit = 100 } = {}) {
    const args = { slug, include_body: true, limit };
    let res;
    try {
      res = await this.#callEngineTool('get_versions', args, engine, { signal, sourceId });
    } catch (error) {
      if (error?.message === 'native_import_aborted') throw error;
      if (isPageNotFoundError(error)) return [];
      throw Error('matrix_redaction_purge_failed');
    }
    if (!Array.isArray(res)) {
      throw Error('matrix_redaction_purge_failed');
    }
    return res;
  }

  async getPageVersions(sourceId, slug, { signal = undefined, limit = 100 } = {}) {
    const validatedId = validateSource(sourceId);
    if (this.mode === 'postgres') {
      return this.#readVerifiedPageVersions(validatedId, slug, null, { signal, limit });
    }
    const engine = new GbrainServer({ binary: this.binary, paths: this.paths });
    try {
      await engine.start();
      return await this.#readVerifiedPageVersions(validatedId, slug, engine, { signal, limit });
    } finally {
      await engine.stop();
    }
  }

  async #assertSafeMatrixStageDir(stageDir, protectedPaths, { create = false } = {}) {
    await assertMatrixStageIsolation(stageDir, {
      nativeDriveRoot: this.driveRoot,
      protectedPaths,
    });
    const resolvedStage = resolve(stageDir);
    let parentReal;
    try {
      const parentStat = await lstat(dirname(resolvedStage));
      if (parentStat.isSymbolicLink() || !parentStat.isDirectory()) {
        throw Error('stage_path_escape_rejected');
      }
      parentReal = await realpath(dirname(resolvedStage));
    } catch (error) {
      if (!create && error?.code === 'ENOENT') return null;
      if (error?.message === 'stage_path_escape_rejected') throw error;
      throw error;
    }
    const stageReal = await assertRealDirectoryUnder(parentReal, join(parentReal, basename(resolvedStage)), {
      create,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    if (!stageReal) return null;
    await assertMatrixStageIsolation(stageReal, {
      nativeDriveRoot: this.driveRoot,
      protectedPaths,
    });
    return stageReal;
  }

  async #resolvePersistedMatrixStageReal(persisted, protectedPaths) {
    const meta = persisted.registry?.sources?.[MATRIX_SOURCE_ID] ?? null;
    if (
      !meta
      || meta.matrixSource !== true
      || meta.provenanceClass !== 'native'
      || typeof meta.stagePath !== 'string'
      || !meta.stagePath.trim()
    ) {
      return null;
    }
    const lex = resolve(meta.stagePath);
    const real = await resolveExistingRealPath(lex);
    if (overlapsCanonicalAtumDrive(lex) || overlapsCanonicalAtumDrive(real)) {
      throw Error('provenance_boundary_violation');
    }
    for (const prot of protectedPaths) {
      if (pathsOverlap(lex, prot) || pathsOverlap(real, prot)) {
        throw Error('provenance_boundary_violation');
      }
    }
    return real;
  }

  // Sol R1 P1 #4: Require BOTH persisted Matrix provenance binding AND exact matching
  // `existing.local_path` (never trust an engine `matrix_source` flag without persisted provenance!).
  async #verifyExistingMatrixEngineSource(existing, persisted, {
    expectedStageReal = null,
    protectedPaths = [],
  } = {}) {
    if (!existing) return;
    if (typeof existing.id === 'string' && existing.id !== MATRIX_SOURCE_ID) {
      throw Error('provenance_boundary_violation');
    }
    const engineClass = existing.provenanceClass ?? existing.provenance_class ?? null;
    if (engineClass && engineClass !== 'native') {
      throw Error('provenance_boundary_violation');
    }
    const boundClass = persisted.bindings.get(MATRIX_SOURCE_ID) ?? null;
    if (boundClass !== 'native') {
      throw Error('provenance_boundary_violation');
    }
    const persistedStageReal = await this.#resolvePersistedMatrixStageReal(persisted, protectedPaths);
    if (!persistedStageReal) {
      throw Error('provenance_boundary_violation');
    }
    if (typeof expectedStageReal === 'string' && expectedStageReal.trim()) {
      const expectedReal = await resolveExistingRealPath(resolve(expectedStageReal));
      if (expectedReal !== persistedStageReal) {
        throw Error('provenance_boundary_violation');
      }
    }
    const registeredPath = existing.local_path ?? null;
    if (typeof registeredPath !== 'string' || !registeredPath.trim()) {
      throw Error('provenance_boundary_violation');
    }
    const regLex = resolve(registeredPath);
    const regReal = await resolveExistingRealPath(regLex);
    if (overlapsCanonicalAtumDrive(regLex) || overlapsCanonicalAtumDrive(regReal)) {
      throw Error('provenance_boundary_violation');
    }
    for (const prot of protectedPaths) {
      if (pathsOverlap(regLex, prot) || pathsOverlap(regReal, prot)) {
        throw Error('provenance_boundary_violation');
      }
    }
    if (regReal !== persistedStageReal) {
      throw Error('provenance_boundary_violation');
    }
  }

  // Sol R2 P1 #6: Crash-durably record & fsync persisted Matrix stage ownership BEFORE
  // writing ANY staged Matrix Markdown file on the first batch, so an interrupted first
  // batch leaves a provably Matrix-owned stage that Forget can cleanly remove.
  async ensureMatrixStageOwnership(stageDir, { signal = undefined } = {}) {
    this.#assertMatrixLock('stop_native_server_before_index');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_index');
    if (signal?.aborted) throw Error('native_import_aborted');

    const persisted = await this.assertProvenanceBoundaries();
    if (persisted.bindings.get(MATRIX_SOURCE_ID) === 'google') {
      throw Error('provenance_boundary_violation');
    }
    const configured = this.sourcesById.get(MATRIX_SOURCE_ID);
    if (configured && configured.provenanceClass !== 'native') {
      throw Error('provenance_boundary_violation');
    }
    const protectedPaths = await this.getProtectedPathsForMatrix();
    const stageReal = await this.#assertSafeMatrixStageDir(stageDir, protectedPaths, { create: true });
    if (!stageReal) {
      throw Error('stage_path_escape_rejected');
    }
    const existingPersistedStage = await this.#resolvePersistedMatrixStageReal(persisted, protectedPaths);
    if (existingPersistedStage && existingPersistedStage !== stageReal) {
      throw Error('provenance_boundary_violation');
    }
    // Sol R3 P1 #4: Check engine sources BEFORE recording ownership so first-batch ingest
    // can never claim an existing unowned `matrix` source (or pre-populated unowned dir).
    const sources = await this.listSources({ signal });
    const existingEngine = sources.find(item => item?.id === MATRIX_SOURCE_ID || item?.name === MATRIX_SOURCE_ID);
    if (existingEngine) {
      await this.#verifyExistingMatrixEngineSource(existingEngine, persisted, {
        expectedStageReal: stageReal,
        protectedPaths,
      });
    } else if (!existingPersistedStage) {
      const entries = await readdir(stageReal);
      if (entries.length > 0) {
        throw Error('provenance_boundary_violation');
      }
    }
    await this.#persistProvenanceBinding(
      { id: MATRIX_SOURCE_ID, provenanceClass: 'native', roots: [] },
      stageReal,
      { matrixSource: true },
    );
    return stageReal;
  }

  // REQ-AGENT-INCOGNITO-01 §4.3 + T1.8: Strict prefix listing of `source: 'matrix'` pages.
  // Fails closed on malformed or truncated listings so an incomplete/errored list can NEVER
  // attest an empty room prefix.
  async #listMatrixPagesStrict(rooms, engine, { signal } = {}) {
    const slugs = new Set();
    const incomplete = { ok: false, truncated: true, slugs: [] };
    // Pinned GBrain returns a bare array on the CLI. MCP also caps responses at
    // 100, and the stdio adapter unwraps content without pagination metadata.
    const limit = 100;
    const prefixes = [...new Set(rooms.flatMap(r => roomSlugPrefixes(r.roomId, r.roomKind)))];
    const concurrency = (!engine && this.mode === 'postgres') ? PG_SUBPROCESS_CONCURRENCY : 1;
    try {
      const perPrefix = await runBounded(prefixes, concurrency, async (slug_prefix) => {
        const seen = new Set();
        for (let offset = 0; ; offset += limit) {
          const listed = await this.#callEngineTool('list_pages', {
            source_id: MATRIX_SOURCE_ID, slug_prefix, include_deleted: true, limit, offset,
          }, engine, { signal, sourceId: MATRIX_SOURCE_ID });
          const items = Array.isArray(listed) ? listed : listed?.pages;
          if (!Array.isArray(items) || listed.isError || listed.error || items.length > limit
            || listed.has_more || listed.truncated || listed.next_cursor || listed.next
            || listed._meta?.pagination?.has_more || listed._meta?.pagination?.next) return null;
          for (const item of items) {
            if (typeof item?.slug !== 'string' || !item.slug.trim()
              || (item.source_id ?? item.sourceId) !== MATRIX_SOURCE_ID || seen.has(item.slug)) return null;
            seen.add(item.slug);
          }
          if (items.length < limit) break;
        }
        return seen;
      });
      for (const seen of perPrefix) {
        if (!seen) return incomplete;
        for (const slug of seen) slugs.add(slug);
      }
      return { ok: true, truncated: false, slugs: [...slugs].sort() };
    } catch (error) {
      if (error?.message === 'native_import_aborted') throw error;
      return incomplete;
    }
  }

  // Import externally-staged Matrix room-window Markdown pages into `source: 'matrix'`
  // (provenanceClass: 'native', non-federated, zero LLM/embeddings) while source-scoped
  // hard-purging redacted/suppressed pages via pinned `delete_page({ purge: true })`,
  // strictly verifying empty `get_versions` history, and verifying empty post-purge
  // room prefix listings (`purgeRoomPrefixes`) before claiming `purgeVerified`.
  async importStagedMatrixSource({
    stageDir,
    activeEntries = [],
    redactedSlugs = [],
    removedSlugs = [],
    purgeRoomPrefixes = [],
    signal = undefined,
  } = {}) {
    this.#assertMatrixLock('stop_native_server_before_index');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_index');
    if (signal?.aborted) throw Error('native_import_aborted');

    const persisted = await this.assertProvenanceBoundaries();
    if (persisted.bindings.get(MATRIX_SOURCE_ID) === 'google') {
      throw Error('provenance_boundary_violation');
    }
    const configured = this.sourcesById.get(MATRIX_SOURCE_ID);
    if (configured && configured.provenanceClass !== 'native') {
      throw Error('provenance_boundary_violation');
    }

    const protectedPaths = await this.getProtectedPathsForMatrix();
    const stageReal = await this.#assertSafeMatrixStageDir(stageDir, protectedPaths, { create: false });
    if (!stageReal) {
      throw Error('stage_path_escape_rejected');
    }

    const matrixSrcMeta = { id: MATRIX_SOURCE_ID, provenanceClass: 'native', roots: [] };
    const sources = await this.listSources({ signal });
    const existing = sources.find(item => item?.id === MATRIX_SOURCE_ID || item?.name === MATRIX_SOURCE_ID);
    if (existing) {
      await this.#verifyExistingMatrixEngineSource(existing, persisted, {
        expectedStageReal: stageReal,
        protectedPaths,
      });
    } else {
      try {
        await run(this.binary, ['sources', 'add', MATRIX_SOURCE_ID, '--path', stageReal, '--no-federated', '--force'], {
          cwd: this.paths.gbrainHome,
          env: this.#env(),
          timeout: 30_000,
          maxBuffer: 4 * 1024 * 1024,
          ...(signal ? { signal } : {}),
        });
      } catch (error) {
        if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
          throw Error('native_import_aborted');
        }
        throw Error('source_registration_failed');
      }
    }
    await this.#persistProvenanceBinding(matrixSrcMeta, stageReal, { matrixSource: true });

    const normalizedPurgeRooms = Array.isArray(purgeRoomPrefixes)
      ? purgeRoomPrefixes.filter(r => r && typeof r.roomId === 'string' && r.roomId.length > 0)
      : [];

    // Source-scoped hard-purge of redacted & suppressed pages INCLUDING version history
    // using pinned GBrain c7a94f6e `delete_page({ purge: true })` + strict `get_versions` array check
    // + pre/post room-prefix listing discovery & verification (REQ-AGENT-INCOGNITO-01 §4.3, T1.8).
    const slugsToPurgeSet = new Set([
      ...(Array.isArray(redactedSlugs) ? redactedSlugs : []),
      ...(Array.isArray(removedSlugs) ? removedSlugs : []),
    ].filter(s => typeof s === 'string' && s.length > 0));

    if (normalizedPurgeRooms.length > 0 && existing?.pages && typeof existing.pages === 'object') {
      for (const slug of Object.keys(existing.pages)) {
        if (normalizedPurgeRooms.some(r => matchesRoomSlugPrefix(slug, r.roomId, r.roomKind))) {
          slugsToPurgeSet.add(slug);
        }
      }
    }

    const purgedHistorySlugs = [];
    const purgedSlugsByRoom = new Map(normalizedPurgeRooms.map(r => [r.roomId, new Set()]));
    const roomPurges = {};

    // Both engines use the trusted CLI. PGLite is offline under our owner lock, and
    // --source matrix scopes get_versions as well as the CLI-only hard delete.
    if (slugsToPurgeSet.size > 0 || normalizedPurgeRooms.length > 0) {
      if (normalizedPurgeRooms.length > 0) {
        const preList = await this.#listMatrixPagesStrict(normalizedPurgeRooms, null, { signal });
        if (!preList.ok) {
          throw Error('matrix_redaction_purge_failed');
        }
        for (const slug of preList.slugs) {
          for (const roomMeta of normalizedPurgeRooms) {
            if (matchesRoomSlugPrefix(slug, roomMeta.roomId, roomMeta.roomKind)) {
              slugsToPurgeSet.add(slug);
            }
          }
        }
      }
      const slugsToPurgeHistory = [...slugsToPurgeSet];
      const concurrency = this.mode === 'postgres' ? PG_SUBPROCESS_CONCURRENCY : 1;
      // Two-phase fail-closed purge: verify ALL target slugs belong to `matrix` via bounded-parallel
      // `get_page` before executing ANY destructive `delete_page({ purge: true })`.
      const inspections = await runBounded(
        slugsToPurgeHistory,
        concurrency,
        (slug) => this.#inspectSourceSlug(MATRIX_SOURCE_ID, slug, null, {
          signal,
          includeDeleted: true,
          failErrorCode: 'matrix_redaction_purge_failed',
          cliSourceId: MATRIX_SOURCE_ID,
        }),
      );
      if (inspections.some(item => item.state === 'refused')) {
        throw Error('provenance_boundary_violation');
      }
      for (let i = 0; i < slugsToPurgeHistory.length; i += 1) {
        if (inspections[i].state !== 'owned') continue;
        const slug = slugsToPurgeHistory[i];
        const outcome = await this.#purgeMatrixSlugChecked(slug, { signal, prefetched: inspections[i] });
        if (outcome.refused) {
          throw Error('provenance_boundary_violation');
        }
        if (outcome.purged) {
          purgedHistorySlugs.push(slug);
          for (const roomMeta of normalizedPurgeRooms) {
            if (matchesRoomSlugPrefix(slug, roomMeta.roomId, roomMeta.roomKind)) {
              purgedSlugsByRoom.get(roomMeta.roomId)?.add(slug);
            }
          }
        }
      }
      // Fail-closed verification: pinned `get_versions` MUST return an empty array (or page_not_found).
      await runBounded(
        slugsToPurgeHistory,
        concurrency,
        async (slug) => {
          const versions = await this.#readVerifiedPageVersions(MATRIX_SOURCE_ID, slug, null, { signal });
          if (versions.length > 0) {
            throw Error('matrix_redaction_purge_failed');
          }
        },
      );
    }

    const runPostPurgePrefixVerification = async (engine = null) => {
      if (normalizedPurgeRooms.length === 0) return;
      const postList = await this.#listMatrixPagesStrict(normalizedPurgeRooms, engine, { signal });
      for (const roomMeta of normalizedPurgeRooms) {
        const purgedSlugs = [...(purgedSlugsByRoom.get(roomMeta.roomId) ?? [])].sort();
        if (!postList.ok) {
          roomPurges[roomMeta.roomId] = {
            roomId: roomMeta.roomId,
            purgeVerified: false,
            listingError: true,
            truncated: postList.truncated,
            purgedSlugs,
            remainingSlugs: postList.slugs.filter(s => matchesRoomSlugPrefix(s, roomMeta.roomId, roomMeta.roomKind)),
          };
          continue;
        }
        const remainingSlugs = postList.slugs
          .filter(slug => matchesRoomSlugPrefix(slug, roomMeta.roomId, roomMeta.roomKind))
          .sort();
        roomPurges[roomMeta.roomId] = {
          roomId: roomMeta.roomId,
          purgeVerified: remainingSlugs.length === 0,
          listingError: false,
          truncated: false,
          purgedSlugs,
          remainingSlugs,
        };
      }
    };

    let nativeResult;
    if (activeEntries.length > 0) {
      try {
        nativeResult = await this.#runNativeImport(stageReal, {
          signal, sourceId: MATRIX_SOURCE_ID, matrixEntries: activeEntries,
        });
      } catch (error) {
        if (error && Array.isArray(error.purgedContentPaths) && error.purgedContentPaths.length > 0) {
          error.purgedHistorySlugs = [...purgedHistorySlugs];
          error.purgedSlugsByRoom = Object.fromEntries(
            [...purgedSlugsByRoom.entries()].map(([roomId, set]) => [roomId, [...set].sort()]),
          );
        }
        throw error;
      }
    } else {
      nativeResult = { status: 'success', imported: 0, skipped: 0, errors: 0 };
    }

    if (normalizedPurgeRooms.length > 0) {
      if (this.mode === 'postgres') {
        await runPostPurgePrefixVerification(null);
      } else {
        const engine = new GbrainServer({ binary: this.binary, paths: this.paths });
        try {
          await engine.start();
          await runPostPurgePrefixVerification(engine);
        } finally {
          await engine.stop();
        }
      }
    }

    // Record active Matrix slugs in <serviceRoot>/sources/matrix/reconciliation-manifest.json
    // so terminal Forget purge always knows every indexed page in `matrix`.
    const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, join(this.paths.root, 'sources'), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    const metaDirReal = await assertRealDirectoryUnder(sourcesRootReal, join(sourcesRootReal, MATRIX_SOURCE_ID), {
      create: true,
      mode: 0o700,
      errorCode: 'stage_path_escape_rejected',
    });
    const nowIso = new Date().toISOString();
    const manifestEntries = {};
    for (const entry of activeEntries) {
      if (!entry?.slug || !entry?.stagedPath) continue;
      const key = entry.sourcePath ?? entry.stagedPath;
      manifestEntries[key] = {
        sourcePath: key,
        stagedPath: entry.stagedPath,
        slug: entry.slug,
        status: 'active',
        lastSeenAt: nowIso,
      };
    }
    await writeReconciliationManifest(metaDirReal, {
      schema: RECONCILIATION_MANIFEST_SCHEMA,
      source: MATRIX_SOURCE_ID,
      provenanceClass: 'native',
      deleteMissing: true,
      datastoreId: this.datastoreId,
      updatedAt: nowIso,
      complete: true,
      entries: manifestEntries,
    });

    return {
      sourceId: MATRIX_SOURCE_ID,
      imported: typeof nativeResult.imported === 'number' ? nativeResult.imported : activeEntries.length,
      purgedHistorySlugs,
      roomPurges,
      native: nativeResult,
    };
  }

  // Astra P0 Amendment #5 + Sol R1 P1 #4: terminal Forget purge of ONLY `source: 'matrix'`.
  // Requires persisted Matrix provenance binding proving exact canonical ownership of the stage
  // directory AND matching engine `local_path` BEFORE both `sources remove` and any recursive
  // stage cleanup. Uses source-scoped `delete_page({ purge: true })` (never brain-wide purge)
  // + `sources remove matrix --yes --confirm-destructive`, NEVER touching Drive or Google.
  async purgeMatrixSource({
    stageDir = null,
    signal = undefined,
  } = {}) {
    this.#assertMatrixLock('stop_native_server_before_purge');
    if (this.mode === 'pglite' && this.child) throw Error('stop_native_server_before_purge');
    if (signal?.aborted) throw Error('native_import_aborted');

    const persisted = await this.assertProvenanceBoundaries();
    if (persisted.bindings.get(MATRIX_SOURCE_ID) === 'google') {
      throw Error('provenance_boundary_violation');
    }
    const protectedPaths = await this.getProtectedPathsForMatrix();
    const persistedStageReal = await this.#resolvePersistedMatrixStageReal(persisted, protectedPaths);

    let verifiedExternalStageReal = null;
    if (stageDir) {
      const candidateStageReal = await this.#assertSafeMatrixStageDir(stageDir, protectedPaths, { create: false });
      if (candidateStageReal) {
        // Sol R1 P1 #4: NEVER recursively prune a supplied directory unless persisted Matrix
        // provenance proves Matrix owns that EXACT canonical realpath directory!
        if (!persistedStageReal || candidateStageReal !== persistedStageReal) {
          throw Error('provenance_boundary_violation');
        }
        verifiedExternalStageReal = candidateStageReal;
      }
    }

    const existingSources = await this.listSources({ signal });
    const match = existingSources.find(s => s?.id === MATRIX_SOURCE_ID || s?.name === MATRIX_SOURCE_ID) ?? null;
    if (match) {
      await this.#verifyExistingMatrixEngineSource(match, persisted, {
        expectedStageReal: verifiedExternalStageReal ?? persistedStageReal,
        protectedPaths,
      });
    }

    const isSourceNotFoundError = (error) => {
      if (error?.code === 4) return true;
      const text = [error?.stderr, error?.stdout, error?.message].filter(Boolean).map(String).join(' ');
      return /\bsource\s+["'][^"']+["']\s+not\s+found\b|\bsource_not_found\b/i.test(text);
    };

    const collectLocalMatrixSlugs = async () => {
      const slugs = new Set();
      const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, join(this.paths.root, 'sources'), {
        create: false,
        errorCode: 'stage_path_escape_rejected',
      });
      const srcDirReal = sourcesRootReal
        ? await assertRealDirectoryUnder(sourcesRootReal, join(sourcesRootReal, MATRIX_SOURCE_ID), {
          create: false,
          errorCode: 'stage_path_escape_rejected',
        })
        : null;
      if (srcDirReal) {
        const manifest = await readReconciliationManifest(srcDirReal);
        if (manifest?.entries && typeof manifest.entries === 'object') {
          for (const entry of Object.values(manifest.entries)) {
            if (typeof entry?.slug === 'string' && entry.slug) slugs.add(entry.slug);
          }
        }
      }
      if (match?.pages && typeof match.pages === 'object') {
        for (const slug of Object.keys(match.pages)) {
          if (slug) slugs.add(slug);
        }
      }
      return [...slugs];
    };

    const localSlugs = await collectLocalMatrixSlugs();
    const deletedSlugs = [];
    let cascadedViaRemove = false;

    if (this.mode === 'postgres' && match) {
      // In PG17 mode, `sources remove matrix --yes --confirm-destructive` natively cascade-deletes
      // all Matrix pages, chunks, and versions in one transaction after provenance verification above.
      try {
        await run(this.binary, ['sources', 'remove', MATRIX_SOURCE_ID, '--yes', '--confirm-destructive'], {
          cwd: this.paths.gbrainHome,
          env: this.#env(),
          timeout: 30_000,
          maxBuffer: 2 * 1024 * 1024,
          ...(signal ? { signal } : {}),
        });
        cascadedViaRemove = true;
        deletedSlugs.push(...localSlugs);
      } catch (error) {
        if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
          throw Error('native_import_aborted');
        }
        if (!isSourceNotFoundError(error)) {
          throw Error('matrix_source_purge_failed');
        }
      }
    }

    if (!cascadedViaRemove) {
      const concurrency = this.mode === 'postgres' ? PG_SUBPROCESS_CONCURRENCY : 1;
      const inspections = await runBounded(
        localSlugs,
        concurrency,
        (slug) => this.#inspectSourceSlug(MATRIX_SOURCE_ID, slug, null, {
          signal,
          includeDeleted: true,
          failErrorCode: 'matrix_redaction_purge_failed',
          cliSourceId: MATRIX_SOURCE_ID,
        }),
      );
      if (inspections.some(item => item.state === 'refused')) {
        throw Error('provenance_boundary_violation');
      }
      for (let i = 0; i < localSlugs.length; i += 1) {
        if (inspections[i].state !== 'owned') continue;
        const slug = localSlugs[i];
        const outcome = await this.#purgeMatrixSlugChecked(slug, { signal, prefetched: inspections[i] });
        if (outcome.refused) throw Error('provenance_boundary_violation');
        if (outcome.purged) deletedSlugs.push(slug);
      }
      if (match) {
        try {
          await run(this.binary, ['sources', 'remove', MATRIX_SOURCE_ID, '--yes', '--confirm-destructive'], {
            cwd: this.paths.gbrainHome,
            env: this.#env(),
            timeout: 30_000,
            maxBuffer: 2 * 1024 * 1024,
            ...(signal ? { signal } : {}),
          });
        } catch (error) {
          if (signal?.aborted || error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
            throw Error('native_import_aborted');
          }
          if (!isSourceNotFoundError(error)) {
            throw Error('matrix_source_purge_failed');
          }
        }
      }
    }

    // Only AFTER GBrain hard-removal succeeded, prune verified Matrix-owned stage & metadata.
    const sourcesRootReal = await assertRealDirectoryUnder(this.paths.root, join(this.paths.root, 'sources'), {
      create: false,
      errorCode: 'stage_path_escape_rejected',
    });
    const srcDirReal = sourcesRootReal
      ? await assertRealDirectoryUnder(sourcesRootReal, join(sourcesRootReal, MATRIX_SOURCE_ID), {
        create: false,
        errorCode: 'stage_path_escape_rejected',
      })
      : null;
    if (srcDirReal) {
      const srcStageReal = await assertRealDirectoryUnder(srcDirReal, join(srcDirReal, 'import'), {
        create: false,
        errorCode: 'stage_path_escape_rejected',
      });
      if (srcStageReal && persistedStageReal && srcStageReal === persistedStageReal) {
        await pruneStageTree(srcStageReal, new Set());
      }
      await unlink(join(srcDirReal, RECONCILIATION_MANIFEST_FILE)).catch(() => {});
      await unlink(join(srcDirReal, 'index-status.json')).catch(() => {});
    }
    if (verifiedExternalStageReal) {
      await pruneStageTree(verifiedExternalStageReal, new Set());
    }

    return {
      purged: Boolean(match || deletedSlugs.length > 0 || verifiedExternalStageReal),
      sourceId: MATRIX_SOURCE_ID,
      deletedSlugs,
    };
  }

  // Native OAuth/MCP HTTP listener; no custom network server or authorization.
  start({ port, publicUrl, bootstrapToken }) {
    if (!this.lock || this.#lockRole !== 'owner' || this.child) throw Error('brain_owner_required');
    if (!Number.isInteger(port) || port < 1024 || port > 65535 || !/^[A-Za-z0-9_-]{64,}$/.test(bootstrapToken ?? '')) {
      throw Error('private_server_config_required');
    }
    const url = new URL(publicUrl);
    if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) {
      throw Error('https_endpoint_required');
    }
    this.port = port;
    this.running = true;
    const child = spawn(this.binary, ['serve', '--http', '--bind', '127.0.0.1', '--port', String(port), '--public-url', url.href, '--suppress-bootstrap-token'], {
      cwd: this.paths.gbrainHome,
      env: this.#env({ GBRAIN_ADMIN_BOOTSTRAP_TOKEN: bootstrapToken }),
      stdio: ['ignore', 'ignore', 'ignore'], // Never forward native auth/data logs.
    });
    this.child = child;
    this.exited = new Promise(resolveExit => {
      const done = (code) => {
        if (this.child === child) this.running = false;
        resolveExit(code);
      };
      child.once('exit', code => done(code));
      child.once('error', () => done(-1));
    });
    return this.child;
  }

  async checkHealth({ port = this.port, timeoutMs = 2_000 } = {}) {
    if (!this.child || !this.running || !Number.isInteger(port)) return false;
    try {
      const res = await fetch(`http://127.0.0.1:${port}/health`, {
        signal: AbortSignal.timeout(timeoutMs),
      });
      return res.status === 200;
    } catch {
      // Loopback listener may still be booting or DB health check failed.
      return false;
    }
  }

  async waitForReady({ port = this.port, timeoutMs = 30_000, intervalMs = 150, signal = undefined } = {}) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      if (signal?.aborted) return false;
      if (!this.child || !this.running) throw Error('native_brain_server_exited');
      if (await this.checkHealth({ port, timeoutMs: Math.min(2_000, Math.max(200, deadline - Date.now())) })) {
        return true;
      }
      await new Promise(resolveWait => setTimeout(resolveWait, intervalMs));
    }
    throw Error('native_brain_server_unready');
  }

  async stop({ forceKillAfterMs = 15_000 } = {}) {
    if (!this.child) return { terminated: true, hadChild: false, pid: null };
    const child = this.child;
    const pid = child.pid ?? null;
    this.running = false;
    child.kill('SIGTERM');
    const timer = setTimeout(() => {
      try { child.kill('SIGKILL'); } catch { /* already exited */ }
    }, forceKillAfterMs);
    timer.unref?.();
    await this.exited;
    clearTimeout(timer);
    // 'error' (including a failed kill) also resolves exited. It is not proof of exit.
    if (pid && child.exitCode === null && child.signalCode === null) {
      return { terminated: false, hadChild: true, pid };
    }
    if (this.child === child) {
      this.child = null;
      this.port = null;
    }
    return { terminated: true, hadChild: true, pid };
  }

  async close() {
    await this.stop();
    await this.#secondaryLock?.release();
    this.#secondaryLock = null;
    await this.lock?.release();
    this.lock = null;
    this.#lockRole = null;
  }
}
