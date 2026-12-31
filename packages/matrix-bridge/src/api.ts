import type { Admission, Assignment, ownerTurns } from './turn.ts'

export interface BridgeOptions {
  assignment: Assignment
  store: { directory: string, key: Uint8Array }
  baseUrl: string
  agentFingerprint: string
  admission: Admission
  /** Abort on withdrawal, sleep, loss of authority or lease. Still await stop() for exit. */
  signal?: AbortSignal
  isBound(): boolean
  /** Acquire or renew the assigned agent's personal session. Never creates a new device. */
  session(executorId: string): Promise<{
    executorId: string, userId: string, deviceId: string, matrixSession: string,
    accessToken: string, expiresAt: number
  }>
  fault?(code: string): void
}

/** Isolated first boot only. The trusted host supplies a fresh, empty private
 * directory, a separately held random key and an already joined encrypted room.
 * No membership, escrow, cross-signing or durable recovery is established here. */
export interface InitializeOwnerBridgeOptions extends Omit<BridgeOptions, 'admission' | 'agentFingerprint'> {
  signal: AbortSignal
  ownerDevice: string
  ownerFingerprint: string
  /** Authenticate the exact active assignment and atomically claim the first
   * initialization. Refuse ANY existing claim, even by this same executor.
   * The initializer flag alone is repeatable and cannot prove first use. */
  claimInitializer(assignment: Readonly<Assignment>): Promise<{
    executorId: string, userId: string, deviceId: string, initializer: boolean
  }>
  /** Independently observe the unique agent device from the verified owner. */
  readAgentFingerprint(assignment: Readonly<Assignment>): Promise<string>
}

/** Returns only after verified initialization, clean child exit and durable pinning. */
export declare function initializeOwnerBridge(options: InitializeOwnerBridgeOptions): Promise<{ agentFingerprint: string }>

export type Bridge = ReturnType<typeof ownerTurns> & {
  ready(): boolean
  stop(): Promise<void>
}
export declare function startOwnerBridge(options: BridgeOptions): Promise<Bridge>
