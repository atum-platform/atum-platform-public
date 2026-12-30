// Standalone Matrix collector runtime loader (independent of Shell's retired
// managed-brain recall stub). Requires a Drive Brain CLI sink
// (`ATUM_MATRIX_BRAIN_CONFIG`) paired with a durable checkpoint store:
// 1. Private operator JSON config (`ATUM_MANAGED_BRAIN_CONFIG`): 0259 PostgresMemoryControl
//    + per-account Postgres `atum_knowledge_private` durable checkpoint/fence CAS.
// 2. CLI matrix-control status + crash-durable 0600 file checkpoints
//    (`ATUM_MATRIX_COLLECTOR_STATE_DIR`).
//
// Never exposes recall/retrieve and never falls back to ephemeral in-memory checkpoints;
// fails closed when unconfigured or partially configured.

import { constants as fsConstants } from 'node:fs';
import { lstat, open as fsOpen, readFile, realpath } from 'node:fs/promises';
import { hostname } from 'node:os';
import { isAbsolute, join, resolve } from 'node:path';
import { violations } from '../../local-brain/src/contract.mjs';
import { sourceKey } from '../../local-brain/src/keys.mjs';
import { acquireOwnerLock, processAlive } from '../../local-brain/src/owner-lock.mjs';
import { BrainState, decideIngest, decideWithdrawal } from '../../local-brain/src/state.mjs';
import { isPrivateStat as privateStatValid } from './_helpers.mjs';
import { PostgresKnowledgeJournalBase, journalUnavailable as unavailable } from './_pg-journal.mjs';
import { writeJsonAtomicDurable } from './control.mjs';
import { readRuntimeConfig } from './knowledge-erasure.mjs';
import { PostgresMemoryControl, ProviderError, principalId } from './privacy.mjs';

const CHECKPOINT_SOURCE = /^[A-Za-z0-9._:-]{1,128}$/;
const MAX_CHECKPOINT_CURSOR = 524_288;
const MAX_STATE_FILE_BYTES = 2 * 1024 * 1024;
const O_NOFOLLOW = fsConstants.O_NOFOLLOW ?? 0;

const isRecord = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);
const isNonNegInt = (value) => typeof value === 'number' && Number.isSafeInteger(value) && value >= 0;
const isPosInt = (value) => typeof value === 'number' && Number.isSafeInteger(value) && value >= 1;

const checkpointSource = (value) => {
  if (typeof value !== 'string' || !CHECKPOINT_SOURCE.test(value)) {
    throw new ProviderError('invalid_checkpoint_source');
  }
  return value;
};

const checkpointCursor = (value) => {
  if (typeof value !== 'string' || value.length < 1 || value.length > MAX_CHECKPOINT_CURSOR) {
    throw new ProviderError('invalid_checkpoint_cursor');
  }
  return value;
};

const checkpointRevision = (value) => {
  if (!isPosInt(value)) throw new ProviderError('invalid_checkpoint_revision');
  return value;
};

async function validatePrivateDirectory(dirPath) {
  if (typeof dirPath !== 'string' || !isAbsolute(dirPath)) {
    throw new ProviderError('memory_configuration');
  }
  try {
    const stat = await lstat(dirPath);
    if (!stat.isDirectory() || !privateStatValid(stat)) {
      throw new ProviderError('memory_configuration');
    }
    const real = await realpath(dirPath);
    if (real !== resolve(dirPath)) {
      throw new ProviderError('memory_configuration');
    }
    return real;
  } catch (error) {
    if (error instanceof ProviderError) throw error;
    throw new ProviderError('memory_configuration');
  }
}

/**
 * Pure `BrainState`-backed collector brain with durable checkpoint CAS and
 * `atum.awareness/1` ingest/withdrawal receipt custody. Never serves recall.
 */
export class CollectorBrain {
  #journal;
  #principal;
  #tail = Promise.resolve();
  #ready = false;
  state = new BrainState();

  constructor({ principal, journal }) {
    this.#principal = principalId(principal);
    this.#journal = journal;
  }

