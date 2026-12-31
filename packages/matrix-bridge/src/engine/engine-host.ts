import { fork } from 'node:child_process'

import type {
  MatrixRefreshResult,
  MatrixSdkConfiguration,
  MatrixSnapshot
} from '@desktop/shared/matrix'
import { MatrixSdkHost } from '@desktop/src/matrix/sdk-host-queue'
import type { DurableIndexedDBStats } from '../web/durable-indexeddb'
import { deriveSecret, workloadKey } from '../web/sealed-file'

import { type ControllerMessage, engineFailureCode, isEngineMessage, refreshResult } from './engine-protocol'

export { createBoundSessionSource, projectSessionResponse, SdkTokenSink } from '../session/sdk-token-sink'
export type {
  BoundSessionSourceOptions,
  SdkTokenSinkOptions,
  SessionAssignment,
  TokenSinkEngine
} from '../session/sdk-token-sink'
export { SessionKeeper, SessionKeeperError } from '../session/session-keeper'

/**
 * The controller's side of one engine process (engine-child.ts): the headless analogue of
 * the desktop main process's per-window `MatrixSdkHost` (apps/desktop/electron/matrix/main.ts).
 * The controller commands the executor's Matrix device through `queue`, exactly as the
 * desktop does, and owns its identity and custody: the account, the refresh, the store and
 * its workload key.
 */

export interface MatrixEngineHostOptions {
  /** The bundled engine-child (dist/engine-child.mjs). */
  entry: string
  /** The executor's private store and its 32-byte workload key. The key is sent once, over
   * IPC, and never written to the child's argv or environment. */
  store: { directory: string; key: Uint8Array }
  configuration: MatrixSdkConfiguration
  refresh(handle: string): Promise<MatrixRefreshResult>
  snapshot?(value: MatrixSnapshot): void
  /** A closed code from the engine process: a fault it survived, or why it ended. */
  fault?(code: string): void
  /** How long restoring the store may take before the process is ended. */
  startTimeoutMs?: number
}

export interface MatrixEngineHost {
  readonly queue: MatrixSdkHost
  readonly pid: number | undefined
  /** The store is restored and the engine is starting; rejects with a closed code. */
  readonly environment: Promise<{ restored: number; restoreMs: number }>
  readonly exited: Promise<{ code: number | null; signal: NodeJS.Signals | null }>
  /** Latest authenticated SDK state; environment restoration alone is not readiness. */
  snapshot(): MatrixSnapshot | null
  stats(): Promise<DurableIndexedDBStats>
  /** End the process now, as a crash would. */
  kill(signal?: NodeJS.Signals): void
}

const EXIT_GRACE_MS = 5_000

/**
 * The Rust crypto store's own key (`MatrixSdkConfiguration.storageKey`, base64) for an
 * executor, derived from its workload key: one custody root, two distinct keys. The store
 * encrypts its values with it; the sealed files add the workload key's own layer.
 */
export function executorStorageKey(key: Uint8Array): string {
  return deriveSecret(workloadKey(key), 'rust-crypto-store').toString('base64')
}

