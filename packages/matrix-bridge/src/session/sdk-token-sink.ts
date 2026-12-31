import { randomBytes } from 'node:crypto'

import type {
  MatrixRefreshResult,
  MatrixSdkConfiguration,
  MatrixSnapshot
} from '@desktop/shared/matrix'
import { EarlierConversationError } from '@desktop/shared/agent-conversation'
import { MATRIX_SDK_FAILED, matrixSdkErrorCode } from '@desktop/src/matrix/sdk-error-code'
import type { MatrixSdkHost } from '@desktop/src/matrix/sdk-host-queue'
import type { MatrixEngineHost } from '../engine/engine-host'

import {
  type EngineTokenSink,
  type RotatedSession,
  type SessionKeeper,
  SessionKeeperError,
  type SessionSource,
  type StagedSession
} from './session-keeper'

/** The controller's held assignment, not an identity inferred from a credential. */
export interface SessionAssignment {
  executorId: string
  agentUserId: string
  deviceId: string
}

export function projectSessionResponse(
  assignment: SessionAssignment,
  response: unknown,
  now = Date.now()
): RotatedSession {
  const value = response as Record<string, unknown> | null

  if (
    ![assignment.executorId, assignment.agentUserId, assignment.deviceId].every(
      part => typeof part === 'string' && part.trim()
    ) ||
    !Number.isFinite(now) ||
    !value ||
    typeof value !== 'object' ||
    value.executorId !== assignment.executorId ||
    value.userId !== assignment.agentUserId ||
    value.deviceId !== assignment.deviceId ||
    typeof value.accessToken !== 'string' ||
    !value.accessToken.trim() ||
    typeof value.expiresAt !== 'number' ||
    !Number.isFinite(value.expiresAt) ||
    value.expiresAt <= now
  ) {
    throw new SessionKeeperError('session_rotate_invalid')
  }

  return { accessToken: value.accessToken, expiresAt: value.expiresAt }
}

export interface BoundSessionSourceOptions {
  assignment: SessionAssignment
  isBound(): boolean
  /** The existing provider request; it never receives an SDK refresh handle. */
  request(executorId: string): Promise<unknown>
  clock?: () => number
}

export function createBoundSessionSource(options: BoundSessionSourceOptions): SessionSource {
  const assignment = Object.freeze({ ...options.assignment })

  const bound = () => {
    try {
      return options.isBound() === true
    } catch {
      return false
    }
  }

  return {
    async rotate(executorId) {
      if (!bound() || executorId !== assignment.executorId) {
        throw new SessionKeeperError('session_authority_withdrawn')
      }

      let response: unknown

      try {
        response = await options.request(executorId)
      } catch (error) {
        if (!bound()) {
          throw new SessionKeeperError('session_authority_withdrawn')
        }

        // Only a typed refusal proves that no credential was issued.
        if (error instanceof SessionKeeperError) {
          throw error
        }

        throw new SessionKeeperError('session_rotate_uncertain')
      }

      if (!bound()) {
        throw new SessionKeeperError('session_authority_withdrawn')
      }

      return projectSessionResponse(assignment, response, (options.clock ?? Date.now)())
    }
  }
}

export interface SdkTokenSinkOptions {
  assignment: SessionAssignment
  /** Re-read held enrollment/assignment authority after every asynchronous boundary. */
  isBound(): boolean
  clock?: () => number
}

export interface TokenSinkEngine {
  readonly queue: Pick<MatrixSdkHost, 'command' | 'stop'>
  readonly exited: MatrixEngineHost['exited']
  snapshot(): MatrixSnapshot | null
}

/** One engine, one opaque handle, and one keeper generation. No source rotation here. */
export class SdkTokenSink implements EngineTokenSink {
  readonly #handle = randomBytes(32).toString('base64url')
  private readonly assignment: Readonly<SessionAssignment>
  private readonly clock: () => number
  private initial: RotatedSession | null = null
  private engine: TokenSinkEngine | null = null
  private keeper: SessionKeeper | null = null
  private generation: number | null = null
  private closed = false
  private binding = false
  private stopping: Promise<void> | null = null
  private expiryTimer: ReturnType<typeof setTimeout> | null = null
  private delivery: { session: StagedSession; promise: Promise<void> } | null = null

