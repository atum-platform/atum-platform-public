import { chmodSync, mkdirSync, statSync } from 'node:fs'
import path from 'node:path'

import {
  IDBCursor,
  IDBCursorWithValue,
  IDBDatabase,
  IDBFactory,
  IDBIndex,
  IDBKeyRange,
  IDBObjectStore,
  IDBOpenDBRequest,
  IDBRequest,
  IDBTransaction,
  IDBVersionChangeEvent
} from 'fake-indexeddb'

import { type DurableIndexedDB, openDurableIndexedDB } from './durable-indexeddb.ts'
import { DurableLocalStorage } from './durable-local-storage.ts'
import { removeInterruptedWrites, workloadKey } from './sealed-file.ts'
import { acquireWriterLock, type WriterLock } from './writer-lock.ts'

/**
 * Headless Web environment. Node 22 has everything except IndexedDB and
 * `localStorage`; this installs both, durable and sealed under the executor's workload key,
 * and refuses to start where anything else is missing.
 *
 * One process hosts one engine: these are process globals, and an engine's IndexedDB and
 * `localStorage` are its own. The executor's store directory has one writer at a time
 * (writer-lock.ts).
 */

export interface NodeWebEnvironmentOptions {
  /** The executor's private store directory. Created 0700 if missing; refused if others can
   * read it. */
  directory: string
  /** The executor's 32-byte workload key. */
  key: Uint8Array
  /** See DurableIndexedDBOptions.onFatal. */
  onFatal?: (error: unknown) => never
}

export interface NodeWebEnvironment {
  readonly indexedDB: DurableIndexedDB
  readonly localStorage: DurableLocalStorage
  /** Release the store's writer lock. After the engine has stopped. */
  release(): void
}

const REQUIRED_GLOBALS = [
  'fetch',
  'Request',
  'Response',
  'Headers',
  'ReadableStream',
  'URL',
  'Blob',
  'atob',
  'TextEncoder',
  'TextDecoder',
  'WebAssembly',
  'structuredClone'
] as const

/** What the engine needs besides IndexedDB and `localStorage`; the names of any missing. */
export function missingWebPlatform(scope: Record<string, unknown> = globalThis as unknown as Record<string, unknown>) {
  const missing: string[] = REQUIRED_GLOBALS.filter(name => typeof scope[name] === 'undefined')
  const signal = scope.AbortSignal as { timeout?: unknown; any?: unknown } | undefined
  const crypto = scope.crypto as { subtle?: unknown; getRandomValues?: unknown; randomUUID?: unknown } | undefined

  if (typeof signal?.timeout !== 'function' || typeof signal.any !== 'function') {
    missing.push('AbortSignal.timeout/any')
  }

  if (!crypto?.subtle || typeof crypto.getRandomValues !== 'function' || typeof crypto.randomUUID !== 'function') {
    missing.push('crypto')
  }

  return missing
}

let installed = false

function privateDirectory(directory: string) {
  if (!path.isAbsolute(directory)) {
    throw new Error('store_directory_invalid')
  }

  mkdirSync(directory, { recursive: true, mode: 0o700 })
  const stat = statSync(directory)

  if (!stat.isDirectory() || (typeof process.getuid === 'function' && stat.uid !== process.getuid())) {
    throw new Error('store_directory_invalid')
  }

  // Anything group- or world-accessible is narrowed rather than trusted.
  if ((stat.mode & 0o077) !== 0) {
    chmodSync(directory, 0o700)
  }
}

function define(name: string, value: unknown) {
  Object.defineProperty(globalThis, name, { value, configurable: true, enumerable: false, writable: true })
}

/**
 * Install the engine's environment: restore the executor's IndexedDB and `localStorage`, and
 * set them, with the IndexedDB classes, on `globalThis`. Once per process.
 */
export async function installNodeWebEnvironment(options: NodeWebEnvironmentOptions): Promise<NodeWebEnvironment> {
  if (installed) {
    throw new Error('web_environment_installed')
  }

  const missing = missingWebPlatform()

  if (missing.length > 0) {
    throw new Error(`web_platform_missing:${missing.join(',')}`)
  }

  const key = workloadKey(options.key)
  privateDirectory(options.directory)
  let lock: WriterLock | undefined = acquireWriterLock(options.directory)

  try {
    removeInterruptedWrites(options.directory)
    const indexedDB = await openDurableIndexedDB({ directory: options.directory, key, onFatal: options.onFatal })
    const localStorage = new DurableLocalStorage(options.directory, key)

    for (const [name, value] of Object.entries({
      IDBCursor,
      IDBCursorWithValue,
      IDBDatabase,
      IDBFactory,
      IDBIndex,
      IDBKeyRange,
      IDBObjectStore,
      IDBOpenDBRequest,
      IDBRequest,
      IDBTransaction,
      IDBVersionChangeEvent
    })) {
      define(name, value)
    }

    define('indexedDB', indexedDB.factory)
    define('localStorage', localStorage)
    installed = true

    return {
      indexedDB,
      localStorage,
      release() {
        lock?.release()
        lock = undefined
      }
    }
  } catch (error) {
    lock?.release()
    throw error
  }
}
