import { performance } from 'node:perf_hooks'
import { deserialize, serialize } from 'node:v8'

import { IDBFactory, IDBTransaction } from 'fake-indexeddb'

import { readSealedFiles, removeDurably, seal, sealedLabel, sealedPath, unseal, writeDurably } from './sealed-file.ts'

/**
 * IndexedDB for a headless Matrix engine under Node, durable at every commit.
 *
 * The engine (apps/desktop/src/matrix/sdk.ts) keeps its sync store in IndexedDB, and the
 * Rust crypto store that `initRustCrypto` opens by name lives there too, with no injection
 * point. Node has no IndexedDB. This is fake-indexeddb, the
 * implementation matrix-js-sdk's own tests run the Rust crypto store on, made durable:
 *
 * - **At every committed write transaction**, before its `complete` event reaches anyone,
 *   the whole database is written as one sealed file (sealed-file.ts): encrypted under the
 *   executor's workload key, atomic, fsynced. Nothing the engine has seen committed is lost
 *   by a crash, and a crash never leaves half a transaction: the file holds the state before
 *   the commit or after it. The crypto store depends on this: it stores its account (the
 *   device's identity keys) before uploading them, and a device whose identity keys were
 *   lost would be a new identity behind the same device ID.
 * - **If a write fails**, `onFatal` runs before the commit is observed. Its default ends the
 *   process; a restart restores the last durable state, as if the commit never happened.
 * - **At start**, every sealed database is restored before the engine opens anything, and a
 *   file that fails to open stops the start: no silent fresh identity.
 * - A deleted database's file is removed before the deletion is reported.
 * - Read-only transactions write nothing.
 *
 * Cost: each write commit rewrites that database in full. One agent's databases are small,
 * and `stats()` says what it costs; incremental writes are the upgrade path
 * if they grow.
 *
 * This reads fake-indexeddb's internal structures to take a synchronous image at commit
 * time, so its version is pinned exactly (6.2.5) and the tests cover the round trip.
 * Restoring uses only the public API.
 */

const PURPOSE = 'idb'
const FORMAT = 1

interface RawIndex {
  name: string
  keyPath: string | string[]
  multiEntry: boolean
  unique: boolean
  deleted: boolean
}

interface RawObjectStore {
  name: string
  keyPath: string | string[] | null
  autoIncrement: boolean
  deleted: boolean
  keyGenerator: { num: number } | null
  rawIndexes: Map<string, RawIndex>
  records: { values(): Iterable<{ key: unknown; value: unknown }> }
}

interface RawDatabase {
  name: string
  version: number
  rawObjectStores: Map<string, RawObjectStore>
  transactions: { _state: string }[]
}

interface IndexImage {
  name: string
  keyPath: string | string[]
  multiEntry: boolean
  unique: boolean
}

interface StoreImage {
  name: string
  keyPath: string | string[] | null
  autoIncrement: boolean
  keyGenerator: number | null
  indexes: IndexImage[]
  records: [unknown, unknown][]
}

interface DatabaseImage {
  format: typeof FORMAT
  name: string
  version: number
  stores: StoreImage[]
}

export interface DurableIndexedDBStats {
  /** Databases restored at start, and how long that took. */
  restored: number
  restoreMs: number
  /** Committed write transactions made durable, and what they cost. */
  persists: number
  bytes: number
  largestBytes: number
  totalMs: number
  slowestMs: number
  /** Recent commit timings retained only for bounded local proof/health percentiles. */
  commitLatencyMs: number[]
}

export interface DurableIndexedDBOptions {
  /** A private directory (0700) holding this executor's sealed files. */
  directory: string
  /** The executor's workload key (sealed-file.ts `workloadKey`). */
  key: Buffer
  /** A commit could not be made durable. It must not return normally, or the commit would
   * be observed as durable. The default ends the process. */
  onFatal?: (error: unknown) => never
}

export interface DurableIndexedDB {
  readonly factory: IDBFactory
  stats(): DurableIndexedDBStats
  /** Stop writing. Only after the engine has stopped: a later commit would not be durable. */
  close(): void
}

function endProcess(): never {
  process.stderr.write('durable_indexeddb_write_failed\n')
  process.exit(70)
}

function imageOf(raw: RawDatabase): DatabaseImage {
  const stores: StoreImage[] = []

  for (const store of raw.rawObjectStores.values()) {
    if (store.deleted) {
      continue
    }

    const records: [unknown, unknown][] = []

    for (const record of store.records.values()) {
      records.push([record.key, record.value])
    }

    stores.push({
      name: store.name,
      keyPath: store.keyPath,
      autoIncrement: store.autoIncrement,
      keyGenerator: store.keyGenerator ? store.keyGenerator.num : null,
      indexes: [...store.rawIndexes.values()]
        .filter(index => !index.deleted)
        .map(index => ({
          name: index.name,
          keyPath: index.keyPath,
          multiEntry: index.multiEntry,
          unique: index.unique
        })),
      records
    })
  }

  return { format: FORMAT, name: raw.name, version: raw.version, stores }
}