export function startMatrixEngineHost(options: MatrixEngineHostOptions): MatrixEngineHost {
  const child = fork(options.entry, [], {
    serialization: 'advanced',
    // Nothing of the engine's output is logged: it could carry room data.
    stdio: ['ignore', 'ignore', 'pipe', 'ipc'],
    env: {},
    execArgv: []
  })

  child.stderr?.resume()

  let live = true
  let generation = 0
  let latestSnapshot: MatrixSnapshot | null = null
  const refreshTimers = new Set<ReturnType<typeof setTimeout>>()

  const invalidate = () => {
    if (!live) {
      return
    }

    live = false
    generation++
    latestSnapshot = null

    for (const timer of refreshTimers) {
      clearTimeout(timer)
    }

    refreshTimers.clear()
  }

  const post = (message: ControllerMessage) => {
    if (!child.connected) {
      throw new Error('engine_gone')
    }

    child.send(message)
  }

  let killTimer: ReturnType<typeof setTimeout> | undefined

  const queue = new MatrixSdkHost(
    (id, value) => post({ t: 'command', id, value: value as never }),
    () => {
      invalidate()

      try {
        post({ t: 'exit' })
      } catch {
        // Already gone.
      }

      killTimer = setTimeout(() => child.kill('SIGKILL'), EXIT_GRACE_MS)
      killTimer.unref()
    }
  )

  let settleEnvironment!: { resolve(value: { restored: number; restoreMs: number }): void; reject(error: Error): void }

  const environment = new Promise<{ restored: number; restoreMs: number }>((resolve, reject) => {
    settleEnvironment = { resolve, reject }
  })

  void environment.catch(() => {})

  const startTimer = setTimeout(() => {
    settleEnvironment.reject(new Error('engine_start_timeout'))
    invalidate()
    queue.close()
    child.kill('SIGKILL')
  }, options.startTimeoutMs ?? 60_000)

  const statsWaiters: ((value: DurableIndexedDBStats) => void)[] = []
  const statsRejecters: ((error: Error) => void)[] = []

  const exited = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(resolve => {
    child.once('exit', (code, signal) => {
      clearTimeout(startTimer)
      clearTimeout(killTimer)
      invalidate()
      settleEnvironment.reject(new Error('engine_exited'))

      // A stats() waiting on a child that just died must not hang.
      for (const reject of statsRejecters.splice(0)) {
        reject(new Error('engine_exited'))
      }

      queue.close()
      resolve({ code, signal })
    })
  })

  child.on('error', () => options.fault?.('engine_process_error'))
  child.once('disconnect', () => {
    invalidate()
    settleEnvironment.reject(new Error('engine_exited'))

    for (const reject of statsRejecters.splice(0)) {
      reject(new Error('engine_exited'))
    }

    statsWaiters.length = 0
    queue.close()
  })

  child.on('message', (message: unknown) => {
    if (!live || !isEngineMessage(message)) {
      return
    }

    switch (message.t) {
      case 'environment':
        clearTimeout(startTimer)
        settleEnvironment.resolve({ restored: message.restored, restoreMs: message.restoreMs })

        break
      case 'refresh': {
        const captured = generation
        let settled = false

        const answer = (value: MatrixRefreshResult) => {
          if (settled || !live || captured !== generation) {
            return
          }

          settled = true
          clearTimeout(timer)
          refreshTimers.delete(timer)

          try {
            post({
              t: 'refreshed',
              id: message.id,
              value: refreshResult(value) ? value : { ok: false, reauthenticate: false }
            })
          } catch {
            // The engine is gone; its refresh with it.
          }
        }

        const timer = setTimeout(() => answer({ ok: false, reauthenticate: false }), 30_000)
        timer.unref()
        refreshTimers.add(timer)
        void Promise.resolve()
          .then(() => options.refresh(message.handle))
          .then(answer, () => answer({ ok: false, reauthenticate: false }))

        break
      }

      case 'snapshot':
        latestSnapshot = {
          ...message.value,
          error: message.value.error === null ? null : engineFailureCode(message.value.error, 'engine_process_error')
        }
        options.snapshot?.(structuredClone(latestSnapshot))

        break

      case 'result':
        queue.result(message.id, message.ok, message.value)

        break

      case 'stats':
        statsRejecters.shift()
        statsWaiters.shift()?.(message.value)

        break
      case 'failed': {
        const code = engineFailureCode(message.code, 'engine_process_error')
        options.fault?.(code)

        if (!['engine_unhandled_rejection', 'engine_uncaught_exception'].includes(message.code)) {
          settleEnvironment.reject(new Error(code))
        }

        break
      }
    }
  })

  post({ t: 'start', store: options.store, configuration: options.configuration })

  return {
    queue,
    pid: child.pid,
    environment,
    exited,
    snapshot: () => (latestSnapshot ? structuredClone(latestSnapshot) : null),
    stats: () =>
      new Promise((resolve, reject) => {
        try {
          statsWaiters.push(resolve)
          statsRejecters.push(reject)
          post({ t: 'stats' })
        } catch (error) {
          statsWaiters.pop()
          statsRejecters.pop()
          reject(error)
        }
      }),
    kill: (signal = 'SIGKILL') => {
      invalidate()
      queue.close()
      child.kill(signal)
    }
  }
}