  constructor(private readonly options: SdkTokenSinkOptions) {
    this.assignment = Object.freeze({ ...options.assignment })
    this.clock = options.clock ?? Date.now

    if (
      ![this.assignment.executorId, this.assignment.agentUserId, this.assignment.deviceId].every(
        value => typeof value === 'string' && value.trim()
      )
    ) {
      throw new SessionKeeperError('session_rotate_invalid')
    }
  }

  configuration(
    response: unknown,
    store: Pick<MatrixSdkConfiguration, 'baseUrl' | 'storageKey'>
  ): MatrixSdkConfiguration {
    if (this.closed || this.engine || this.initial) {
      throw new SessionKeeperError('session_engine_unavailable')
    }

    if (!this.bound()) {
      throw new SessionKeeperError('session_authority_withdrawn')
    }

    this.initial = projectSessionResponse(this.assignment, response, this.clock())

    return {
      ...store,
      userId: this.assignment.agentUserId,
      deviceId: this.assignment.deviceId,
      accessToken: this.initial.accessToken,
      refreshToken: this.#handle
    }
  }

  /** Bind before start; start's new generation is captured once, never silently rebound. */
  bind(engine: TokenSinkEngine, keeper: SessionKeeper, response: unknown): void {
    const initial = projectSessionResponse(this.assignment, response, this.clock())

    if (
      this.closed ||
      this.engine ||
      !this.initial ||
      initial.accessToken !== this.initial.accessToken ||
      initial.expiresAt !== this.initial.expiresAt
    ) {
      throw new SessionKeeperError('session_rotate_invalid')
    }

    if (!this.bound()) {
      throw new SessionKeeperError('session_authority_withdrawn')
    }

    this.engine = engine
    this.keeper = keeper
    this.binding = true

    try {
      keeper.start(initial)
      this.generation = keeper.state().generation
    } catch (error) {
      void this.closeEngine()
      throw error instanceof SessionKeeperError ? error : new SessionKeeperError('session_engine_unavailable')
    } finally {
      this.binding = false
    }

    this.initial = null
    this.watchExpiry()
    void engine.exited.then(() => {
      this.closed = true
      clearTimeout(this.expiryTimer ?? undefined)

      if (keeper.state().generation === this.generation) {
        keeper.stop()
      }
    })
  }

  private live(): boolean {
    if (this.closed || !this.engine || !this.keeper || !this.bound()) {
      return false
    }

    const state = this.keeper.state()
    const identity = this.engine.snapshot()?.identity

    return (
      state.generation === this.generation &&
      !state.expired &&
      state.expiresAt !== null &&
      state.expiresAt > this.clock() &&
      (!identity || (identity.userId === this.assignment.agentUserId && identity.deviceId === this.assignment.deviceId))
    )
  }

  /**
   * The admission/publication check combines keeper authority with authenticated SDK state.
   *
   * a normal rotation is not an unready engine. From the moment a rotation begins until its new
   * credential is acknowledged (the keeper holds the executor's mutex, `RotationGate`, for exactly
   * that span, at most `ROTATION_WINDOW_MS`) the keeper reports `rotating`, and the sink stays
   * ready: a tick, a renewal, a turn's presence checks and a publication that begin inside the
   * window are not failures. What a rotation does change is when a command may be sent, see
   * `command()`. A rotation that failed, or that is still open after the window, is unready as before.
   */
  ready(): boolean {
    return this.check(true)
  }

  /** The applied token is authoritative: no rotation is in flight. */
  private settled(): boolean {
    return this.check(false)
  }

  private check(allowRotation: boolean): boolean {
    if (this.binding) {
      return false
    }

    if (!this.live()) {
      if (this.engine) {
        void this.closeEngine()
      }

      return false
    }

    const snapshot = this.engine!.snapshot()
    const state = this.keeper!.state()

    return (
      (state.ready || (allowRotation && state.rotating)) &&
      snapshot?.state === 'ready' &&
      snapshot.identity?.userId === this.assignment.agentUserId &&
      snapshot.identity.deviceId === this.assignment.deviceId
    )
  }