  #serial(work) {
    const result = this.#tail.then(work);
    this.#tail = result.catch(() => {});
    return result;
  }

  #checkJournal() {
    try {
      this.#journal.assertAvailable();
    } catch (error) {
      this.#ready = false;
      throw error;
    }
  }

  async #append(records) {
    try {
      await this.#journal.append(records);
    } catch (error) {
      this.#ready = false;
      throw error;
    }
    for (const record of records) this.state.apply(record);
  }

  async start() {
    try {
      const records = await this.#journal.open();
      this.state = new BrainState();
      for (const record of records) this.state.apply(record);
      this.#checkJournal();
      this.#ready = true;
    } catch (error) {
      await this.stop();
      throw error;
    }
  }

  async stop() {
    this.#ready = false;
    await this.#tail;
    await this.#journal.close();
  }

  fenceNotice(notice) {
    return this.#serial(async () => {
      if (!this.#ready) throw new ProviderError('unavailable');
      this.#checkJournal();
      if (violations('fence.notice', notice).length) throw new ProviderError('invalid_request');
      if (!this.state.fence.active || notice.since < this.state.fence.since) {
        await this.#append([{ type: 'fence', since: notice.since }]);
      }
      const ack = { active: true, since: this.state.fence.since };
      if (violations('fence.ack', ack).length) throw new ProviderError('unavailable');
      return ack;
    });
  }

  readCollectionCheckpoint(source) {
    const key = checkpointSource(source);
    return this.#serial(async () => {
      if (!this.#ready) throw new ProviderError('unavailable');
      this.#checkJournal();
      const result = await this.#journal.readCollectionCheckpoint(key);
      this.#checkJournal();
      return result;
    });
  }

  compareAndSetCollectionCheckpoint({ source, expectedCursor, expectedRevision, nextCursor }) {
    const key = checkpointSource(source);
    return this.#serial(async () => {
      if (!this.#ready) throw new ProviderError('unavailable');
      this.#checkJournal();
      const result = await this.#journal.compareAndSetCollectionCheckpoint({
        source: key,
        expectedCursor,
        expectedRevision,
        nextCursor,
      });
      this.#checkJournal();
      if (!result) throw new ProviderError('checkpoint_conflict');
      return result;
    });
  }

  #authorize(context, method, payload) {
    if (!context || context.principal !== this.#principal) throw new ProviderError('unauthorized');
    if (method === 'withdraw' && context.kind !== 'owner') throw new ProviderError('forbidden');
    if (method === 'ingest' && context.kind !== 'reader') throw new ProviderError('forbidden');
    const allowed = new Set(context.sources?.map(sourceKey));
    if (method === 'ingest' && (!payload?.source || !allowed.has(sourceKey(payload.source)))) {
      throw new ProviderError('forbidden');
    }
    if (method !== 'ingest' && method !== 'withdraw') {
      throw new ProviderError('unsupported_method');
    }
  }

  handle(context, method, payload) {
    const safeContext = structuredClone(context);
    const safePayload = structuredClone(payload);
    this.#authorize(safeContext, method, safePayload);
    return this.#serial(async () => {
      if (!this.#ready) throw new ProviderError('unavailable');
      this.#checkJournal();
      if (method === 'ingest') return this.#ingest(safePayload);
      return this.#withdraw(safePayload);
    });
  }

  async #ingest(envelope) {
    const decision = decideIngest(this.state, envelope, { contractMessage: 'envelope.managed' });
    if (decision.fence) await this.#append([{ type: 'fence', since: decision.fence.since }]);
    if (decision.kind === 'invalid') throw new ProviderError('invalid_request');
    if (decision.refused) this.state.noteRefusal(decision.refused.operationId, decision.refused.dedup);
    if (decision.kind === 'receipt') return decision.receipt;
    if (decision.record) this.state.apply(decision.record);
    return decision.receipt;
  }

  async #withdraw(body) {
    const decision = decideWithdrawal(this.state, body);
    if (decision.kind === 'invalid') throw new ProviderError('invalid_request');
    if (decision.kind === 'replay') return decision.receipt;
    if (decision.record) this.state.apply(decision.record);
    return decision.receipt;
  }
}

const COLLECTION_CHECKPOINTS_DDL = `create table if not exists atum_knowledge_private.collection_checkpoints (
          principal uuid not null,
          source text not null check (length(source) between 1 and 128),
          cursor text not null check (length(cursor) between 1 and 524288),
          revision bigint not null default 1 check (revision >= 1),
          updated_at timestamptz not null default clock_timestamp(),
          primary key (principal, source));`;

