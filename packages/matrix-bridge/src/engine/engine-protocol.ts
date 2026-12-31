import type {
  MatrixRefreshResult,
  MatrixSdkConfiguration,
  MatrixSnapshot
} from '@desktop/shared/matrix'
import type { MatrixSdkHostCommand } from '@desktop/src/matrix/sdk-host-port'
import type { DurableIndexedDBStats } from '../web/durable-indexeddb'

/**
 * The controller and one engine process (engine-child.ts) speak these messages over Node's
 * IPC channel, with the `advanced` serialization (structured clone): the headless analogue
 * of the desktop's SDK window and its preload (apps/desktop/electron/matrix/sdk-preload.ts).
 * One engine process hosts one executor's Matrix device.
 *
 * Credentials cross only here: never in the child's argv or environment.
 */

export interface EngineStart {
  t: 'start'
  /** The executor's private store and its workload key. */
  store: { directory: string; key: Uint8Array }
  /** The executor's account and device (the SDK never picks its own). */
  configuration: MatrixSdkConfiguration
}

export type ControllerMessage =
  | EngineStart
  | { t: 'refreshed'; id: string; value: MatrixRefreshResult }
  | { t: 'command'; id: string; value: MatrixSdkHostCommand }
  | { t: 'stats' }
  | { t: 'exit' }

export type EngineMessage =
  /** The environment is installed and the engine is starting. */
  | { t: 'environment'; restored: number; restoreMs: number }
  | { t: 'refresh'; id: string; handle: string }
  | { t: 'snapshot'; value: MatrixSnapshot }
  | { t: 'result'; id: string; ok: boolean; value: unknown }
  | { t: 'stats'; value: DurableIndexedDBStats }
  /** The engine process can't go on; a closed code, nothing raw. */
  | { t: 'failed'; code: string }

export function isControllerMessage(value: unknown): value is ControllerMessage {
  if (!record(value)) {
    return false
  }

  switch (value.t) {
    case 'start':
      return (
        record(value.store) &&
        typeof value.store.directory === 'string' &&
        value.store.key instanceof Uint8Array &&
        record(value.configuration) &&
        ['userId', 'deviceId', 'baseUrl', 'accessToken', 'storageKey'].every(
          key => typeof value.configuration[key] === 'string' && value.configuration[key].length > 0
        ) &&
        (value.configuration.refreshToken === undefined || typeof value.configuration.refreshToken === 'string')
      )

    case 'refreshed':
      return typeof value.id === 'string' && refreshResult(value.value)

    case 'command':
      return typeof value.id === 'string' && record(value.value) && typeof value.value.kind === 'string'

    case 'stats':

    case 'exit':
      return true

    default:
      return false
  }
}

export function isEngineMessage(value: unknown): value is EngineMessage {
  if (!record(value)) {
    return false
  }

  switch (value.t) {
    case 'environment':
      return Number.isFinite(value.restored) && Number.isFinite(value.restoreMs)

    case 'refresh':
      return typeof value.id === 'string' && typeof value.handle === 'string'

    case 'snapshot':
      return (
        record(value.value) &&
        typeof value.value.state === 'string' &&
        Array.isArray(value.value.rooms) &&
        Array.isArray(value.value.messages) &&
        (value.value.identity === null ||
          (record(value.value.identity) &&
            typeof value.value.identity.userId === 'string' &&
            typeof value.value.identity.deviceId === 'string'))
      )

    case 'result':
      return typeof value.id === 'string' && typeof value.ok === 'boolean'

    case 'stats':
      return record(value.value)

    case 'failed':
      return typeof value.code === 'string'

    default:
      return false
  }
}

function record(value: unknown): value is Record<string, any> {
  return typeof value === 'object' && value !== null
}

export function refreshResult(value: unknown): value is MatrixRefreshResult {
  if (!record(value)) {
    return false
  }

  return value.ok === false
    ? typeof value.reauthenticate === 'boolean'
    : value.ok === true &&
        typeof value.accessToken === 'string' &&
        value.accessToken.length > 0 &&
        typeof value.refreshToken === 'string' &&
        value.refreshToken.length > 0
}

const FAILURE_CODES = new Set([
  'engine_start_invalid',
  'engine_ipc_required',
  'engine_process_error',
  'engine_start_failed',
  'engine_unhandled_rejection',
  'engine_uncaught_exception',
  'environment_failed',
  'store_writer_active',
  'store_directory_invalid',
  'web_environment_installed',
  'web_platform_missing',
  'durable_local_storage_invalid',
  'durable_indexeddb_image_invalid',
  'durable_indexeddb_restore_failed',
  'durable_indexeddb_internals_changed',
  'sealed_key_invalid',
  'sealed_file_invalid',
  'sealed_label_invalid',
  'matrix_sdk_start_failed',
  'matrix_signed_out',
  'matrix_direct_mapping_pending'
])

/** Never promote exception text to IPC/status merely because it resembles a code. */
export function engineFailureCode(value: unknown, fallback: string): string {
  return typeof value === 'string' && FAILURE_CODES.has(value) ? value : fallback
}
