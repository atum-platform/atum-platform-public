// Matrix 0259 memory control: crash-durable tombstone + single-shot pull-on-ingest/purge
// + native GBrain OAuth client revocation. No persistent LISTEN socket or hot-path HTTP proxy.
// Native Drive, Google, and Notes sources are never gated or touched by Matrix 0259 state.
import { randomUUID } from 'node:crypto';
import { chmod, mkdir, open, readFile, realpath, rename, unlink } from 'node:fs/promises';
import { basename, dirname, join, resolve } from 'node:path';
import { overlapsCanonicalAtumDrive, resolveExistingRealPath } from './_helpers.mjs';
import { DEFAULT_CONTROL_QUERY_TIMEOUT_MS, PostgresMemoryControl, principalId } from './privacy.mjs';
import { assertRealDirectoryUnder, pathsOverlap } from './projection.mjs';

export { overlapsCanonicalAtumDrive, resolveExistingRealPath };

export const MATRIX_CONTROL_STATE_SCHEMA = 'atum.drive-brain.matrix-control/1';
export const MATRIX_CONTROL_STATE_FILE = 'matrix-control-state.json';
export const MATRIX_SOURCE_ID = 'matrix';
export const DEFAULT_REFRESH_TIMEOUT_MS = 5_000;
export const PROTECTED_NON_MATRIX_SOURCES = Object.freeze([
  'default',
  'drive',
  'drive-brain',
  'gdrive',
  'notes-g',
]);

const VALID_STATES = new Set(['on', 'off', 'forgotten', 'unavailable']);
const VALID_REMOTE_STATES = new Set(['on', 'off', 'forgotten']);

export class MatrixControlError extends Error {
  constructor(code, detail = null) {
    super(code);
    this.name = 'MatrixControlError';
    this.code = code;
    if (detail !== null) this.detail = detail;
  }
}

async function assertStateDirIsolated(stateDir, { nativeDriveRoot = null, protectedPaths = [] } = {}) {
  if (typeof stateDir !== 'string' || !stateDir || /[\x00-\x1f\x7f]/.test(stateDir)) {
    throw new MatrixControlError('stage_path_escape_rejected');
  }
  const lex = resolve(stateDir);
  const real = await resolveExistingRealPath(lex);
  if (overlapsCanonicalAtumDrive(lex) || overlapsCanonicalAtumDrive(real)) {
    throw new MatrixControlError('provenance_boundary_violation');
  }
  const protList = [
    ...(nativeDriveRoot ? [nativeDriveRoot] : []),
    ...(Array.isArray(protectedPaths) ? protectedPaths : []),
  ].filter(p => typeof p === 'string' && p.length > 0);
  for (const raw of protList) {
    const pLex = resolve(raw);
    const pReal = await resolveExistingRealPath(pLex);
    if (pathsOverlap(lex, pLex) || pathsOverlap(lex, pReal) || pathsOverlap(real, pLex) || pathsOverlap(real, pReal)) {
      throw new MatrixControlError('provenance_boundary_violation');
    }
  }
}

// Strict directory fsync: NEVER swallow errors so a Forget tombstone cannot proceed
// without crash-durable directory entry persistence.
export async function syncDirectoryStrict(dirPath, { openImpl = open } = {}) {
  let dirHandle = null;
  try {
    dirHandle = await openImpl(dirPath, 'r');
    await dirHandle.sync();
  } finally {
    await dirHandle?.close().catch(() => {});
  }
}

export async function ensureDirectoryDurable(targetDir, { mode = 0o700, syncDir = syncDirectoryStrict } = {}) {
  const resolved = resolve(targetDir);
  const missing = [];
  let probe = resolved;
  while (true) {
    try {
      await realpath(probe);
      break;
    } catch (error) {
      if (error?.code !== 'ENOENT') throw error;
      const parent = dirname(probe);
      if (parent === probe) break;
      missing.push(probe);
      probe = parent;
    }
  }
  if (missing.length === 0) return resolved;
  missing.reverse();
  for (const dir of missing) {
    await mkdir(dir, { mode });
    await chmod(dir, mode);
    await syncDir(dir);
    await syncDir(dirname(dir));
  }
  return resolved;
}