/** Decrypt and check one sealed database: it must name itself as its label says. */
function readImage(key: Buffer, label: string, sealed: Buffer): DatabaseImage {
  const image = deserialize(unseal(key, PURPOSE, label, sealed)) as DatabaseImage

  if (
    image?.format !== FORMAT ||
    typeof image.name !== 'string' ||
    sealedLabel(PURPOSE, image.name) !== label ||
    !Number.isInteger(image.version) ||
    image.version < 1 ||
    !Array.isArray(image.stores)
  ) {
    throw new Error('durable_indexeddb_image_invalid')
  }

  return image
}

function restore(factory: IDBFactory, image: DatabaseImage): Promise<void> {
  return new Promise((resolve, reject) => {
    const request = factory.open(image.name, image.version)

    request.onupgradeneeded = () => {
      const database = request.result

      for (const store of image.stores) {
        const objectStore = database.createObjectStore(
          store.name,
          store.keyPath === null
            ? { autoIncrement: store.autoIncrement }
            : { keyPath: store.keyPath, autoIncrement: store.autoIncrement }
        )

        for (const index of store.indexes) {
          objectStore.createIndex(index.name, index.keyPath, { unique: index.unique, multiEntry: index.multiEntry })
        }

        for (const [key, value] of store.records) {
          if (store.keyPath === null) {
            objectStore.put(value, key as IDBValidKey)
          } else {
            objectStore.put(value)
          }
        }

        // The generator continues where it was, even past records deleted at the top.
        const raw = (objectStore as unknown as { _rawObjectStore: RawObjectStore })._rawObjectStore

        if (store.keyGenerator !== null && raw.keyGenerator) {
          raw.keyGenerator.num = store.keyGenerator
        }
      }
    }

    request.onsuccess = () => {
      request.result.close()
      resolve()
    }

    request.onerror = () => reject(new Error('durable_indexeddb_restore_failed'))
    request.onblocked = () => reject(new Error('durable_indexeddb_restore_failed'))
  })
}

class Durable implements DurableIndexedDB {
  readonly factory = new IDBFactory()
  private readonly databases = (this.factory as unknown as { _databases: Map<string, RawDatabase> })._databases
  private restoring = true
  private closed = false
  private readonly counters: DurableIndexedDBStats = {
    restored: 0,
    restoreMs: 0,
    persists: 0,
    bytes: 0,
    largestBytes: 0,
    totalMs: 0,
    slowestMs: 0,
    commitLatencyMs: []
  }

  constructor(private readonly options: DurableIndexedDBOptions) {
    const deleteDatabase = this.factory.deleteDatabase.bind(this.factory)

    // The file goes before anyone hears the deletion succeeded, so a crash can't bring a
    // deleted database back.
    this.factory.deleteDatabase = (name: string) => {
      const request = deleteDatabase(name)
      const dispatch = request.dispatchEvent.bind(request)

      request.dispatchEvent = (event: Event) => {
        if (event.type === 'success') {
          // Remove the file before anyone hears the deletion succeeded — even after close,
          // so a crash can never resurrect a deleted database. If the removal cannot be made
          // durable, the deletion is not reported (the process ends, or a custom onFatal
          // returns and we skip the success event).
          if (
            !this.guard(() =>
              removeDurably(sealedPath(this.options.directory, PURPOSE, sealedLabel(PURPOSE, String(name))))
            )
          ) {
            return false
          }
        }

        return dispatch(event)
      }

      return request
    }
  }

  async start() {
    const started = performance.now()
    // Every file is read and checked before anything is restored: one that fails to open
    // stops the start, rather than leaving the engine to create a new identity.
    const images = readSealedFiles(this.options.directory, PURPOSE).map(file =>
      readImage(this.options.key, file.label, file.sealed)
    )

    for (const image of images) {
      await restore(this.factory, image)
      this.counters.restored++
    }

    this.counters.restoreMs = performance.now() - started
    this.restoring = false
  }

  owns(raw: RawDatabase | undefined): raw is RawDatabase {
    return raw !== undefined && this.databases.get(raw.name) === raw
  }

  /** Persist a committed write transaction. Returns true when the caller may deliver the
   * `complete` event, false only when the write could not be made durable AND a custom
   * onFatal chose to return (the default onFatal ends the process, so it never returns). A
   * false result means the commit must NOT be observed: the hook skips the dispatch. */
  committed(raw: RawDatabase): boolean {
    // A new database whose first upgrade failed has nothing to keep.
    if (this.restoring || this.closed || raw.version === 0) {
      return true
    }

    // A shape the pinned fake-indexeddb no longer provides is a drift the parity test should
    // have caught; at runtime it is fatal, never a silent skip that observes an unpersisted
    // commit.
    if (typeof raw.name !== 'string' || !(raw.rawObjectStores instanceof Map)) {
      ;(this.options.onFatal ?? endProcess)(new Error('durable_indexeddb_internals_changed'))
      return false
    }

    const started = performance.now()
    let bytes = 0

    if (
      !this.guard(() => {
        const label = sealedLabel(PURPOSE, raw.name)
        const sealed = seal(this.options.key, PURPOSE, label, serialize(imageOf(raw)))
        writeDurably(sealedPath(this.options.directory, PURPOSE, label), sealed)
        bytes = sealed.length
      })
    ) {
      return false
    }

    const elapsed = performance.now() - started
    this.counters.persists++
    this.counters.bytes += bytes
    this.counters.largestBytes = Math.max(this.counters.largestBytes, bytes)
    this.counters.totalMs += elapsed
    this.counters.slowestMs = Math.max(this.counters.slowestMs, elapsed)
    this.counters.commitLatencyMs.push(elapsed)
    if (this.counters.commitLatencyMs.length > 4096) this.counters.commitLatencyMs.shift()

    return true
  }