  /** A rotation is in flight and has not failed (the span in which `ready()` is true but nothing is settled). */
  rotating(): boolean {
    return !this.closed && !!this.keeper && this.keeper.state().rotating
  }

  /**
   * New work (queue takes, claims, schedule occurrences) needs more than readiness: a keeper whose
   * rotation keeps failing close to its session's end takes none. Work already running, and its
   * lease, are governed by `ready()` alone, so this never cuts a busy term short.
   */
  acceptsNewWork(): boolean {
    return this.ready() && this.keeper!.acceptingNewWork()
  }

  async command(value: unknown, timeoutMs?: number, beforePost?: () => boolean): Promise<unknown> {
    if (!this.ready()) {
      throw new SessionKeeperError('session_engine_unavailable')
    }

    const generation = this.generation

    try {
      // a command that arrives while a rotation is in flight is held until the new credential is
      // acknowledged, then sent. The old token may already be dead, so nothing is sent on it; the
      // wait is the rotation's own span (about a second), bounded below, and it ends in the same
      // closed refusal as before if the rotation fails.
      if (!this.settled()) {
        await this.requireApplied(generation)
      }

      if (beforePost && (!this.settled() || beforePost() !== true)) {
        throw new SessionKeeperError('session_authority_withdrawn')
      }
      const result = await this.engine!.queue.command(value, timeoutMs)
      await this.requireApplied(generation)

      return result
    } catch (error) {
      // Declared SDK refusals already crossed the process through the closed codec. Preserve
      // their code (and typed identifiers) only while this exact generation remains
      // authoritative. Raw exceptions and engine/authority failures stay generic.
      const sdkCode = matrixSdkErrorCode(error)
      if (error instanceof EarlierConversationError || sdkCode !== MATRIX_SDK_FAILED) {
        try {
          await this.requireApplied(generation)
        } catch {
          throw new SessionKeeperError('session_engine_unavailable')
        }
        throw error instanceof EarlierConversationError ? error : new Error(sdkCode)
      }
      throw new SessionKeeperError('session_engine_unavailable')
    }
  }