export async function writeJsonAtomicDurable(filePath, data, {
  syncDir = syncDirectoryStrict,
  syncParentDir = false,
} = {}) {
  const dir = dirname(filePath);
  await ensureDirectoryDurable(dir, { mode: 0o700, syncDir });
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
  await syncDir(dir);
  if (syncParentDir) {
    const parentDir = dirname(dir);
    if (parentDir !== dir) await syncDir(parentDir);
  }
}

async function ensureStateDirReal(stateDir, { create = true, syncDir = syncDirectoryStrict } = {}) {
  const resolved = resolve(stateDir);
  const parent = dirname(resolved);
  if (create) await ensureDirectoryDurable(parent, { mode: 0o700, syncDir });
  let parentReal;
  try {
    parentReal = await realpath(parent);
  } catch (error) {
    if (!create && error?.code === 'ENOENT') return null;
    throw error;
  }
  const dirReal = await assertRealDirectoryUnder(parentReal, join(parentReal, basename(resolved)), {
    create,
    mode: 0o700,
    errorCode: 'stage_path_escape_rejected',
  });
  if (create && dirReal) {
    await syncDir(dirReal);
    await syncDir(parentReal);
  }
  return dirReal;
}

export function validateOwnerUuid(value) {
  try {
    return principalId(value);
  } catch {
    throw new MatrixControlError('invalid_principal');
  }
}

// Native GBrain OAuth client revocation for `source: 'matrix'` when 0259 transitions to
// `off` or `forgotten`. Never revokes Drive, Google, or Notes clients.
export async function revokeMatrixOAuthClients({
  baseUrl,
  bootstrapToken,
  source = MATRIX_SOURCE_ID,
  fetchImpl = fetch,
  timeoutMs = DEFAULT_REFRESH_TIMEOUT_MS,
  signal = undefined,
} = {}) {
  if (source !== MATRIX_SOURCE_ID || PROTECTED_NON_MATRIX_SOURCES.includes(source)) {
    throw new MatrixControlError('provenance_boundary_violation');
  }
  if (typeof baseUrl !== 'string' || !baseUrl || typeof bootstrapToken !== 'string' || !bootstrapToken.trim()) {
    throw new MatrixControlError('control_unavailable', 'admin_credentials_missing');
  }
  const rootUrl = baseUrl.replace(/\/+$/u, '');
  const reqSignal = () => (signal
    ? AbortSignal.any([signal, AbortSignal.timeout(timeoutMs)])
    : AbortSignal.timeout(timeoutMs));

  let loginRes;
  try {
    loginRes = await fetchImpl(`${rootUrl}/admin/login`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ token: bootstrapToken.trim() }),
      redirect: 'error',
      signal: reqSignal(),
    });
  } catch {
    throw new MatrixControlError('control_unavailable', 'admin_login_failed');
  }
  if (!loginRes.ok) {
    throw new MatrixControlError('control_unavailable', 'admin_login_failed');
  }
  const cookies = loginRes.headers.getSetCookie?.() ?? [loginRes.headers.get('set-cookie') ?? ''];
  const cookie = cookies.map(value => value.split(';')[0].trim()).find(value => /^gbrain_admin=[^;\s]+$/u.test(value));
  if (!cookie) throw new MatrixControlError('control_unavailable', 'admin_login_failed');
  const authHeaders = { cookie };

  let listRes;
  try {
    listRes = await fetchImpl(`${rootUrl}/admin/api/clients`, {
      method: 'GET',
      headers: authHeaders,
      redirect: 'error',
      signal: reqSignal(),
    });
  } catch {
    throw new MatrixControlError('control_unavailable', 'admin_clients_failed');
  }
  if (!listRes.ok) {
    throw new MatrixControlError('control_unavailable', 'admin_clients_failed');
  }
  const listBody = await listRes.json().catch(() => null);
  const clients = Array.isArray(listBody)
    ? listBody
    : (Array.isArray(listBody?.clients) ? listBody.clients : null);
  if (!Array.isArray(clients)) {
    throw new MatrixControlError('control_unavailable', 'admin_clients_invalid');
  }

  const revokedClientIds = [];
  for (const client of clients) {
    if (!client || typeof client !== 'object' || Array.isArray(client)) {
      throw new MatrixControlError('control_unavailable', 'admin_clients_invalid');
    }
    const grant = client.grant ?? client;
    if (client.status === 'revoked' || client.revoked_at || grant.revoked === true || client.revoked === true) continue;
    // v0.60.843.0 lists {client_id, status, grant: {clientId, sourceId, federatedRead}}.
    // Legacy broad Drive grants belong to BrainClients' downgrade, never this revoker.
    if ((grant.sourceId ?? grant.source ?? grant.source_id) !== source) continue;
    const cid = client.client_id ?? client.clientId ?? client.id;
    if (typeof cid !== 'string' || !cid || (grant.clientId !== undefined && grant.clientId !== cid)) {
      throw new MatrixControlError('control_unavailable', 'admin_clients_invalid');
    }
    let revokeRes;
    try {
      revokeRes = await fetchImpl(`${rootUrl}/admin/api/revoke-client`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', ...authHeaders },
        body: JSON.stringify({ clientId: cid }),
        redirect: 'error',
        signal: reqSignal(),
      });
    } catch {
      throw new MatrixControlError('control_unavailable', 'admin_revoke_failed');
    }
    if (!revokeRes.ok || (await revokeRes.json().catch(() => null))?.revoked !== true) {
      throw new MatrixControlError('control_unavailable', 'admin_revoke_failed');
    }
    revokedClientIds.push(cid);
  }
  return { revokedClientIds, inspected: clients.length };
}