  /** Run a durable step. Returns true on success; on failure it invokes onFatal, and if that
   * returns (a custom handler; the default ends the process) it returns false so the caller
   * does not observe the failed commit. */
  private guard(step: () => void): boolean {
    try {
      step()

      return true
    } catch (error) {
      ;(this.options.onFatal ?? endProcess)(error)

      return false
    }
  }

  stats(): DurableIndexedDBStats {
    return { ...this.counters, commitLatencyMs: [...this.counters.commitLatencyMs] }
  }

  close() {
    this.closed = true
    owners.delete(this)
  }
}

const owners = new Set<Durable>()
let hooked = false

/** One hook for the process: a committed write transaction of a durable factory is written
 * before its `complete` event is dispatched to any listener. */
function hookCommits() {
  if (hooked) {
    return
  }

  hooked = true
  const prototype = IDBTransaction.prototype as unknown as {
    dispatchEvent(this: { mode: string; _state: string; db?: { _rawDatabase?: RawDatabase } }, event: Event): boolean
  }

  const dispatch = prototype.dispatchEvent

  prototype.dispatchEvent = function (event) {
    if (event.type === 'complete' && this.mode !== 'readonly' && this.db) {
      const raw = this.db._rawDatabase

      // Every real fake-indexeddb database exposes `_rawDatabase`. Its absence means the
      // library's internals changed under the pin — fail closed rather than silently
      // dispatch a `complete` for a write nothing persisted.
      if (raw === undefined) {
        process.stderr.write('durable_indexeddb_internals_changed\n')
        process.exit(70)
      }

      for (const owner of owners) {
        if (owner.owns(raw)) {
          // A write that could not be made durable must not be observed: skip the dispatch.
          if (!owner.committed(raw)) {
            return false
          }
        }
      }
    }

    try {
      return dispatch.call(this, event)
    } finally {
      const raw = this.db?._rawDatabase
      // The pinned implementation keeps completed transactions in its scheduler,
      // retaining their rollback images and listeners indefinitely. Only release
      // this transaction after its terminal handlers ran; queued work (including
      // abort events for other transactions) must keep its scheduler references.
      if (
        (event.type === 'complete' || event.type === 'abort') &&
        this._state === 'finished' &&
        raw &&
        [...owners].some(owner => owner.owns(raw))
      ) {
        const index = raw.transactions.indexOf(this)
        if (index !== -1) raw.transactions.splice(index, 1)
      }
    }
  }
}

/**
 * The fake-indexeddb internals this module reads, checked once so a version bump that renamed
 * one of them fails loudly here (and in the parity test) instead of degrading silently at
 * runtime. It creates a throwaway database on a private factory, so it persists nothing.
 */
export async function assertFakeIndexedDBShape(): Promise<void> {
  const factory = new IDBFactory()

  if (!((factory as unknown as { _databases?: unknown })._databases instanceof Map)) {
    throw new Error('durable_indexeddb_internals_changed:_databases')
  }

  const database = await new Promise<IDBDatabase>((resolve, reject) => {
    const request = factory.open('__atum_shape__', 1)
    request.onupgradeneeded = () => request.result.createObjectStore('s', { autoIncrement: true })
    request.onsuccess = () => resolve(request.result)
    request.onerror = () => reject(request.error)
  })

  const raw = (database as unknown as { _rawDatabase?: RawDatabase })._rawDatabase

  if (
    !raw ||
    typeof raw.name !== 'string' ||
    !(raw.rawObjectStores instanceof Map) ||
    !Array.isArray(raw.transactions)
  ) {
    throw new Error('durable_indexeddb_internals_changed:_rawDatabase')
  }

  const store = raw.rawObjectStores.get('s')

  if (!store || typeof store.records?.values !== 'function' || !('keyGenerator' in store)) {
    throw new Error('durable_indexeddb_internals_changed:objectStore')
  }

  database.close()
}

/**
 * Open the durable IndexedDB of one executor: restore every database it holds, then keep
 * each committed write durable. Rejects, restoring nothing, if any file fails to open or if
 * the pinned fake-indexeddb's internals have changed.
 */
export async function openDurableIndexedDB(options: DurableIndexedDBOptions): Promise<DurableIndexedDB> {
  hookCommits()
  await assertFakeIndexedDBShape()
  const durable = new Durable(options)
  owners.add(durable)

  try {
    await durable.start()
  } catch (error) {
    durable.close()
    throw error
  }

  return durable
}
