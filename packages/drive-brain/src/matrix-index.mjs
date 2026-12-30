// Account PG17 Brain `matrix` source writer & hard-delete redaction/suppression history purge
// (REQ-GBRAIN-LIVE-01 G4 Part 1, Astra P0 Amendment #5, Owner Decision #2).
// Adopts matrixEnvelope / matrixSuppression / ROOM_KINDS from ./matrix-ingest.mjs and
// enforces strict isolation from native Drive and Google Drive stage/sources.
import { lstat, readdir, readFile, realpath, unlink } from 'node:fs/promises';
import { basename, dirname, join, resolve } from 'node:path';
import {
  ROOM_KINDS,
  matrixEnvelope,
  matrixSuppression,
} from './matrix-ingest.mjs';
import { violations } from '../../local-brain/src/contract.mjs';
import {
  MATRIX_SOURCE_ID,
  MatrixControlError,
  PROTECTED_NON_MATRIX_SOURCES,
  ensureDirectoryDurable,
  overlapsCanonicalAtumDrive,
  resolveExistingRealPath,
  syncDirectoryStrict,
  validateOwnerUuid,
  writeJsonAtomicDurable,
} from './control.mjs';
import {
  assertRealDirectoryUnder,
  deriveSlug,
  hashSha256,
  pathsOverlap,
  pruneStageTree,
  slugifySegment,
  validateRelativePath,
  writeStagedFileContained,
} from './projection.mjs';

export const MATRIX_STATE_SCHEMA = 'atum.drive-brain.matrix-state/1';
export const MATRIX_STATE_FILE = 'matrix-index-state.json';
export const MATRIX_PROVENANCE_TAG = 'native-matrix.v1';
export const DEFAULT_MATRIX_WINDOW_MAX_MESSAGES = 100;
export const MATRIX_ROOM_KINDS = ROOM_KINDS;
const MAX_PURGED_CONTENT_RECOVERY_ATTEMPTS = 8;

function normalizeProjectionRevision(value) {
  return Number.isSafeInteger(value) && value >= 0 ? value : 0;
}

const SOURCE_KIND_TO_ROOM_KIND = Object.freeze({
  assistant_chat: 'agent',
  app_exchange: 'app',
  human_group: 'group',
  human_dm: 'person',
});

