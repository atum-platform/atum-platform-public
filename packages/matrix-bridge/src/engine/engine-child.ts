import { randomUUID } from 'node:crypto'

import type { MatrixRefreshResult } from '@desktop/shared/matrix'
import type { MatrixSdkHostCommand, MatrixSdkHostPort } from '@desktop/src/matrix/sdk-host-port'
import { MATRIX_SDK_FAILED, matrixSdkWireErrorPayload } from '@desktop/src/matrix/sdk-error-code'
import { type MatrixSdk, serveMatrixSdk } from '@desktop/src/matrix/sdk-host-serve'
import { installNodeWebEnvironment, type NodeWebEnvironment } from '../web/node-web-environment'

import { engineFailureCode, type EngineMessage, type EngineStart, isControllerMessage } from './engine-protocol'

/**
 * Hosts one Matrix device. Install the Web environment before serving the
 * Desktop SDK over IPC.
 *
 * - Nothing arrives by argv or environment: the store, the workload key and the account come
 *   in the first IPC message.
 * - Like a browser, an unhandled rejection or uncaught exception in the engine's background
 *   work is counted and reported by closed code, not fatal. Past a bound it is.
 * - If the controller goes away, the engine stops and the process exits: no orphan device.
 */

const FAULT_LIMIT = 100

function send(message: EngineMessage): boolean {
  try {
    return process.send?.(message) ?? false
  } catch {
    return false
  }
}

function fail(code: string): never {
  send({ t: 'failed', code })
  process.exit(1)
}

/** A closed code for a failure of our own, or the fallback: nothing raw leaves. */
function closedCode(error: unknown, fallback: string): string {
  const message = error instanceof Error ? error.message : ''

  return engineFailureCode(message, fallback)
}

function waitForStart(): Promise<EngineStart> {
  return new Promise(resolve => {
    process.once('message', (message: unknown) => {
      if (!isControllerMessage(message) || message.t !== 'start') {
        fail('engine_start_invalid')
      }

      resolve(message)
    })
  })
}

async function main() {
  if (typeof process.send !== 'function') {
    process.stderr.write('engine_ipc_required\n')
    process.exit(64)
  }

  let faults = 0

  const fault = (code: string) => {
    send({ t: 'failed', code })

    if (++faults > FAULT_LIMIT) {
      process.exit(1)
    }
  }

  process.on('unhandledRejection', () => fault('engine_unhandled_rejection'))
  process.on('uncaughtException', () => fault('engine_uncaught_exception'))

  const start = await waitForStart()
  let environment: NodeWebEnvironment

  try {
    environment = await installNodeWebEnvironment({ directory: start.store.directory, key: start.store.key })
  } catch (error) {
    fail(closedCode(error, 'environment_failed'))
  }

  start.store.key.fill(0)
  const stats = environment.indexedDB.stats()
  send({ t: 'environment', restored: stats.restored, restoreMs: stats.restoreMs })

  const refreshes = new Map<
    string,
    { resolve(value: MatrixRefreshResult): void; timer: ReturnType<typeof setTimeout> }
  >()

  let stopped = false
  let commands: ((id: string, command: MatrixSdkHostCommand) => void) | undefined
  let engine: Promise<MatrixSdk> | undefined

  const port: MatrixSdkHostPort = {
    configuration: async () => start.configuration,
    refresh: handle =>
      new Promise(resolve => {
        if (stopped) {
          resolve({ ok: false, reauthenticate: false })

          return
        }

        const id = randomUUID()

        const timer = setTimeout(() => {
          refreshes.delete(id)
          resolve({ ok: false, reauthenticate: false })
        }, 30_000)

        timer.unref()
        refreshes.set(id, { resolve, timer })

        if (!send({ t: 'refresh', id, handle })) {
          refreshes.delete(id)
          clearTimeout(timer)
          resolve({ ok: false, reauthenticate: false })
        }
      }),
    snapshot: value => void send({ t: 'snapshot', value }),
    invocation: () => {},
    commands: listener => {
      if (commands) {
        throw new Error('matrix_sdk_already_served')
      }

      commands = listener
    },
    result: (id, ok, value) => {
      // serveMatrixSdk has already encoded a failure (sdk-host-serve.ts). Validate that wire
      // payload, as the Desktop's own host queue does, rather than encoding it a second time:
      // a declared send outcome such as `matrix_send_server_limit` survives, and anything
      // raw or unknown still becomes `matrix_operation_failed`. Successful values retain
      // their ordinary IPC semantics.
      const result = ok ? value : matrixSdkWireErrorPayload(value)

      if (!send({ t: 'result', id, ok, value: result })) {
        send({ t: 'result', id, ok: false, value: MATRIX_SDK_FAILED })
      }
    }
  }

  const stopEngine = async () => {
    stopped = true

    for (const pending of refreshes.values()) {
      clearTimeout(pending.timer)
      pending.resolve({ ok: false, reauthenticate: false })
    }

    refreshes.clear()
    let timer: ReturnType<typeof setTimeout> | undefined

    try {
      await Promise.race([
        engine?.then(started => started.stop()).catch(() => {}),
        new Promise(resolve => {
          timer = setTimeout(resolve, 5_000)
        })
      ])
    } finally {
      clearTimeout(timer)
    }
  }

  process.on('message', (message: unknown) => {
    if (!isControllerMessage(message)) {
      return
    }

    switch (message.t) {
      case 'refreshed': {
        const pending = refreshes.get(message.id)

        if (pending && !stopped) {
          clearTimeout(pending.timer)
          pending.resolve(message.value)
        }

        refreshes.delete(message.id)

        break
      }

      case 'command':
        commands?.(message.id, message.value)

        break

      case 'stats':
        send({ t: 'stats', value: environment.indexedDB.stats() })

        break

      case 'exit':
        void stopEngine().finally(() => {
          environment.release()
          process.exit(0)
        })
    }
  })

  process.once('disconnect', () => {
    void stopEngine().finally(() => {
      environment.release()
      process.exit(0)
    })
  })

  engine = serveMatrixSdk(port).started
  // The engine also reports a start failure to the host as a `matrix_sdk_start_failed`
  // snapshot (serveMatrixSdk does this); surface it as a fault too, so the controller learns
  // it explicitly rather than only from the error snapshot.
  void engine.catch(() => fault('engine_start_failed'))
}

void main()