/**
 * Durable per-account Postgres journal & checkpoint store (`atum_knowledge_private`).
 * Mirrors the exact binding, advisory-lock, non-privileged-role, and CAS guarantees
 * of the account journal without requiring a managed-brain recall engine.
 */
export class PostgresCollectorJournal extends PostgresKnowledgeJournalBase {
  constructor({ principal, databaseUrl, postgresImpl }) {
    super({ principal, databaseUrl, extraBootstrapSql: COLLECTION_CHECKPOINTS_DDL, postgresImpl });
  }

  async readCollectionCheckpoint(source) {
    this.assertAvailable();
    const key = checkpointSource(source);
    try {
      const [row] = await this._connection`select cursor, revision from atum_knowledge_private.collection_checkpoints
        where principal = ${this._principal} and source = ${key}`;
      return row ? { cursor: row.cursor, revision: Number(row.revision) } : null;
    } catch (error) {
      throw unavailable(error);
    }
  }

  async compareAndSetCollectionCheckpoint({ source, expectedCursor, expectedRevision, nextCursor }) {
    this.assertAvailable();
    const key = checkpointSource(source);
    const next = checkpointCursor(nextCursor);
    if (expectedRevision === null) {
      if (expectedCursor !== null) throw new ProviderError('invalid_checkpoint_revision');
      try {
        const [row] = await this._connection`insert into atum_knowledge_private.collection_checkpoints
          (principal, source, cursor) values (${this._principal}, ${key}, ${next})
          on conflict (principal, source) do nothing returning cursor, revision`;
        return row ? { cursor: row.cursor, revision: Number(row.revision) } : null;
      } catch (error) {
        throw unavailable(error);
      }
    }
    const revision = checkpointRevision(expectedRevision);
    const expected = checkpointCursor(expectedCursor);
    try {
      const [row] = await this._connection`update atum_knowledge_private.collection_checkpoints
        set cursor = ${next}, revision = revision + 1, updated_at = clock_timestamp()
        where principal = ${this._principal} and source = ${key}
          and cursor = ${expected} and revision = ${revision}
        returning cursor, revision`;
      return row ? { cursor: row.cursor, revision: Number(row.revision) } : null;
    } catch (error) {
      throw unavailable(error);
    }
  }
}

/**
 * Crash-durable, lock-protected file checkpoint/fence journal inside an operator-owned
 * 0700 directory (`ATUM_MATRIX_COLLECTOR_STATE_DIR`).
 */
export class FileCollectorJournal {
  #principal;
  #stateDir;
  #filePath;
  #lockPath;
  #lock = null;
  #open = false;
  #checkpoints = new Map();
  #fence = { active: false, since: null };

  constructor({ principal, stateDir }) {
    this.#principal = principalId(principal);
    this.#stateDir = stateDir;
    this.#filePath = join(stateDir, `${this.#principal}.collector-state.json`);
    this.#lockPath = join(stateDir, `${this.#principal}.collector.lock`);
  }