export class MatrixMemoryControl {
  #owner;
  #sourceId;
  #stateDir;
  #statePath;
  #nativeDriveRoot;
  #protectedPaths;
  #control;
  #ownsControl;
  #onForget;
  #onRevokeClient;
  #refreshTimeoutMs;
  #syncDir;
  #now;
  #ingestAbort = new AbortController();
  #pending = Promise.resolve();
  #opened = false;
  #closed = false;
  #state;

  constructor({
    owner,
    stateDir,
    sourceId = MATRIX_SOURCE_ID,
    control = null,
    databaseUrl = null,
    nativeDriveRoot = null,
    protectedPaths = [],
    onForget = null,
    onRevokeClient = null,
    refreshTimeoutMs = DEFAULT_REFRESH_TIMEOUT_MS,
    queryTimeoutMs = undefined,
    syncDir = syncDirectoryStrict,
    now = () => Date.now(),
  }) {
    this.#owner = validateOwnerUuid(owner);
    if (sourceId !== MATRIX_SOURCE_ID || PROTECTED_NON_MATRIX_SOURCES.includes(sourceId)) {
      throw new MatrixControlError('provenance_boundary_violation');
    }
    if (typeof stateDir !== 'string' || !stateDir || /[\x00-\x1f\x7f]/.test(stateDir)) {
      throw new MatrixControlError('stage_path_escape_rejected');
    }
    if (!Number.isSafeInteger(refreshTimeoutMs) || refreshTimeoutMs < 10 || refreshTimeoutMs > 60_000) {
      throw new MatrixControlError('control_unavailable', 'invalid_refresh_timeout');
    }
    const effectiveQueryTimeoutMs = queryTimeoutMs === undefined
      ? Math.min(DEFAULT_CONTROL_QUERY_TIMEOUT_MS, refreshTimeoutMs)
      : queryTimeoutMs;
    if (!Number.isSafeInteger(effectiveQueryTimeoutMs) || effectiveQueryTimeoutMs < 1 || effectiveQueryTimeoutMs > 60_000) {
      throw new MatrixControlError('control_unavailable', 'invalid_query_timeout');
    }
    if (typeof syncDir !== 'function') {
      throw new MatrixControlError('control_unavailable', 'invalid_sync_dir');
    }
    this.#sourceId = sourceId;
    this.#stateDir = resolve(stateDir);
    this.#statePath = join(this.#stateDir, MATRIX_CONTROL_STATE_FILE);
    this.#nativeDriveRoot = nativeDriveRoot ? resolve(nativeDriveRoot) : null;
    this.#protectedPaths = Array.isArray(protectedPaths) ? protectedPaths.map(p => resolve(p)) : [];
    this.#refreshTimeoutMs = refreshTimeoutMs;
    if (control) {
      if (typeof control.read !== 'function') {
        throw new MatrixControlError('control_unavailable', 'invalid_control_port');
      }
      this.#control = control;
      this.#ownsControl = false;
    } else if (typeof databaseUrl === 'string' && databaseUrl.length > 0) {
      this.#control = new PostgresMemoryControl({ databaseUrl, queryTimeoutMs: effectiveQueryTimeoutMs });
      this.#ownsControl = true;
    } else {
      this.#control = null;
      this.#ownsControl = false;
    }
    this.#onForget = typeof onForget === 'function' ? onForget : null;
    this.#onRevokeClient = typeof onRevokeClient === 'function' ? onRevokeClient : null;
    this.#syncDir = syncDir;
    this.#now = now;
    this.#state = {
      owner: this.#owner,
      sourceId: this.#sourceId,
      state: 'unavailable',
      revision: null,
      updatedAt: null,
      terminalForgotten: false,
      withdrawalId: null,
      forgottenAt: null,
      purgedAt: null,
      purgePending: false,
      lastPurgeError: null,
    };
  }

  get owner() { return this.#owner; }
  get sourceId() { return this.#sourceId; }
  get statePath() { return this.#statePath; }
  getState() { return { ...this.#state }; }
  activeIngestSignal() { return this.#ingestAbort.signal; }
  async waitForPending() { await this.#pending; }

  #abortIngest() {
    if (!this.#ingestAbort.signal.aborted) this.#ingestAbort.abort();
  }

  #resetIngestSignal() {
    if (this.#ingestAbort.signal.aborted) this.#ingestAbort = new AbortController();
  }

  #serialize(fn) {
    const next = this.#pending.then(fn, fn);
    this.#pending = next.catch(() => {});
    return next;
  }

  #withDeadline(workFn, detail = 'refresh_timeout') {
    let timer = null;
    const timeoutPromise = new Promise((_, reject) => {
      timer = setTimeout(() => {
        const err = new MatrixControlError('control_unavailable', detail);
        err.timedOut = true;
        reject(err);
      }, this.#refreshTimeoutMs);
      timer.unref?.();
    });
    let work;
    try {
      work = Promise.resolve().then(workFn);
    } catch (error) {
      clearTimeout(timer);
      return Promise.reject(error);
    }
    work.catch(() => {});
    return Promise.race([work, timeoutPromise]).finally(() => {
      if (timer !== null) clearTimeout(timer);
    });
  }

  async #readRemoteBounded() {
    const fn = typeof this.#control.readGate === 'function'
      ? () => this.#control.readGate(this.#owner)
      : () => this.#control.read(this.#owner);
    return this.#withDeadline(fn, 'refresh_timeout');
  }

  async #readPersistedTombstone() {
    await assertStateDirIsolated(this.#stateDir, {
      nativeDriveRoot: this.#nativeDriveRoot,
      protectedPaths: this.#protectedPaths,
    });
    const dirReal = await ensureStateDirReal(this.#stateDir, { create: false });
    if (!dirReal) return null;
    let raw;
    try {
      raw = await readFile(join(dirReal, MATRIX_CONTROL_STATE_FILE), 'utf8');
    } catch (error) {
      if (error?.code === 'ENOENT') return null;
      throw error;
    }
    let parsed;
    try { parsed = JSON.parse(raw); } catch { throw new MatrixControlError('control_unavailable', 'corrupt_control_state'); }
    if (!parsed || typeof parsed !== 'object' || parsed.schema !== MATRIX_CONTROL_STATE_SCHEMA) {
      throw new MatrixControlError('control_unavailable', 'corrupt_control_state');
    }
    if (parsed.owner !== this.#owner) throw new MatrixControlError('account_mismatch');
    if (parsed.sourceId && parsed.sourceId !== this.#sourceId) {
      throw new MatrixControlError('provenance_boundary_violation');
    }
    if (!VALID_STATES.has(parsed.state)) {
      throw new MatrixControlError('control_unavailable', 'corrupt_control_state');
    }
    return parsed;
  }

  async #persistState() {
    await assertStateDirIsolated(this.#stateDir, {
      nativeDriveRoot: this.#nativeDriveRoot,
      protectedPaths: this.#protectedPaths,
    });
    const dirReal = await ensureStateDirReal(this.#stateDir, { create: true, syncDir: this.#syncDir });
    const payload = {
      schema: MATRIX_CONTROL_STATE_SCHEMA,
      owner: this.#owner,
      sourceId: this.#sourceId,
      state: this.#state.state,
      revision: this.#state.revision,
      updatedAt: this.#state.updatedAt,
      terminalForgotten: this.#state.terminalForgotten,
      withdrawalId: this.#state.withdrawalId,
      forgottenAt: this.#state.forgottenAt,
      purgedAt: this.#state.purgedAt,
      purgePending: this.#state.purgePending,
      ...(this.#state.lastPurgeError ? { lastPurgeError: this.#state.lastPurgeError } : {}),
    };
    await writeJsonAtomicDurable(join(dirReal, MATRIX_CONTROL_STATE_FILE), payload, {
      syncDir: this.#syncDir,
      syncParentDir: true,
    });
  }

  async #revokeClients(reason, signal) {
    if (!this.#onRevokeClient) return;
    await this.#onRevokeClient({ owner: this.#owner, sourceId: this.#sourceId, reason, signal });
  }

  async #enterTerminalForgotten({ revision = null, withdrawalId = null, forgottenAt = null, signal = undefined } = {}) {
    const nowIso = new Date(this.#now()).toISOString();
    this.#abortIngest();
    this.#state.state = 'forgotten';
    this.#state.terminalForgotten = true;
    if (Number.isSafeInteger(revision) && (this.#state.revision === null || revision >= this.#state.revision)) {
      this.#state.revision = revision;
    }
    if (withdrawalId && !this.#state.withdrawalId) this.#state.withdrawalId = withdrawalId;
    if (Number.isSafeInteger(forgottenAt) && this.#state.forgottenAt === null) this.#state.forgottenAt = forgottenAt;
    this.#state.updatedAt = nowIso;
    if (!this.#state.purgedAt) this.#state.purgePending = true;
    // Crash-durable tombstone MUST fsync BEFORE destructive purge so a crash mid-purge
    // can never resurrect Matrix across restarts or DB restores.
    await this.#persistState();

    const revoked = await this.#revokeClients('forgotten', signal).then(() => true, () => false);

    if (!this.#state.purgedAt && this.#onForget) {
      try {
        await this.#onForget({
          owner: this.#owner,
          sourceId: this.#sourceId,
          revision: this.#state.revision,
          withdrawalId: this.#state.withdrawalId,
          forgottenAt: this.#state.forgottenAt,
          signal,
        });
        this.#state.purgedAt = new Date(this.#now()).toISOString();
        this.#state.purgePending = false;
        this.#state.lastPurgeError = null;
        await this.#persistState();
      } catch (error) {
        this.#state.purgePending = true;
        this.#state.lastPurgeError = typeof error?.code === 'string'
          ? error.code
          : (typeof error?.message === 'string' ? error.message : 'matrix_purge_failed');
        await this.#persistState();
        throw error;
      }
    }
    if (!revoked) throw new MatrixControlError('control_unavailable', 'admin_revoke_failed');
    return this.getState();
  }

  async open({ signal = undefined } = {}) {
    if (this.#closed) throw new MatrixControlError('control_unavailable', 'control_closed');
    if (this.#opened) return this.getState();
    const persisted = await this.#readPersistedTombstone();
    if (this.#closed) throw new MatrixControlError('control_unavailable', 'control_closed');
    if (persisted) {
      if (Number.isSafeInteger(persisted.revision) && persisted.revision >= 1) {
        this.#state.revision = persisted.revision;
      }
      if (persisted.terminalForgotten === true || persisted.state === 'forgotten') {
        this.#state.state = 'forgotten';
        this.#state.terminalForgotten = true;
        this.#state.withdrawalId = persisted.withdrawalId ?? null;
        this.#state.forgottenAt = persisted.forgottenAt ?? null;
        this.#state.purgedAt = persisted.purgedAt ?? null;
        this.#state.purgePending = !persisted.purgedAt;
        this.#state.updatedAt = persisted.updatedAt ?? new Date(this.#now()).toISOString();
        this.#abortIngest();
        this.#opened = true;
        if (!this.#state.purgedAt && this.#onForget) {
          return this.#enterTerminalForgotten({
            revision: this.#state.revision,
            withdrawalId: this.#state.withdrawalId,
            forgottenAt: this.#state.forgottenAt,
            signal,
          });
        }
        await this.#revokeClients('forgotten', signal);
        return this.getState();
      }
    }
    if (!this.#control) {
      this.#opened = true;
      this.#state.state = 'unavailable';
      this.#abortIngest();
      throw new MatrixControlError('control_unavailable');
    }
    if (typeof this.#control.open === 'function') {
      try {
        await this.#withDeadline(() => this.#control.open(), 'open_timeout');
      } catch {
        this.#state.state = 'unavailable';
        this.#abortIngest();
        throw new MatrixControlError('control_unavailable');
      }
    }
    this.#opened = true;
    return this.refresh({ signal });
  }

  #failClosed(code = 'control_unavailable') {
    this.#state.state = 'unavailable';
    this.#abortIngest();
    throw new MatrixControlError(code);
  }

  #validateRemote(remote) {
    if (typeof remote !== 'object' || Array.isArray(remote)) this.#failClosed('control_unavailable');
    if (remote.owner !== undefined && remote.owner !== this.#owner) this.#failClosed('account_mismatch');
    if (!VALID_REMOTE_STATES.has(remote.state) || !Number.isSafeInteger(remote.revision) || remote.revision < 1) {
      this.#failClosed('control_unavailable');
    }
    if (this.#state.revision !== null && remote.revision < this.#state.revision) {
      this.#failClosed('stale_control_revision');
    }
  }

  async #refreshUnlocked({ signal = undefined } = {}) {
    if (this.#closed) throw new MatrixControlError('control_unavailable', 'control_closed');
    if (this.#state.terminalForgotten) {
      this.#abortIngest();
      this.#state.state = 'forgotten';
      if (!this.#state.purgedAt && this.#onForget) {
        return this.#enterTerminalForgotten({
          revision: this.#state.revision,
          withdrawalId: this.#state.withdrawalId,
          forgottenAt: this.#state.forgottenAt,
          signal,
        });
      }
      return this.getState();
    }
    if (!this.#control) this.#failClosed();
    let remote;
    try { remote = await this.#readRemoteBounded(); } catch { this.#failClosed(); }
    const nowIso = new Date(this.#now()).toISOString();
    if (remote === null || remote === undefined) {
      this.#state.state = 'off';
      this.#state.updatedAt = nowIso;
      this.#abortIngest();
      await this.#persistState();
      await this.#revokeClients('off', signal);
      return this.getState();
    }
    this.#validateRemote(remote);
    const persisted = await this.#readPersistedTombstone();
    if (persisted && (persisted.terminalForgotten === true || persisted.state === 'forgotten')) {
      this.#state.terminalForgotten = true;
      this.#state.purgedAt = persisted.purgedAt ?? this.#state.purgedAt;
      return this.#enterTerminalForgotten({
        revision: Math.max(this.#state.revision ?? 0, persisted.revision ?? 0, remote.revision),
        withdrawalId: persisted.withdrawalId ?? remote.withdrawalId ?? null,
        forgottenAt: persisted.forgottenAt ?? remote.forgottenAt ?? null,
        signal,
      });
    }
    if (remote.state === 'forgotten') {
      return this.#enterTerminalForgotten({
        revision: remote.revision,
        withdrawalId: remote.withdrawalId ?? null,
        forgottenAt: remote.forgottenAt ?? null,
        signal,
      });
    }
    this.#state.revision = remote.revision;
    this.#state.updatedAt = nowIso;
    if (remote.state === 'off') {
      this.#state.state = 'off';
      this.#abortIngest();
      await this.#persistState();
      await this.#revokeClients('off', signal);
      return this.getState();
    }
    this.#state.state = 'on';
    this.#resetIngestSignal();
    await this.#persistState();
    return this.getState();
  }

  refresh({ signal = undefined } = {}) {
    return this.#serialize(() => this.#refreshUnlocked({ signal }));
  }

  async setState(action, { signal = undefined } = {}) {
    if (!['on', 'off', 'forget'].includes(action)) {
      throw new MatrixControlError('control_unavailable', 'invalid_action');
    }
    if (this.#state.terminalForgotten && action === 'on') throw new MatrixControlError('memory_forgotten');
    if (!this.#control || typeof this.#control.set !== 'function') throw new MatrixControlError('control_unavailable');
    return this.#serialize(async () => {
      if (this.#state.terminalForgotten && action === 'on') throw new MatrixControlError('memory_forgotten');
      let acknowledged;
      try {
        acknowledged = await this.#withDeadline(() => this.#control.set(this.#owner, action), 'refresh_timeout');
      } catch {
        this.#failClosed();
      }
      if (action === 'forget' && acknowledged?.owner === this.#owner && acknowledged.state === 'forgotten'
        && Number.isSafeInteger(acknowledged.revision) && acknowledged.revision >= (this.#state.revision ?? 1)) {
        return this.#enterTerminalForgotten({ ...acknowledged, signal });
      }
      return this.#refreshUnlocked({ signal });
    });
  }

  // Non-deadlocking single-shot revision check for callers holding a write mutex (MatrixBrainIndexer.applyBatch).
  async verifyActiveWithoutBlockingForget({ owner = this.#owner, expectedRevision = null } = {}) {
    this.assertMatrixAllowed({ owner, expectedRevision });
    if (!this.#control) this.#failClosed();
    let remote;
    try { remote = await this.#readRemoteBounded(); } catch { this.#failClosed(); }
    if (!remote || typeof remote !== 'object' || Array.isArray(remote)) {
      this.#state.state = 'off';
      this.#abortIngest();
      throw new MatrixControlError('memory_off');
    }
    if (remote.owner !== undefined && remote.owner !== this.#owner) this.#failClosed('account_mismatch');
    if (remote.state === 'forgotten') {
      this.#abortIngest();
      this.#state.state = 'forgotten';
      this.#state.terminalForgotten = true;
      void this.#serialize(() => this.#enterTerminalForgotten(remote)).catch(() => {});
      throw new MatrixControlError('memory_forgotten');
    }
    if (remote.state !== 'on') {
      this.#state.state = 'off';
      this.#abortIngest();
      await this.#persistState();
      await this.#revokeClients('off');
      throw new MatrixControlError('memory_off');
    }
    this.#validateRemote(remote);
    if (expectedRevision !== null && remote.revision !== expectedRevision) {
      this.#abortIngest();
      throw new MatrixControlError('stale_control_revision');
    }
    this.#state.revision = remote.revision;
    this.#state.updatedAt = new Date(this.#now()).toISOString();
    return this.assertMatrixAllowed({ owner, expectedRevision });
  }

  assertMatrixAllowed({ owner = this.#owner, expectedRevision = null } = {}) {
    if (owner !== this.#owner) throw new MatrixControlError('account_mismatch');
    if (this.#state.terminalForgotten || this.#state.state === 'forgotten') {
      throw new MatrixControlError('memory_forgotten');
    }
    if (this.#state.state === 'off') throw new MatrixControlError('memory_off');
    if (this.#closed || !this.#opened || this.#state.state !== 'on' || !Number.isSafeInteger(this.#state.revision)) {
      throw new MatrixControlError('control_unavailable');
    }
    if (expectedRevision !== null && this.#state.revision !== expectedRevision) {
      throw new MatrixControlError('stale_control_revision');
    }
    return {
      allowed: true,
      owner: this.#owner,
      sourceId: this.#sourceId,
      state: 'on',
      revision: this.#state.revision,
    };
  }

  assertSourceAllowed(sourceId, options = {}) {
    if (sourceId !== this.#sourceId) return { allowed: true, gated: false, sourceId };
    return { ...this.assertMatrixAllowed(options), gated: true };
  }

  isMatrixAllowed(options = {}) {
    try {
      this.assertMatrixAllowed(options);
      return true;
    } catch {
      return false;
    }
  }

  getGrantedSources(nativeSources = ['drive-brain'], options = {}) {
    const base = [...new Set(Array.isArray(nativeSources) ? nativeSources.filter(s => s && s !== this.#sourceId) : [])];
    if (this.isMatrixAllowed(options)) base.push(this.#sourceId);
    return base;
  }

  async close() {
    this.#closed = true;
    this.#abortIngest();
    if (this.#ownsControl && this.#control && typeof this.#control.close === 'function') {
      await this.#withDeadline(() => this.#control.close(), 'close_timeout').catch(() => {});
    }
    await this.#pending.catch(() => {});
  }
}