  /** Hold an admitted result across a healthy renewal; observing never starts a flight. */
  private async requireApplied(generation: number | null): Promise<void> {
    if (generation !== this.generation || !this.live()) {
      throw new SessionKeeperError('session_engine_unavailable')
    }

    if (this.settled()) {
      return
    }

    const keeper = this.keeper!
    const deadline = Math.min(this.clock() + 30_000, keeper.state().expiresAt ?? this.clock())
    const waitMs = Math.floor(deadline - this.clock())
    let candidate = keeper.staged()
    candidate ??= await keeper.waitForStaged(waitMs)

    if (generation !== this.generation || !this.live()) {
      throw new SessionKeeperError('session_engine_unavailable')
    }

    // The keeper's staging continuation owns apply; let that continuation run first.
    await Promise.resolve()

    if (this.settled()) {
      return
    }

    const delivery = this.delivery

    if (!candidate || delivery?.session !== candidate) {
      throw new SessionKeeperError('session_engine_unavailable')
    }

    const remaining = Math.floor(Math.min(deadline, candidate.deliveryDeadlineAt) - this.clock())

    if (remaining <= 0) {
      throw new SessionKeeperError('session_engine_unavailable')
    }

    let timer: ReturnType<typeof setTimeout> | undefined

    try {
      await Promise.race([
        delivery.promise,
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new SessionKeeperError('session_engine_unavailable')), remaining)
        })
      ])
    } finally {
      clearTimeout(timer)
    }

    // Adoption is keeper-owned and follows the exact apply acknowledgement.
    await Promise.resolve()

    if (generation !== this.generation || !this.settled()) {
      throw new SessionKeeperError('session_engine_unavailable')
    }
  }

  async refresh(handle: string): Promise<MatrixRefreshResult> {
    if (handle !== this.#handle) {
      return { ok: false, reauthenticate: true }
    }

    if (!this.live()) {
      if (this.engine) {
        void this.closeEngine()
      }

      return { ok: false, reauthenticate: true }
    }

    const keeper = this.keeper!
    const generation = this.generation
    let candidate = keeper.staged()
    const remaining = (keeper.state().expiresAt ?? this.clock()) - this.clock()

    const timeoutMs = Math.floor(
      Math.min(30_000, remaining, candidate ? candidate.deliveryDeadlineAt - this.clock() : Infinity)
    )

    if (timeoutMs <= 0) {
      return { ok: false, reauthenticate: false }
    }

    try {
      candidate ??= await keeper.waitForStaged(timeoutMs)
    } catch {
      return { ok: false, reauthenticate: false }
    }

    if (!this.live() || this.generation !== generation) {
      return { ok: false, reauthenticate: true }
    }

    if (
      !candidate ||
      candidate !== keeper.staged() ||
      candidate.generation !== generation ||
      candidate.expiresAt <= this.clock() ||
      candidate.deliveryDeadlineAt <= this.clock()
    ) {
      return { ok: false, reauthenticate: false }
    }

    return { ok: true, accessToken: candidate.accessToken, refreshToken: this.#handle }
  }

  apply(session: StagedSession): Promise<void> {
    if (this.delivery) {
      return this.delivery.session === session
        ? this.delivery.promise
        : Promise.reject(new SessionKeeperError('session_delivery_refused'))
    }

    const promise = this.deliver(session).finally(() => {
      if (this.delivery?.promise === promise) {
        this.delivery = null
      }
    })

    this.delivery = { session, promise }

    return promise
  }

  private async deliver(session: StagedSession): Promise<void> {
    if (!this.bound()) {
      void this.closeEngine()
      throw new SessionKeeperError('session_authority_withdrawn')
    }

    if (!this.live() || session.generation !== this.generation || this.keeper!.staged() !== session) {
      void this.closeEngine()
      throw new SessionKeeperError('session_engine_unavailable')
    }

    const timeoutMs = Math.floor(session.deliveryDeadlineAt - this.clock())

    if (timeoutMs <= 0) {
      void this.closeEngine()
      throw new SessionKeeperError('session_delivery_timeout')
    }

    let result: unknown

    try {
      result = await this.engine!.queue.command({ kind: 'renewed' }, timeoutMs)
    } catch (error) {
      void this.closeEngine()
      throw new SessionKeeperError(
        error instanceof Error && error.message === 'matrix_operation_timeout'
          ? 'session_delivery_timeout'
          : 'session_engine_unavailable'
      )
    }

    if (!this.bound()) {
      void this.closeEngine()
      throw new SessionKeeperError('session_authority_withdrawn')
    }

    if (!this.live() || session.generation !== this.generation || this.keeper!.staged() !== session) {
      void this.closeEngine()
      throw new SessionKeeperError('session_engine_unavailable')
    }

    if (this.clock() >= session.deliveryDeadlineAt) {
      void this.closeEngine()
      throw new SessionKeeperError('session_delivery_timeout')
    }

    if (result !== true) {
      void this.closeEngine()
      throw new SessionKeeperError('session_delivery_refused')
    }
  }

  private bound(): boolean {
    try {
      return this.options.isBound() === true
    } catch {
      return false
    }
  }

  private watchExpiry(): void {
    if (!this.keeper || this.closed) {
      return
    }

    const state = this.keeper.state()

    if (state.generation !== this.generation || state.expired) {
      void this.closeEngine()

      return
    }

    this.expiryTimer = setTimeout(
      () => this.watchExpiry(),
      Math.max(1, Math.min(2_147_483_647, (state.expiresAt ?? this.clock()) - this.clock()))
    )
    this.expiryTimer.unref?.()
  }

  private closeEngine(): Promise<void> {
    this.closed = true // invalidate callbacks/ACKs before bounded cleanup
    clearTimeout(this.expiryTimer ?? undefined)
    this.stopping ??= Promise.resolve()
      .then(() => this.engine?.queue.stop())
      .then(
        () => {},
        () => {}
      )

    return this.stopping
  }

  stop(): Promise<void> {
    const keeper = this.keeper
    const generation = this.generation
    const closed = this.closeEngine()

    if (keeper?.state().generation === generation) {
      keeper.stop()
    }

    return closed
  }
}
