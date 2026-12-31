import type { Admission, Assignment, ownerTurns } from './turn.ts'

export interface BridgeOptions {
  assignment: Assignment
  store: { directory: string, key: Uint8Array }
  baseUrl: string
  agentFingerprint: string
  admission: Admission
  isBound(): boolean
  /** Acquire or renew the assigned agent's personal session. Never creates a new device. */
  session(executorId: string): Promise<{
    executorId: string, userId: string, deviceId: string, matrixSession: string,
    accessToken: string, expiresAt: number
  }>
  fault?(code: string): void
}

export type Bridge = ReturnType<typeof ownerTurns> & {
  ready(): boolean
  stop(): Promise<void>
}
export declare function startOwnerBridge(options: BridgeOptions): Promise<Bridge>