  assertAvailable() {
    if (!this.#open || !this.#lock) throw new ProviderError('journal_unavailable');
  }

  async open() {
    try {
      await validatePrivateDirectory(this.#stateDir);
      this.#lock = acquireOwnerLock(this.#lockPath, {
        live: (holder) => holder.hostname !== hostname() || processAlive(holder.pid),
      });
      this.#checkpoints = new Map();
      this.#fence = { active: false, since: null };

      let handle = null;
      try {
        handle = await fsOpen(this.#filePath, fsConstants.O_RDONLY | O_NOFOLLOW);
      } catch (error) {
        if (error?.code !== 'ENOENT') throw new ProviderError('journal_unavailable');
      }

      if (handle) {
        try {
          const stat = await handle.stat();
          if (!stat.isFile() || stat.size === 0 || stat.size > MAX_STATE_FILE_BYTES || !privateStatValid(stat)) {
            throw new ProviderError('invalid_checkpoint');
          }
          const raw = await handle.readFile('utf8');
          let parsed;
          try { parsed = JSON.parse(raw); } catch { throw new ProviderError('invalid_checkpoint'); }
          if (!isRecord(parsed) || parsed.version !== 1 || typeof parsed.principal !== 'string') {
            throw new ProviderError('invalid_checkpoint');
          }
          if (parsed.principal !== this.#principal) {
            throw new ProviderError('database_owner_mismatch');
          }
          if (!isRecord(parsed.checkpoints)) throw new ProviderError('invalid_checkpoint');
          for (const [src, row] of Object.entries(parsed.checkpoints)) {
            checkpointSource(src);
            if (!isRecord(row)) throw new ProviderError('invalid_checkpoint');
            checkpointCursor(row.cursor);
            checkpointRevision(row.revision);
            this.#checkpoints.set(src, { cursor: row.cursor, revision: row.revision });
          }
          if (parsed.fence !== undefined) {
            if (!isRecord(parsed.fence) || typeof parsed.fence.active !== 'boolean'
              || !(parsed.fence.since === null || isNonNegInt(parsed.fence.since))
              || parsed.fence.active !== (parsed.fence.since !== null)) {
              throw new ProviderError('invalid_checkpoint');
            }
            this.#fence = { active: parsed.fence.active, since: parsed.fence.since };
          }
        } finally {
          await handle.close();
        }
      }

      this.#open = true;
      return this.#fence.active ? [{ type: 'fence', since: this.#fence.since }] : [];
    } catch (error) {
      await this.close();
      throw error instanceof ProviderError ? error : new ProviderError('journal_unavailable');
    }
  }

  async #persist() {
    this.assertAvailable();
    const checkpoints = {};
    for (const [src, row] of this.#checkpoints) checkpoints[src] = { ...row };
    await writeJsonAtomicDurable(this.#filePath, {
      version: 1,
      principal: this.#principal,
      checkpoints,
      fence: { ...this.#fence },
    });
  }

  async append(records) {
    this.assertAvailable();
    let fenceChanged = false;
    for (const record of records) {
      if (record?.type === 'fence' && isNonNegInt(record.since)) {
        if (!this.#fence.active || record.since < this.#fence.since) {
          this.#fence = { active: true, since: record.since };
          fenceChanged = true;
        }
      }
    }
    if (fenceChanged) await this.#persist();
  }

  async readCollectionCheckpoint(source) {
    this.assertAvailable();
    const key = checkpointSource(source);
    const row = this.#checkpoints.get(key);
    return row ? { ...row } : null;
  }

  async compareAndSetCollectionCheckpoint({ source, expectedCursor, expectedRevision, nextCursor }) {
    this.assertAvailable();
    const key = checkpointSource(source);
    const next = checkpointCursor(nextCursor);
    const current = this.#checkpoints.get(key) ?? null;
    if (expectedRevision === null) {
      if (expectedCursor !== null) throw new ProviderError('invalid_checkpoint_revision');
      if (current) return null;
      const updated = { cursor: next, revision: 1 };
      this.#checkpoints.set(key, updated);
      try {
        await this.#persist();
      } catch (error) {
        this.#checkpoints.delete(key);
        throw error;
      }
      return { ...updated };
    }
    const revision = checkpointRevision(expectedRevision);
    const expected = checkpointCursor(expectedCursor);
    if (!current || current.cursor !== expected || current.revision !== revision) return null;
    const updated = { cursor: next, revision: current.revision + 1 };
    this.#checkpoints.set(key, updated);
    try {
      await this.#persist();
    } catch (error) {
      this.#checkpoints.set(key, current);
      throw error;
    }
    return { ...updated };
  }

  async close() {
    this.#open = false;
    const lock = this.#lock;
    this.#lock = null;
    lock?.release?.();
  }
}

const checkSignal = (signal) => {
  if (signal?.aborted) throw new ProviderError('aborted');
};

/**
 * Control-fenced collector pool backed by private JSON config (`ATUM_MANAGED_BRAIN_CONFIG`):
 * 0259 `PostgresMemoryControl` + per-account `PostgresCollectorJournal` + `CollectorBrain`.
 */
export async function createPostgresCollectorRuntime(configPath, { controlFactory, journalFactory, expectedOwner, signal: startupSignal, reconcileDisabled } = {}) {
  const config = await readRuntimeConfig(configPath);
  const control = controlFactory
    ? controlFactory({ databaseUrl: config.controlDatabaseUrl })
    : new PostgresMemoryControl({ databaseUrl: config.controlDatabaseUrl });
  // Postgres.js reserved connections do not accept an AbortSignal. Close the
  // dedicated control pool on cancellation so even a lost reply is bounded.
  let closingControl;
  const closeControl = () => (closingControl ??= Promise.resolve().then(() => control.close()));
  const controlCall = async (signal, work) => {
    checkSignal(signal);
    const cancel = () => { void closeControl().catch(() => {}); };
    signal?.addEventListener('abort', cancel, { once: true });
    try {
      const result = await work();
      checkSignal(signal);
      return result;
    } finally {
      signal?.removeEventListener('abort', cancel);
    }
  };
  try {
    await controlCall(startupSignal, () => control.open());
  } catch (error) {
    await closeControl();
    throw error;
  }

  const entries = new Map();
  let closed = false;
  const maxAccounts = config.maxAccounts ?? 16;

  const retire = (owner, entry) => {
    if (entry.closing) return entry.closing;
    entry.controller.abort();
    entry.closing = (async () => {
      try {
        await entry.ready?.catch(() => {});
        await entry.brain?.stop();
      } finally {
        if (entries.get(owner) === entry) entries.delete(owner);
      }
    })();
    entry.closing.catch(() => {});
    return entry.closing;
  };

  const unsubscribe = typeof control.subscribe === 'function'
    ? control.subscribe((event) => {
      for (const [owner, entry] of entries) {
        if (!event || (event.owner === owner && event.revision !== entry.revision)) {
          void retire(owner, entry);
        }
      }
    })
    : () => {};

  const allowed = async (owner, revision, signal) => {
    checkSignal(signal);
    if (closed) throw new ProviderError('memory_unavailable');
    const state = await controlCall(signal, () => control.read(owner));
    checkSignal(signal);
    if (!state || state.state !== 'on' || (revision !== undefined && state.revision !== revision)) {
      const entry = entries.get(owner);
      // This check also runs inside entry.ready, which retirement must drain.
      if (entry) void retire(owner, entry);
      throw new ProviderError('memory_off');
    }
    return state;
  };

  const binding = (owner) => {
    const account = config.accounts[principalId(owner)];
    if (!account) throw new ProviderError('memory_not_bound');
    return account;
  };

  const getEntry = async (owner, revision, signal) => {
    checkSignal(signal);
    let entry = entries.get(owner);
    if (entry && (entry.revision !== revision || entry.controller.signal.aborted)) {
      await retire(owner, entry);
      entry = null;
    }
    if (!entry) {
      if (entries.size >= maxAccounts) {
        const idle = [...entries]
          .filter(([, value]) => value.users === 0 && !value.closing)
          .sort((a, b) => a[1].touched - b[1].touched)[0];
        if (!idle) throw new ProviderError('memory_capacity');
        await retire(...idle);
        return getEntry(owner, revision, signal);
      }
      entry = {
        users: 0,
        touched: Date.now(),
        revision,
        controller: new AbortController(),
        ready: null,
        closing: null,
        brain: null,
      };
      entries.set(owner, entry);
      entry.ready = (async () => {
        const account = binding(owner);
        const journal = journalFactory
          ? journalFactory({ principal: owner, databaseUrl: account.databaseUrl })
          : new PostgresCollectorJournal({ principal: owner, databaseUrl: account.databaseUrl });
        const brain = new CollectorBrain({ principal: owner, journal });
        entry.brain = brain;
        checkSignal(entry.controller.signal);
        entry.controller.signal.addEventListener('abort', () => journal.interrupt?.(), { once: true });
        await brain.start();
        await allowed(owner, revision, entry.controller.signal);
      })();
      entry.ready.catch(() => { void retire(owner, entry); });
    }
    if (entry.revision !== revision || entry.controller.signal.aborted) {
      throw new ProviderError('memory_unavailable');
    }
    entry.users += 1;
    return entry;
  };

  const pool = {
    async use(owner, work, { signal } = {}) {
      principalId(owner);
      binding(owner);
      const state = await allowed(owner, undefined, signal);
      const entry = await getEntry(owner, state.revision, signal);
      const cancel = () => { void retire(owner, entry); };
      signal?.addEventListener('abort', cancel, { once: true });
      if (signal?.aborted) cancel();
      try {
        await entry.ready;
        checkSignal(entry.controller.signal);
        const result = await work(entry.brain, entry.controller.signal);
        checkSignal(entry.controller.signal);
        await allowed(owner, state.revision, signal);
        checkSignal(entry.controller.signal);
        if (entry.users === 1 && entry.brain?.state?.objects?.size > 5_000) {
          await retire(owner, entry);
        }
        return result;
      } catch (error) {
        if (error?.code === 'journal_unavailable' || error?.code === 'unavailable' || entry.controller.signal.aborted) {
          void retire(owner, entry);
        }
        throw error;
      } finally {
        signal?.removeEventListener('abort', cancel);
        entry.users -= 1;
        entry.touched = Date.now();
      }
    },
    async close() {
      closed = true;
      unsubscribe();
      await Promise.all([...entries].map(([owner, entry]) => retire(owner, entry)));
    },
  };

  return {
    control: {
      async read(owner, { signal } = {}) {
        // An unbound job is a configuration error even if its gate is absent.
        if ((expectedOwner && expectedOwner !== owner) || !config.accounts[principalId(owner)]) {
          throw new ProviderError('owner_not_bound');
        }
        const state = await controlCall(signal, () => control.read(owner));
        const entry = entries.get(owner);
        if (entry && (!state || state.state !== 'on' || state.revision !== entry.revision)) {
          if (entry.users === 0) await retire(owner, entry);
          else void retire(owner, entry);
        }
        // Off cycles skip the sink but must still revoke clients and purge terminal withdrawals.
        if (state?.state !== 'on') await reconcileDisabled?.(owner, signal);
        return state;
      },
    },
    pool,
    close: async () => {
      try { await pool.close(); }
      finally { await closeControl(); }
    },
  };
}

async function parseDriveBrainSinkConfig(env = {}) {
  const rawExpectedOwner = typeof env.ATUM_MATRIX_BRAIN_INGEST_OWNER === 'string'
    ? env.ATUM_MATRIX_BRAIN_INGEST_OWNER.trim()
    : '';
  const config = typeof env.ATUM_MATRIX_BRAIN_CONFIG === 'string'
    ? env.ATUM_MATRIX_BRAIN_CONFIG.trim()
    : '';
  if (!config || !isAbsolute(config)) {
    throw new ProviderError('memory_configuration');
  }
  let matrix;
  try { ({ matrix } = JSON.parse(await readFile(config, 'utf8'))); }
  catch { throw new ProviderError('memory_configuration'); }
  if (!matrix?.owner || matrix.enabled === false || (rawExpectedOwner && rawExpectedOwner !== matrix.owner)) {
    throw new ProviderError('memory_configuration');
  }
  return { expectedOwner: principalId(matrix.owner) };
}

/**
 * Standalone Drive Brain CLI sink collector runtime:
 * - Requires Drive Brain CLI config (`ATUM_MATRIX_BRAIN_CONFIG` + `cliControl`)
 *   AND a durable operator-owned 0700 checkpoint directory (`ATUM_MATRIX_COLLECTOR_STATE_DIR`).
 * - `control.read(owner)` delegates directly to `cliControl(owner, signal)` (`matrix-control status`).
 */
export async function createDriveBrainSinkCollectorRuntime(env = {}, { cliControl } = {}) {
  const { expectedOwner } = await parseDriveBrainSinkConfig(env);
  if (typeof cliControl !== 'function') throw new ProviderError('memory_configuration');
  const rawStateDir = typeof env.ATUM_MATRIX_COLLECTOR_STATE_DIR === 'string' ? env.ATUM_MATRIX_COLLECTOR_STATE_DIR.trim() : '';
  if (!rawStateDir) {
    throw new ProviderError('memory_configuration');
  }
  const stateDir = await validatePrivateDirectory(rawStateDir);

  const entries = new Map();
  let closed = false;

  const retireOwner = async (owner) => {
    const entry = entries.get(owner);
    if (!entry) return;
    entry.controller.abort();
    if (entry.users > 0) {
      entry.stale = true;
      return;
    }
    entries.delete(owner);
    await entry.ready?.catch(() => {});
    await entry.brain.stop();
  };

  const probeControl = async (owner, signal) => {
    principalId(owner);
    if (closed) throw new ProviderError('memory_unavailable');
    if (expectedOwner && expectedOwner !== owner) {
      throw new ProviderError('owner_not_bound');
    }
    checkSignal(signal);
    const state = await cliControl(owner, signal);
    const entry = entries.get(owner);
    if (state?.state !== 'on' || (entry && entry.revision !== state.revision)) await retireOwner(owner);
    return state;
  };

  const control = {
    read(owner, options = {}) {
      return probeControl(owner, options?.signal);
    },
  };

  const getEntry = async (owner, revision) => {
    if (closed) throw new ProviderError('memory_unavailable');
    let entry = entries.get(owner);
    if (!entry) {
      const journal = new FileCollectorJournal({ principal: owner, stateDir });
      const brain = new CollectorBrain({ principal: owner, journal });
      entry = { brain, revision, controller: new AbortController(), ready: null, users: 0, stale: false };
      entries.set(owner, entry);
      entry.ready = brain.start().catch((error) => {
        if (entries.get(owner) === entry) entries.delete(owner);
        throw error;
      });
    }
    await entry.ready;
    if (closed || entry.stale || entry.revision !== revision || entries.get(owner) !== entry) {
      throw new ProviderError('memory_unavailable');
    }
    return entry;
  };

  const pool = {
    async use(owner, work, { signal } = {}) {
      principalId(owner);
      if (closed) throw new ProviderError('memory_unavailable');
      if (expectedOwner && expectedOwner !== owner) {
        throw new ProviderError('memory_not_bound');
      }
      checkSignal(signal);
      let state;
      try {
        state = await probeControl(owner, signal);
      } catch (error) {
        if (error?.code === 'owner_not_bound') throw new ProviderError('memory_not_bound');
        throw error;
      }
      if (!state || state.state !== 'on' || !isPosInt(state.revision)) {
        throw new ProviderError('memory_off');
      }
      const entry = await getEntry(owner, state.revision);
      entry.users += 1;
      const leaseSignal = signal ? AbortSignal.any([signal, entry.controller.signal]) : entry.controller.signal;
      try {
        checkSignal(leaseSignal);
        const result = await work(entry.brain, leaseSignal);
        checkSignal(leaseSignal);
        if (entry.brain.state?.objects?.size > 5_000) {
          entry.stale = true;
        }
        return result;
      } catch (error) {
        if (error?.code === 'journal_unavailable' || error?.code === 'unavailable' || leaseSignal.aborted) {
          entry.stale = true;
        }
        throw error;
      } finally {
        entry.users -= 1;
        if (entry.stale && entry.users === 0 && entries.get(owner) === entry) {
          await retireOwner(owner).catch(() => {});
        }
      }
    },
    async close() {
      closed = true;
      const active = [...entries.values()];
      entries.clear();
      await Promise.all(active.map(async (entry) => {
        entry.controller.abort();
        await entry.ready?.catch(() => {});
        await entry.brain.stop();
      }));
    },
  };

  return {
    control,
    pool,
    close: () => pool.close(),
  };
}

/**
 * Default standalone collector runtime loader for `scripts/matrix-authority/memory-collector-once.mjs`.
 * Independent of Shell's fail-closed `managed-brain-runtime.ts` recall stub.
 * Requires a configured Drive Brain CLI sink (`ATUM_MATRIX_BRAIN_CONFIG`) paired with either
 * Postgres checkpoints (`ATUM_MANAGED_BRAIN_CONFIG`) or a private 0700 file checkpoint dir
 * (`ATUM_MATRIX_COLLECTOR_STATE_DIR`).
 * Returns `null` when genuinely unconfigured; throws `ProviderError` on invalid/partial config.
 */
export async function createStandaloneCollectorRuntime(env = {}, options = {}) {
  const configPath = typeof env.ATUM_MANAGED_BRAIN_CONFIG === 'string'
    ? env.ATUM_MANAGED_BRAIN_CONFIG.trim()
    : '';
  if (configPath) {
    const { expectedOwner } = await parseDriveBrainSinkConfig(env);
    if (typeof options.cliControl !== 'function') throw new ProviderError('memory_configuration');
    return createPostgresCollectorRuntime(configPath, {
      ...options, expectedOwner, reconcileDisabled: options.cliControl,
    });
  }
  const hasSinkEnv = [
    env.ATUM_MATRIX_BRAIN_CONFIG,
    env.ATUM_MATRIX_BRAIN_INGEST_URL,
    env.ATUM_MATRIX_BRAIN_INGEST_TOKEN,
    env.ATUM_MATRIX_BRAIN_INGEST_TOKEN_FILE,
    env.ATUM_MATRIX_BRAIN_INGEST_OWNER,
    env.ATUM_MATRIX_COLLECTOR_STATE_DIR,
  ].some((value) => typeof value === 'string' && value.trim().length > 0);
  if (!hasSinkEnv) return null;
  return createDriveBrainSinkCollectorRuntime(env, options);
}
