import type { BridgeOptions, InitializeOwnerBridgeOptions } from './api.ts'
import { open } from './bridge.ts'

export function initializeOwnerBridge(options: InitializeOwnerBridgeOptions) {
  return open({ first: options })
}

/** Attach to an independently enrolled agent. No enrollment, join, raw queue or snapshot API. */
export function startOwnerBridge(options: BridgeOptions) {
  return open({ attach: options })
}