export async function assertMatrixStageIsolation(stageRoot, {
  stateDir = null,
  nativeDriveRoot = null,
  gdriveStageRoot = null,
  protectedPaths = [],
} = {}) {
  if (typeof stageRoot !== 'string' || !stageRoot || /[\x00-\x1f\x7f]/.test(stageRoot)) {
    throw Error('stage_path_escape_rejected');
  }
  const candidates = [stageRoot, ...(stateDir ? [stateDir] : [])];
  const protectedList = [
    ...(nativeDriveRoot ? [nativeDriveRoot] : []),
    ...(gdriveStageRoot ? [gdriveStageRoot] : []),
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

function isGoogleMarkedEvent(event) {
  if (!event || typeof event !== 'object' || Array.isArray(event)) return false;
  const content = event.content && typeof event.content === 'object' ? event.content : {};
  const marks = [
    content['io.atum.provenance'],
    content['m.new_content'] && typeof content['m.new_content'] === 'object'
      ? content['m.new_content']['io.atum.provenance']
      : undefined,
  ];
  return marks.some(mark => mark && typeof mark === 'object' && mark.google === true);
}

function sanitizeHeaderValue(value, fallback = 'unknown') {
  const cleaned = String(value ?? '').replace(/[\r\n\x00-\x1f\x7f]/g, ' ').trim();
  return cleaned || fallback;
}

function sanitizeMessageText(value) {
  return String(value ?? '')
    .replace(/\u0000/g, '')
    .replace(/\r\n/g, '\n')
    .replace(/\r/g, '\n')
    .trim();
}

export function roomDirKey(roomId) {
  const shortHash = hashSha256(roomId).slice(0, 12);
  const rawBase = slugifySegment(String(roomId).replace(/^!/, '').split(':')[0] ?? 'room') || 'room';
  const safeBase = rawBase.slice(0, 32).replace(/^-|-$/g, '') || 'room';
  return `${safeBase}-${shortHash}`;
}

export function roomSlugPrefixes(roomId, roomKind = null) {
  const key = roomDirKey(roomId);
  const kinds = new Set([...(typeof roomKind === 'string' && roomKind ? [roomKind] : []), ...Object.keys(ROOM_KINDS)]);
  return [...kinds].map(kind => `matrix/${kind}/${key}`);
}

export function matchesRoomSlugPrefix(slug, roomId, roomKind = null) {
  if (typeof slug !== 'string' || !slug) return false;
  const normalized = slug.trim().replace(/\\/g, '/').replace(/^\/+/, '').toLowerCase();
  for (const prefix of roomSlugPrefixes(roomId, roomKind)) {
    if (normalized === prefix || normalized.startsWith(`${prefix}/`)) return true;
  }
  return false;
}

async function listRemainingStageArtifactsForRoom(stageRoot, roomId, roomKind = null) {
  if (!stageRoot) return [];
  const key = roomDirKey(roomId);
  const kinds = new Set([...(typeof roomKind === 'string' && roomKind ? [roomKind] : []), ...Object.keys(ROOM_KINDS)]);
  const found = [];
  const walk = async (dir, relBase) => {
    let entries;
    try {
      entries = await readdir(dir, { withFileTypes: true });
    } catch (error) {
      if (error?.code === 'ENOENT') return;
      throw error;
    }
    for (const entry of entries) {
      const rel = `${relBase}/${entry.name}`;
      const full = join(dir, entry.name);
      if (entry.isDirectory()) {
        await walk(full, rel);
      } else {
        found.push(rel);
      }
    }
  };
  for (const kind of kinds) {
    const relBase = `Matrix/${kind}/${key}`;
    await walk(join(stageRoot, 'Matrix', kind, key), relBase);
  }
  return found.sort();
}

function formatWindowPage({
  roomId,
  roomKind,
  roomLabel,
  agentPrincipal,
  windowNumber,
  projectionRevision = 0,
  messages,
}) {
  const safeRoomId = sanitizeHeaderValue(roomId);
  const safeRoomKind = sanitizeHeaderValue(roomKind);
  const safeRoomLabel = sanitizeHeaderValue(roomLabel || roomId);
  const safeProjectionRevision = normalizeProjectionRevision(projectionRevision);
  const headerLines = [
    `Source: Matrix/${safeRoomKind}/${safeRoomId}`,
    `Source-ID: ${MATRIX_SOURCE_ID}`,
    `Room-ID: ${safeRoomId}`,
    `Room-Kind: ${safeRoomKind}`,
    `Room-Name: ${safeRoomLabel}`,
    ...(agentPrincipal ? [`Agent-Principal: ${sanitizeHeaderValue(agentPrincipal)}`] : []),
    `Window: ${windowNumber}`,
    ...(safeProjectionRevision > 0 ? [`Projection-Revision: ${safeProjectionRevision}`] : []),
    `Provenance: ${MATRIX_PROVENANCE_TAG}`,
  ];

  const lines = [
    ...headerLines,
    '',
    `# Matrix Chat: ${safeRoomLabel} (${safeRoomKind})`,
    '',
  ];

  for (const msg of messages) {
    const iso = new Date(msg.eventTime).toISOString();
    const authorLabel = sanitizeHeaderValue(msg.authorKind, 'human');
    const sender = sanitizeHeaderValue(msg.sender, 'unknown');
    const eventId = sanitizeHeaderValue(msg.latestEventId, 'unknown');
    const text = sanitizeMessageText(msg.text).replace(/\n/g, '\n  ');
    lines.push(`- [${iso}] ${authorLabel} (${sender}) [event:${eventId}]: ${text}`);
  }
  lines.push('');
  return lines.join('\n');
}

function buildRoomWindows(room, windowMaxMessages) {
  const liveMessages = Object.values(room.messages ?? {})
    .filter(msg => msg && !msg.redacted && typeof msg.text === 'string' && msg.text.length > 0)
    .sort((a, b) => {
      if (a.eventTime !== b.eventTime) return a.eventTime - b.eventTime;
      if (a.revision !== b.revision) return a.revision - b.revision;
      return a.logicalId < b.logicalId ? -1 : a.logicalId > b.logicalId ? 1 : 0;
    });

  if (room.suppressed || liveMessages.length === 0) {
    return [];
  }

  const folder = `Matrix/${room.roomKind}/${roomDirKey(room.roomId)}`;
  const windows = [];
  for (let i = 0; i < liveMessages.length; i += windowMaxMessages) {
    const windowNumber = Math.floor(i / windowMaxMessages) + 1;
    const chunk = liveMessages.slice(i, i + windowMaxMessages);
    const stagedPath = `${folder}/window-${String(windowNumber).padStart(4, '0')}.md`;
    if (!validateRelativePath(stagedPath)) {
      throw Error('stage_path_escape_rejected');
    }
    const slug = deriveSlug(stagedPath);
    const content = formatWindowPage({
      roomId: room.roomId,
      roomKind: room.roomKind,
      roomLabel: room.roomLabel,
      agentPrincipal: room.agentPrincipal,
      windowNumber,
      projectionRevision: normalizeProjectionRevision(room.projectionRevision),
      messages: chunk,
    });
    windows.push({
      stagedPath,
      sourcePath: `Matrix/${room.roomKind}/${room.roomId}/window-${windowNumber}`,
      slug,
      content,
      messageCount: chunk.length,
    });
  }
  return windows;
}

export class MatrixBrainIndexer {
  #owner;
  #sourceId;
  #stageRoot;
  #stateDir;
  #statePath;
  #nativeDriveRoot;
  #gdriveStageRoot;
  #protectedPaths;
  #control;
  #gbrain;
  #optedOutRooms;
  #windowMaxMessages;
  #now;
  #syncDir;
  #writeChain = Promise.resolve();

  constructor({
    owner,
    stageRoot,
    stateDir = null,
    sourceId = MATRIX_SOURCE_ID,
    nativeDriveRoot = null,
    gdriveStageRoot = null,
    protectedPaths = [],
    control,
    gbrain = null,
    optedOutRooms = null,
    windowMaxMessages = DEFAULT_MATRIX_WINDOW_MAX_MESSAGES,
    syncDir = syncDirectoryStrict,
    now = () => Date.now(),
  }) {
    this.#owner = validateOwnerUuid(owner);
    if (sourceId !== MATRIX_SOURCE_ID || PROTECTED_NON_MATRIX_SOURCES.includes(sourceId)) {
      throw Error('provenance_boundary_violation');
    }
    if (!stageRoot || typeof stageRoot !== 'string') {
      throw Error('stage_path_escape_rejected');
    }
    if (!control || typeof control.assertMatrixAllowed !== 'function') {
      throw new MatrixControlError('control_unavailable');
    }
    if (control.owner && control.owner !== this.#owner) {
      throw new MatrixControlError('account_mismatch');
    }
    if (!Number.isSafeInteger(windowMaxMessages) || windowMaxMessages < 1 || windowMaxMessages > 5_000) {
      throw Error('invalid_index_limits');
    }
    this.#sourceId = sourceId;
    this.#stageRoot = resolve(stageRoot);
    this.#stateDir = resolve(stateDir ?? join(dirname(this.#stageRoot), `${basename(this.#stageRoot)}-state`));
    this.#statePath = join(this.#stateDir, MATRIX_STATE_FILE);
    this.#nativeDriveRoot = nativeDriveRoot ? resolve(nativeDriveRoot) : null;
    this.#gdriveStageRoot = gdriveStageRoot ? resolve(gdriveStageRoot) : null;
    this.#protectedPaths = Array.isArray(protectedPaths) ? protectedPaths.map(p => resolve(p)) : [];
    this.#control = control;
    this.#gbrain = gbrain;
    this.#optedOutRooms = optedOutRooms;
    this.#windowMaxMessages = windowMaxMessages;
    this.#syncDir = syncDir;
    this.#now = now;
  }

  #serializeWrite(fn) {
    const next = this.#writeChain.then(fn, fn);
    this.#writeChain = next.catch(() => {});
    return next;
  }

  get owner() { return this.#owner; }
  get sourceId() { return this.#sourceId; }
  get stageRoot() { return this.#stageRoot; }
  get stateDir() { return this.#stateDir; }
  get statePath() { return this.#statePath; }

  async #isRoomOptedOut(roomId) {
    if (!this.#optedOutRooms) return false;
    if (typeof this.#optedOutRooms === 'function') {
      return Boolean(await this.#optedOutRooms(roomId));
    }
    if (this.#optedOutRooms instanceof Set) {
      return this.#optedOutRooms.has(roomId);
    }
    if (Array.isArray(this.#optedOutRooms)) {
      return this.#optedOutRooms.includes(roomId);
    }
    return false;
  }

  async #ensureDirs({ create = true } = {}) {
    await assertMatrixStageIsolation(this.#stageRoot, {
      stateDir: this.#stateDir,
      nativeDriveRoot: this.#nativeDriveRoot,
      gdriveStageRoot: this.#gdriveStageRoot,
      protectedPaths: this.#protectedPaths,
    });
    if (create) {
      await ensureDirectoryDurable(dirname(this.#stageRoot), { mode: 0o700, syncDir: this.#syncDir });
      await ensureDirectoryDurable(dirname(this.#stateDir), { mode: 0o700, syncDir: this.#syncDir });
    }
    let stageParentReal = null;
    try {
      const parentStat = await lstat(dirname(this.#stageRoot));
      if (parentStat.isSymbolicLink() || !parentStat.isDirectory()) {
        throw Error('stage_path_escape_rejected');
      }
      stageParentReal = await realpath(dirname(this.#stageRoot));
    } catch (error) {
      if (!create && error?.code === 'ENOENT') {
        stageParentReal = null;
      } else {
        throw error;
      }
    }
    const stageReal = stageParentReal
      ? await assertRealDirectoryUnder(stageParentReal, join(stageParentReal, basename(this.#stageRoot)), {
        create,
        mode: 0o700,
        errorCode: 'stage_path_escape_rejected',
      })
      : null;

    let stateParentReal = null;
    try {
      const parentStat = await lstat(dirname(this.#stateDir));
      if (parentStat.isSymbolicLink() || !parentStat.isDirectory()) {
        throw Error('stage_path_escape_rejected');
      }
      stateParentReal = await realpath(dirname(this.#stateDir));
    } catch (error) {
      if (!create && error?.code === 'ENOENT') {
        stateParentReal = null;
      } else {
        throw error;
      }
    }
    const stateDirReal = stateParentReal
      ? await assertRealDirectoryUnder(stateParentReal, join(stateParentReal, basename(this.#stateDir)), {
        create,
        mode: 0o700,
        errorCode: 'stage_path_escape_rejected',
      })
      : null;

    if (stageReal) {
      await assertMatrixStageIsolation(stageReal, {
        stateDir: stateDirReal ?? this.#stateDir,
        nativeDriveRoot: this.#nativeDriveRoot,
        gdriveStageRoot: this.#gdriveStageRoot,
        protectedPaths: this.#protectedPaths,
      });
    }
    return { stageReal, stateDirReal };
  }

  async readState() {
    const { stateDirReal } = await this.#ensureDirs({ create: false });
    if (!stateDirReal) {
      return {
        schema: MATRIX_STATE_SCHEMA,
        owner: this.#owner,
        sourceId: this.#sourceId,
        rooms: {},
        pendingPurges: [],
        updatedAt: null,
      };
    }
    const filePath = join(stateDirReal, MATRIX_STATE_FILE);
    let raw;
    try {
      raw = await readFile(filePath, 'utf8');
    } catch (error) {
      if (error?.code === 'ENOENT') {
        return {
          schema: MATRIX_STATE_SCHEMA,
          owner: this.#owner,
          sourceId: this.#sourceId,
          rooms: {},
          pendingPurges: [],
          updatedAt: null,
        };
      }
      throw error;
    }
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object' || parsed.schema !== MATRIX_STATE_SCHEMA) {
      throw Error('invalid_matrix_state');
    }
    if (parsed.owner !== this.#owner) {
      throw new MatrixControlError('account_mismatch');
    }
    if (parsed.sourceId && parsed.sourceId !== this.#sourceId) {
      throw Error('provenance_boundary_violation');
    }
    const pendingPurges = Array.isArray(parsed.pendingPurges)
      ? [...new Set(parsed.pendingPurges.filter(s => typeof s === 'string' && s.length > 0))]
      : [];
    return {
      schema: MATRIX_STATE_SCHEMA,
      owner: this.#owner,
      sourceId: this.#sourceId,
      rooms: parsed.rooms && typeof parsed.rooms === 'object' ? parsed.rooms : {},
      pendingPurges,
      updatedAt: parsed.updatedAt ?? null,
    };
  }

  // Normalize one input item into either a validated awareness envelope, a validated
  // awareness withdrawal, or an explicit skip (e.g. Google-marked or opted-out).
  async #normalizeItem(item) {
    if (!item || typeof item !== 'object') {
      throw Error('invalid_matrix_item');
    }
    if (item.decision?.action === 'skip') {
      return { kind: 'skip', reason: item.decision.reason ?? 'skipped' };
    }
    if (item.record && item.decision) {
      if (item.decision.action === 'ingest') {
        if (item.decision.googleDerived !== false || isGoogleMarkedEvent(item.record?.event)) {
          return { kind: 'skip', reason: 'google_derived' };
        }
        if (item.decision.encrypted === true) {
          return {
            kind: 'withdrawal',
            withdrawal: matrixSuppression(this.#owner, {
              action: 'suppress',
              roomId: item.decision.roomId,
              roomKind: item.decision.roomKind,
              cause: 'encrypted',
              policyEpoch: item.decision.policyEpoch ?? 1,
              occurredAt: item.decision.observedTime ?? this.#now(),
              ...(item.decision.roomKind === 'agent' && item.decision.agentPrincipal
                ? { agentPrincipal: item.decision.agentPrincipal }
                : {}),
            }),
            roomLabel: item.roomLabel ?? null,
          };
        }
        if (await this.#isRoomOptedOut(item.decision.roomId)) {
          return {
            kind: 'withdrawal',
            withdrawal: matrixSuppression(this.#owner, {
              action: 'suppress',
              roomId: item.decision.roomId,
              roomKind: item.decision.roomKind,
              cause: 'opted_out',
              policyEpoch: item.decision.policyEpoch ?? 1,
              occurredAt: item.decision.observedTime ?? this.#now(),
              ...(item.decision.roomKind === 'agent' && item.decision.agentPrincipal
                ? { agentPrincipal: item.decision.agentPrincipal }
                : {}),
            }),
            roomLabel: item.roomLabel ?? null,
          };
        }
        const envelope = matrixEnvelope(this.#owner, item.record, item.decision);
        return { kind: 'envelope', envelope, roomLabel: item.roomLabel ?? null };
      }
      if (item.decision.action === 'suppress') {
        const withdrawal = matrixSuppression(this.#owner, item.decision);
        return { kind: 'withdrawal', withdrawal, roomLabel: item.roomLabel ?? null };
      }
      throw Error('invalid_matrix_item');
    }
    if (item.decision && item.decision.action === 'suppress') {
      const withdrawal = matrixSuppression(this.#owner, item.decision);
      return { kind: 'withdrawal', withdrawal, roomLabel: item.roomLabel ?? null };
    }
    if (item.envelope) {
      const env = item.envelope;
      if (env?.policy?.googleDerived !== false) {
        return { kind: 'skip', reason: 'google_derived' };
      }
      if (violations('envelope.managed', env).length > 0) {
        throw Error('invalid_envelope');
      }
      if (await this.#isRoomOptedOut(env.source.id)) {
        const roomKind = SOURCE_KIND_TO_ROOM_KIND[env.source.kind];
        return {
          kind: 'withdrawal',
          withdrawal: matrixSuppression(this.#owner, {
            action: 'suppress',
            roomId: env.source.id,
            roomKind,
            cause: 'opted_out',
            policyEpoch: env.policy.epoch,
            occurredAt: env.observedTime ?? this.#now(),
            ...(roomKind === 'agent' && env.source.agentPrincipal
              ? { agentPrincipal: env.source.agentPrincipal }
              : {}),
          }),
          roomLabel: item.roomLabel ?? null,
        };
      }
      return { kind: 'envelope', envelope: env, roomLabel: item.roomLabel ?? null };
    }
    if (item.withdrawal) {
      if (violations('withdrawal', item.withdrawal).length > 0) {
        throw Error('invalid_withdrawal');
      }
      return { kind: 'withdrawal', withdrawal: item.withdrawal, roomLabel: item.roomLabel ?? null };
    }
    throw Error('invalid_matrix_item');
  }

  // Sol R1 P1 #3: Enforce strict account/principal binding on batch envelopes & items.
  #extractAndVerifyBatch(input, {
    owner = undefined,
    accountId = undefined,
    principalId: principalArg = undefined,
    requireExplicitOwner = false,
  } = {}) {
    let items;
    const claimedOwners = [];
    const pushClaim = (val) => {
      if (val !== undefined && val !== null) claimedOwners.push(val);
    };
    pushClaim(owner);
    pushClaim(accountId);
    pushClaim(principalArg);

    if (Array.isArray(input)) {
      items = input;
    } else if (input && typeof input === 'object' && Array.isArray(input.items)) {
      pushClaim(input.owner);
      pushClaim(input.accountId);
      pushClaim(input.principalId);
      if (claimedOwners.length === 0) {
        throw new MatrixControlError('account_mismatch');
      }
      items = input.items;
    } else {
      throw Error('invalid_matrix_item');
    }

    if (requireExplicitOwner && claimedOwners.length === 0) {
      throw new MatrixControlError('account_mismatch');
    }
    for (const claimed of claimedOwners) {
      if (typeof claimed !== 'string' || claimed !== this.#owner) {
        throw new MatrixControlError('account_mismatch');
      }
    }
    for (const item of items) {
      if (!item || typeof item !== 'object') continue;
      for (const field of ['owner', 'accountId', 'principalId']) {
        if (item[field] !== undefined && item[field] !== null && item[field] !== this.#owner) {
          throw new MatrixControlError('account_mismatch');
        }
      }
    }
    return items;
  }

  // REQ-AGENT-INCOGNITO-01 §4.2 + T1.7: Mandatory expectedRevision fence on every matrix ingest/mutation.
  #resolveExpectedRevision(input, options = {}) {
    const hasBodyRev = !Array.isArray(input) && input && typeof input === 'object'
      && input.expectedRevision !== undefined && input.expectedRevision !== null;
    const hasOptRev = options?.expectedRevision !== undefined && options?.expectedRevision !== null;
    if (hasBodyRev && hasOptRev && input.expectedRevision !== options.expectedRevision) {
      throw Error('invalid_expected_revision');
    }
    const rev = hasOptRev ? options.expectedRevision : (hasBodyRev ? input.expectedRevision : null);
    if (rev === null || rev === undefined) {
      throw Error('expected_revision_required');
    }
    if (!Number.isSafeInteger(rev) || rev < 1) {
      throw Error('invalid_expected_revision');
    }
    return rev;
  }

  /**
   * Apply a batch of Matrix events/envelopes/suppressions under strict 0259 control gating,
   * mandatory expectedRevision fencing, durable stage ownership, sticky tombstones,
   * prefix-verified room purge (`purgeVerified` + `sinkEpoch`), and clean `source: 'matrix'` import.
   */
  async applyBatch(itemsOrBatch = [], options = {}) {
    // Sol R2 P1 #4: Refresh 0259 control BEFORE acquiring `#writeChain` so a `forgotten`
    // transition triggering `onForget -> this.purge()` can NEVER deadlock against `applyBatch`!
    this.#extractAndVerifyBatch(itemsOrBatch, options);
    const expectedRevision = this.#resolveExpectedRevision(itemsOrBatch, options);
    if (options.verifyFresh) {
      await this.#control.refresh({ signal: options.signal });
    }
    this.#control.assertMatrixAllowed({ owner: this.#owner, expectedRevision });
    return this.#serializeWrite(() => this.#applyBatchUnlocked(itemsOrBatch, { ...options, expectedRevision }));
  }

  async #applyBatchUnlocked(itemsOrBatch = [], {
    owner = undefined,
    accountId = undefined,
    principalId: principalArg = undefined,
    requireExplicitOwner = false,
    expectedRevision = null,
    verifyFresh = false,
    signal = undefined,
  } = {}) {
    const items = this.#extractAndVerifyBatch(itemsOrBatch, {
      owner,
      accountId,
      principalId: principalArg,
      requireExplicitOwner,
    });
    const resolvedExpectedRevision = this.#resolveExpectedRevision(itemsOrBatch, { expectedRevision });
    const effectiveOwner = this.#owner;
    const admitted = verifyFresh && typeof this.#control.verifyActiveWithoutBlockingForget === 'function'
      ? await this.#control.verifyActiveWithoutBlockingForget({ owner: effectiveOwner, expectedRevision: resolvedExpectedRevision })
      : this.#control.assertMatrixAllowed({ owner: effectiveOwner, expectedRevision: resolvedExpectedRevision });
    const controlSignal = this.#control.activeIngestSignal();
    const combinedSignal = signal
      ? AbortSignal.any([signal, controlSignal])
      : controlSignal;

    const { stageReal, stateDirReal } = await this.#ensureDirs({ create: true });
    const state = await this.readState();
    const rooms = state.rooms;
    const priorPendingPurges = new Set(state.pendingPurges ?? []);

    const counts = {
      ingested: 0,
      edited: 0,
      redacted: 0,
      suppressed: 0,
      skippedGoogle: 0,
      skippedOther: 0,
      staleEpoch: 0,
    };

    const roomsNeedingHistoryPurge = new Set();
    const suppressedRooms = new Map();
    const touchedRooms = new Set();

    const recordSuppressedRoom = (roomId, room) => {
      suppressedRooms.set(roomId, {
        roomId,
        roomKind: room.roomKind,
        dirKey: roomDirKey(roomId),
        prefixes: roomSlugPrefixes(roomId, room.roomKind),
        sinkEpoch: room.policyEpoch ?? 1,
        tombstoned: room.tombstoned === true || room.suppressionCause === 'delete',
      });
    };

    // Also suppress any previously-indexed room that is now opted out (never overwriting a terminal delete tombstone).
    for (const [roomId, room] of Object.entries(rooms)) {
      if (!room.suppressed && await this.#isRoomOptedOut(roomId)) {
        const isTombstoned = room.tombstoned === true || room.suppressionCause === 'delete';
        room.suppressed = true;
        room.tombstoned = isTombstoned;
        room.suppressionCause = isTombstoned ? 'delete' : 'opted_out';
        room.suppressedAt = this.#now();
        room.messages = {};
        room.editToLogical = {};
        roomsNeedingHistoryPurge.add(roomId);
        recordSuppressedRoom(roomId, room);
        touchedRooms.add(roomId);
        counts.suppressed += 1;
      }
    }

    for (const item of items) {
      if (combinedSignal.aborted) {
        this.#control.assertMatrixAllowed({ owner: effectiveOwner, expectedRevision: admitted.revision });
        throw Error('matrix_ingest_aborted');
      }
      const normalized = await this.#normalizeItem(item);
      if (normalized.kind === 'skip') {
        if (normalized.reason === 'google_derived') counts.skippedGoogle += 1;
        else counts.skippedOther += 1;
        continue;
      }

      if (normalized.kind === 'withdrawal') {
        const w = normalized.withdrawal;
        if (w.scope?.kind !== 'source' || !w.scope?.source?.id) {
          throw Error('invalid_withdrawal');
        }
        const roomId = w.scope.source.id;
        const roomKind = SOURCE_KIND_TO_ROOM_KIND[w.scope.source.kind] ?? 'group';
        const existing = rooms[roomId] ?? {
          roomId,
          roomKind,
          roomLabel: normalized.roomLabel ?? roomId,
          agentPrincipal: w.scope.source.agentPrincipal ?? null,
          policyEpoch: w.policyEpoch ?? 1,
          projectionRevision: 0,
          suppressed: false,
          tombstoned: false,
          suppressionCause: null,
          suppressedAt: null,
          messages: {},
          editToLogical: {},
          redactedEventIds: {},
          activeWindows: [],
        };
        const nextEpoch = Number.isSafeInteger(w.policyEpoch)
          ? Math.max(existing.policyEpoch ?? 1, w.policyEpoch)
          : (existing.policyEpoch ?? 1);
        // REQ-AGENT-INCOGNITO-01 §4.3 + T1.12: A terminal delete tombstone stays sticky forever;
        // an opt-out or other withdrawal NEVER overwrites `delete`.
        const isTombstoned = existing.tombstoned === true
          || existing.suppressionCause === 'delete'
          || w.reason === 'delete';
        existing.roomKind = roomKind;
        existing.policyEpoch = nextEpoch;
        existing.suppressed = true;
        existing.tombstoned = isTombstoned;
        existing.suppressionCause = isTombstoned ? 'delete' : w.reason;
        existing.suppressedAt = w.requestedAt ?? this.#now();
        // Immediately wipe all plaintext messages from local state for suppressed room.
        existing.messages = {};
        existing.editToLogical = {};
        rooms[roomId] = existing;
        roomsNeedingHistoryPurge.add(roomId);
        recordSuppressedRoom(roomId, existing);
        touchedRooms.add(roomId);
        counts.suppressed += 1;
        continue;
      }

      // normalized.kind === 'envelope'
      const env = normalized.envelope;
      const roomId = env.source.id;
      const roomKind = SOURCE_KIND_TO_ROOM_KIND[env.source.kind];
      if (!roomKind) throw Error('invalid_envelope');

      let room = rooms[roomId];
      if (!room) {
        room = {
          roomId,
          roomKind,
          roomLabel: normalized.roomLabel ?? roomId,
          agentPrincipal: env.source.agentPrincipal ?? null,
          policyEpoch: env.policy.epoch,
          projectionRevision: 0,
          suppressed: false,
          tombstoned: false,
          suppressionCause: null,
          suppressedAt: null,
          messages: {},
          editToLogical: {},
          redactedEventIds: {},
          activeWindows: [],
        };
        rooms[roomId] = room;
      } else {
        room.projectionRevision = normalizeProjectionRevision(room.projectionRevision);
        if (!room.editToLogical || typeof room.editToLogical !== 'object') room.editToLogical = {};
        if (!room.redactedEventIds || typeof room.redactedEventIds !== 'object') room.redactedEventIds = {};
        if (normalized.roomLabel) room.roomLabel = normalized.roomLabel;
        if (env.source.agentPrincipal) room.agentPrincipal = env.source.agentPrincipal;
      }

      // Sticky delete tombstone can NEVER be resurrected by any epoch.
      if (room.tombstoned === true || room.suppressionCause === 'delete') {
        counts.staleEpoch += 1;
        continue;
      }
      // Stale policy epoch can NEVER resurrect a suppressed room or overwrite newer epoch.
      if (env.policy.epoch < room.policyEpoch) {
        counts.staleEpoch += 1;
        continue;
      }
      if (room.suppressed) {
        if (env.policy.epoch <= room.policyEpoch) {
          counts.staleEpoch += 1;
          continue;
        }
        // Higher policy epoch after non-tombstone suppression (e.g., OFF resume at sink_epoch + 1):
        // old history was already purged; allow new messages at the newer epoch and bump
        // projectionRevision so newly projected windows never collide with pre-suppression tombstones.
        room.suppressed = false;
        room.suppressionCause = null;
        room.suppressedAt = null;
        room.policyEpoch = env.policy.epoch;
        room.projectionRevision = normalizeProjectionRevision(room.projectionRevision) + 1;
        suppressedRooms.delete(roomId);
      } else if (env.policy.epoch > room.policyEpoch) {
        room.policyEpoch = env.policy.epoch;
      }

      if (env.object.kind === 'redaction') {
        const targetId = env.object.replaces;
        room.redactedEventIds[targetId] = true;
        // Sol R1 P1 #5: Resolve BOTH original event IDs and edit event IDs so redacting
        // an edit's own event_id immediately clears the active replacement text!
        const matchedLogicalIds = new Set();
        const mapped = room.editToLogical[targetId];
        if (mapped) matchedLogicalIds.add(mapped);
        if (room.messages[targetId]) matchedLogicalIds.add(targetId);
        for (const [key, msg] of Object.entries(room.messages)) {
          if (!msg) continue;
          if (msg.latestEventId === targetId || (Array.isArray(msg.editEventIds) && msg.editEventIds.includes(targetId))) {
            matchedLogicalIds.add(key);
          }
        }
        if (matchedLogicalIds.size === 0) {
          matchedLogicalIds.add(targetId);
        }

        let appliedRedaction = false;
        for (const lid of matchedLogicalIds) {
          const prevMsg = room.messages[lid] ?? null;
          if (prevMsg && prevMsg.redacted && prevMsg.revision >= env.object.revision) {
            continue;
          }
          const knownEdits = Array.isArray(prevMsg?.editEventIds) ? [...prevMsg.editEventIds] : [];
          for (const eid of knownEdits) room.redactedEventIds[eid] = true;
          room.messages[lid] = {
            logicalId: lid,
            latestEventId: env.object.id,
            revision: Math.max(prevMsg?.revision ?? 0, env.object.revision),
            sender: env.author.id,
            authorKind: env.author.kind,
            eventTime: prevMsg?.eventTime ?? env.eventTime,
            observedTime: env.observedTime,
            text: '',
            redacted: true,
            redactedBy: env.object.id,
            redactedAt: env.eventTime,
            editEventIds: knownEdits,
          };
          appliedRedaction = true;
        }
        if (appliedRedaction) {
          roomsNeedingHistoryPurge.add(roomId);
          touchedRooms.add(roomId);
          counts.redacted += 1;
        }
        continue;
      }

      const rawTarget = env.object.replaces ?? env.object.id;
      const logicalId = room.editToLogical[rawTarget] ?? rawTarget;
      const prevMsg = room.messages[logicalId] ?? null;

      // Never resurrect a redacted message or a redacted edit event (including out-of-order replay)!
      if (
        prevMsg?.redacted
        || room.redactedEventIds[env.object.id]
        || room.redactedEventIds[logicalId]
        || (env.object.replaces && room.redactedEventIds[env.object.replaces])
      ) {
        continue;
      }
      if (prevMsg && prevMsg.revision >= env.object.revision) {
        continue;
      }

      const editEventIds = Array.isArray(prevMsg?.editEventIds) ? [...prevMsg.editEventIds] : [];
      if (env.object.kind === 'edit') {
        room.editToLogical[env.object.id] = logicalId;
        if (!editEventIds.includes(env.object.id)) editEventIds.push(env.object.id);
      }

      room.messages[logicalId] = {
        logicalId,
        latestEventId: env.object.id,
        revision: env.object.revision,
        sender: env.author.id,
        authorKind: env.author.kind,
        eventTime: prevMsg?.eventTime ?? env.eventTime,
        observedTime: env.observedTime,
        text: env.content.text,
        redacted: false,
        redactedBy: null,
        redactedAt: null,
        editEventIds,
      };
      // If an edit replaced prior text, purge old version history so superseded text cannot linger.
      if (env.object.kind === 'edit') {
        roomsNeedingHistoryPurge.add(roomId);
        counts.edited += 1;
      } else {
        counts.ingested += 1;
      }
      touchedRooms.add(roomId);
    }

    // Double-check 0259 gate before touching stage filesystem or GBrain.
    this.#control.assertMatrixAllowed({ owner: effectiveOwner, expectedRevision: admitted.revision });

    // Sol R2 P1 #6: Crash-durably record & fsync persisted Matrix stage ownership BEFORE
    // writing ANY staged Matrix Markdown file so an interrupted first batch leaves a provably
    // Matrix-owned stage directory that Forget can cleanly remove!
    if (this.#gbrain && typeof this.#gbrain.ensureMatrixStageOwnership === 'function') {
      await this.#gbrain.ensureMatrixStageOwnership(stageReal, { signal: combinedSignal });
    }

    // Rebuild active windows for all rooms and compute slugs that must have history purged.
    const activeEntries = [];
    const activeStagedPaths = new Set();
    const redactedSlugs = new Set(priorPendingPurges);
    const removedSlugs = new Set();

    for (const [roomId, room] of Object.entries(rooms)) {
      room.projectionRevision = normalizeProjectionRevision(room.projectionRevision);
      const priorWindows = Array.isArray(room.activeWindows) ? room.activeWindows : [];
      const hasPendingPurge = priorWindows.some(w => w?.slug && priorPendingPurges.has(w.slug))
        || [...priorPendingPurges].some(slug => matchesRoomSlugPrefix(slug, roomId, room.roomKind));
      if (hasPendingPurge) {
        roomsNeedingHistoryPurge.add(roomId);
      }
      if (roomsNeedingHistoryPurge.has(roomId)) {
        room.projectionRevision += 1;
      }
      const nextWindows = buildRoomWindows(room, this.#windowMaxMessages);
      const nextSlugSet = new Set(nextWindows.map(w => w.slug));

      for (const prev of priorWindows) {
        if (!prev?.slug) continue;
        if (!nextSlugSet.has(prev.slug)) {
          removedSlugs.add(prev.slug);
          redactedSlugs.delete(prev.slug);
        } else if (roomsNeedingHistoryPurge.has(roomId)) {
          redactedSlugs.add(prev.slug);
        }
      }
      if (roomsNeedingHistoryPurge.has(roomId)) {
        for (const win of nextWindows) {
          redactedSlugs.add(win.slug);
        }
      }

      for (const win of nextWindows) {
        activeStagedPaths.add(win.stagedPath);
        activeEntries.push({
          sourcePath: win.sourcePath,
          stagedPath: win.stagedPath,
          slug: win.slug,
          roomId,
        });
        await writeStagedFileContained(stageReal, win.stagedPath, win.content);
      }

      room.activeWindows = nextWindows.map(win => ({
        stagedPath: win.stagedPath,
        slug: win.slug,
      }));
    }

    await pruneStageTree(stageReal, activeStagedPaths);

    // Sol R1 P1 #5: Durably persist sanitized state (with ZERO redacted plaintext and WITH
    // `pendingPurges`) BEFORE calling GBrain! If GBrain purge fails transiently, redacted
    // plaintext is already wiped from local state & stage and `pendingPurges` retries cleanly.
    const allPendingPurges = [...new Set([...redactedSlugs, ...removedSlugs])].sort();
    const preEngineState = {
      schema: MATRIX_STATE_SCHEMA,
      owner: this.#owner,
      sourceId: this.#sourceId,
      rooms,
      pendingPurges: allPendingPurges,
      updatedAt: new Date(this.#now()).toISOString(),
    };
    await writeJsonAtomicDurable(join(stateDirReal, MATRIX_STATE_FILE), preEngineState, { syncDir: this.#syncDir });

    // Final non-deadlocking revision fence before importing into GBrain.
    if (verifyFresh && typeof this.#control.verifyActiveWithoutBlockingForget === 'function') {
      await this.#control.verifyActiveWithoutBlockingForget({ owner: effectiveOwner, expectedRevision: admitted.revision });
    } else {
      this.#control.assertMatrixAllowed({ owner: effectiveOwner, expectedRevision: admitted.revision });
    }

    const purgeRoomPrefixes = [...suppressedRooms.values()].map(meta => ({
      roomId: meta.roomId,
      roomKind: meta.roomKind,
      dirKey: meta.dirKey,
      prefixes: meta.prefixes,
    }));

    let engineResult = null;
    if (this.#gbrain && typeof this.#gbrain.importStagedMatrixSource === 'function') {
      const accumulatedPurgedHistorySlugs = new Set();
      const accumulatedPurgedSlugsByRoom = new Map();
      let currentRedactedSlugs = [...redactedSlugs];
      let currentRemovedSlugs = [...removedSlugs];

      const verifyRecovery = async () => {
        const fence = { owner: effectiveOwner, expectedRevision: admitted.revision };
        if (!combinedSignal.aborted && typeof this.#control.verifyActiveWithoutBlockingForget === 'function') {
          await this.#control.verifyActiveWithoutBlockingForget(fence);
        }
        this.#control.assertMatrixAllowed(fence);
        if (combinedSignal.aborted) throw Error('matrix_ingest_aborted');
      };

      for (let attempt = 0; ; attempt += 1) {
        try {
          engineResult = await this.#gbrain.importStagedMatrixSource({
            stageDir: stageReal,
            activeEntries,
            redactedSlugs: currentRedactedSlugs,
            removedSlugs: currentRemovedSlugs,
            purgeRoomPrefixes,
            signal: combinedSignal,
          });
          if (accumulatedPurgedHistorySlugs.size > 0 || accumulatedPurgedSlugsByRoom.size > 0) {
            const mergedHistory = [...new Set([
              ...accumulatedPurgedHistorySlugs,
              ...(Array.isArray(engineResult?.purgedHistorySlugs) ? engineResult.purgedHistorySlugs : []),
            ])];
            const mergedRoomPurges = { ...(engineResult?.roomPurges ?? {}) };
            for (const [roomId, prevSlugs] of accumulatedPurgedSlugsByRoom.entries()) {
              const cur = mergedRoomPurges[roomId];
              if (cur) {
                mergedRoomPurges[roomId] = {
                  ...cur,
                  purgedSlugs: [...new Set([
                    ...prevSlugs,
                    ...(Array.isArray(cur.purgedSlugs) ? cur.purgedSlugs : []),
                  ])].sort(),
                };
              }
            }
            engineResult = {
              ...engineResult,
              purgedHistorySlugs: mergedHistory,
              roomPurges: mergedRoomPurges,
            };
          }
          break;
        } catch (error) {
          const purgedPaths = Array.isArray(error?.purgedContentPaths) ? error.purgedContentPaths : [];
          if (error?.code !== 'native_import_purged_content'
            || purgedPaths.length === 0 || attempt >= MAX_PURGED_CONTENT_RECOVERY_ATTEMPTS) {
            throw error;
          }
          if (combinedSignal.aborted) {
            this.#control.assertMatrixAllowed({ owner: effectiveOwner, expectedRevision: admitted.revision });
            throw Error('matrix_ingest_aborted');
          }
          if (Array.isArray(error.purgedHistorySlugs)) {
            for (const s of error.purgedHistorySlugs) accumulatedPurgedHistorySlugs.add(s);
          }
          if (error.purgedSlugsByRoom && typeof error.purgedSlugsByRoom === 'object') {
            for (const [rid, slugs] of Object.entries(error.purgedSlugsByRoom)) {
              if (!Array.isArray(slugs)) continue;
              const set = accumulatedPurgedSlugsByRoom.get(rid) ?? new Set();
              for (const s of slugs) set.add(s);
              accumulatedPurgedSlugsByRoom.set(rid, set);
            }
          }

          // Self-healing recovery for already-tombstoned active rooms (e.g. pre-existing GBrain
          // `page_purges` row): ONLY bump projectionRevision for verified active, non-suppressed,
          // non-tombstoned, non-opted-out rooms with surviving non-redacted messages. Never clear
          // `page_purges` tombstones and never resurrect redacted or suppressed content.
          const collidingRoomIds = new Set();
          for (const failedPath of purgedPaths) {
            const matchedEntry = activeEntries.find(e => e.stagedPath === failedPath);
            if (!matchedEntry) {
              throw error;
            }
            const room = rooms[matchedEntry.roomId];
            if (
              !room
              || room.suppressed === true
              || room.tombstoned === true
              || room.suppressionCause === 'delete'
              || suppressedRooms.has(matchedEntry.roomId)
              || await this.#isRoomOptedOut(matchedEntry.roomId)
            ) {
              throw error;
            }
            collidingRoomIds.add(matchedEntry.roomId);
          }
          if (collidingRoomIds.size === 0) {
            throw error;
          }

          await verifyRecovery();

          for (const roomId of collidingRoomIds) {
            const room = rooms[roomId];
            room.projectionRevision = normalizeProjectionRevision(room.projectionRevision) + 1;
            const rebuiltWindows = buildRoomWindows(room, this.#windowMaxMessages);
            if (rebuiltWindows.length === 0) {
              throw error;
            }
            for (let i = activeEntries.length - 1; i >= 0; i -= 1) {
              if (activeEntries[i].roomId === roomId) activeEntries.splice(i, 1);
            }
            for (const win of rebuiltWindows) {
              activeEntries.push({
                sourcePath: win.sourcePath,
                stagedPath: win.stagedPath,
                slug: win.slug,
                roomId,
              });
              await writeStagedFileContained(stageReal, win.stagedPath, win.content);
            }
            room.activeWindows = rebuiltWindows.map(win => ({
              stagedPath: win.stagedPath,
              slug: win.slug,
            }));
          }

          await writeJsonAtomicDurable(join(stateDirReal, MATRIX_STATE_FILE), {
            schema: MATRIX_STATE_SCHEMA,
            owner: this.#owner,
            sourceId: this.#sourceId,
            rooms,
            pendingPurges: allPendingPurges,
            updatedAt: new Date(this.#now()).toISOString(),
          }, { syncDir: this.#syncDir });

          // The CLI rescans the entire stage. A sibling may have opted out or
          // 0259 may have changed during the asynchronous rewrite and fsync.
          for (const roomId of new Set(activeEntries.map(entry => entry.roomId))) {
            if (await this.#isRoomOptedOut(roomId)) throw error;
          }
          await verifyRecovery();

          // Phase 1 hard-purges already completed on attempt 0; do not re-purge active rooms
          // whose newly projected windows may already have imported cleanly during the partial run.
          currentRedactedSlugs = [];
          currentRemovedSlugs = [];
        }
      }
    }

    // Re-check 0259 after import before clearing pendingPurges.
    this.#control.assertMatrixAllowed({ owner: effectiveOwner, expectedRevision: admitted.revision });

    // REQ-AGENT-INCOGNITO-01 §4.3 + T1.8: Verify prefix listing AND stage directory are empty
    // before ever claiming `purgeVerified: true`. Retain any surviving slugs in `pendingPurges`.
    const roomPurges = {};
    const unresolvedPendingPurges = new Set();
    for (const [roomId, meta] of suppressedRooms.entries()) {
      const remainingStageFiles = await listRemainingStageArtifactsForRoom(stageReal, roomId, meta.roomKind);
      const eng = engineResult?.roomPurges?.[roomId] ?? null;
      const remainingSlugs = Array.isArray(eng?.remainingSlugs) ? [...eng.remainingSlugs] : [];
      const purgedSlugs = Array.isArray(eng?.purgedSlugs) ? [...eng.purgedSlugs] : [];
      const engineVerified = Boolean(
        eng
        && eng.purgeVerified === true
        && eng.listingError !== true
        && remainingSlugs.length === 0,
      );
      const verified = engineVerified && remainingStageFiles.length === 0;
      if (!verified) {
        for (const slug of remainingSlugs) unresolvedPendingPurges.add(slug);
      }
      roomPurges[roomId] = {
        roomId,
        purgeVerified: verified,
        sinkEpoch: meta.sinkEpoch,
        sink_epoch: meta.sinkEpoch,
        tombstoned: meta.tombstoned,
        purgedSlugs,
        remainingSlugs,
        remainingStageFiles,
      };
    }

    const finalState = {
      schema: MATRIX_STATE_SCHEMA,
      owner: this.#owner,
      sourceId: this.#sourceId,
      rooms,
      pendingPurges: [...unresolvedPendingPurges].sort(),
      updatedAt: new Date(this.#now()).toISOString(),
    };
    await writeJsonAtomicDurable(join(stateDirReal, MATRIX_STATE_FILE), finalState, { syncDir: this.#syncDir });

    const suppressedList = Object.values(roomPurges);
    const purgeVerified = suppressedList.length > 0 && suppressedList.every(r => r.purgeVerified === true);
    const sinkEpoch = suppressedList.length === 1 ? suppressedList[0].sinkEpoch : null;

    return {
      ok: true,
      owner: this.#owner,
      sourceId: this.#sourceId,
      revision: admitted.revision,
      counts,
      activePages: activeEntries.length,
      redactedSlugs: [...redactedSlugs],
      removedSlugs: [...removedSlugs],
      touchedRooms: [...touchedRooms].sort(),
      purgeVerified,
      sinkEpoch,
      sink_epoch: sinkEpoch,
      roomPurges,
      engine: engineResult,
    };
  }

  /**
   * Terminal purge of ONLY the `matrix` source in GBrain + private matrix stage tree.
   * NEVER touches `default`, `drive`, `drive-brain`, `gdrive`, or `notes-g`.
   * Fails closed if GBrain hard-removal or persisted stage ownership verification fails.
   */
  purge(options = {}) {
    return this.#serializeWrite(() => this.#purgeUnlocked(options));
  }

  async #purgeUnlocked({ reason = 'forgotten', signal = undefined } = {}) {
    await assertMatrixStageIsolation(this.#stageRoot, {
      stateDir: this.#stateDir,
      nativeDriveRoot: this.#nativeDriveRoot,
      gdriveStageRoot: this.#gdriveStageRoot,
      protectedPaths: this.#protectedPaths,
    });

    // Purge GBrain `matrix` source FIRST. When `gbrain` is bound, `purgeMatrixSource`
    // enforces persisted Matrix provenance ownership before BOTH `sources remove` AND stage cleanup.
    let enginePurge = null;
    if (this.#gbrain && typeof this.#gbrain.purgeMatrixSource === 'function') {
      enginePurge = await this.#gbrain.purgeMatrixSource({
        stageDir: this.#stageRoot,
        signal,
      });
    } else {
      const { stageReal } = await this.#ensureDirs({ create: false });
      if (stageReal) {
        await pruneStageTree(stageReal, new Set());
      }
    }

    // Only AFTER GBrain hard-removal succeeded, remove matrix-index-state.json (never touching
    // matrix-control-state.json which holds the terminal forgotten tombstone!).
    const { stateDirReal } = await this.#ensureDirs({ create: false });
    if (stateDirReal) {
      await unlink(join(stateDirReal, MATRIX_STATE_FILE)).catch((err) => {
        if (err?.code !== 'ENOENT') throw err;
      });
    }

    return {
      purged: true,
      owner: this.#owner,
      sourceId: this.#sourceId,
      reason,
      purgedAt: new Date(this.#now()).toISOString(),
      engine: enginePurge,
    };
  }

  /**
   * Gated Matrix retrieval helper: checks single-shot 0259 control state before querying GBrain.
   * Fails closed with typed MatrixControlError (`memory_off`, `memory_forgotten`,
   * `control_unavailable`, `stale_control_revision`, `account_mismatch`) — never error-as-empty.
   */
  async query(queryText, {
    owner = this.#owner,
    expectedRevision = null,
    verifyFresh = false,
    limit = 20,
    signal = undefined,
  } = {}) {
    if (!this.#gbrain || typeof this.#gbrain.searchSource !== 'function') {
      throw new MatrixControlError('control_unavailable', 'gbrain_unavailable');
    }
    if (verifyFresh) {
      await this.#control.refresh({ signal });
    }
    const admitted = this.#control.assertMatrixAllowed({ owner, expectedRevision });
    const controlSignal = this.#control.activeIngestSignal();
    const combined = signal ? AbortSignal.any([signal, controlSignal]) : controlSignal;
    const result = await this.#gbrain.searchSource(this.#sourceId, queryText, { limit, signal: combined });
    if (verifyFresh) {
      await this.#control.refresh({ signal });
    }
    this.#control.assertMatrixAllowed({ owner, expectedRevision: admitted.revision });
    return result;
  }
}
