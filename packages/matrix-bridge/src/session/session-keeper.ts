type Release = () => void

/** Controller-local custody and in-place delivery of an executor's Matrix credentials. */
export interface RotatedSession {
  accessToken: string
  /** Epoch milliseconds. */
  expiresAt: number
}

export interface StagedSession extends RotatedSession {
  readonly accessToken: string
  readonly expiresAt: number
  readonly generation: number
  readonly deliveryDeadlineAt: number
}

export type SessionKeeperFailure =
  | 'session_rotate_unavailable'
  | 'session_rotate_uncertain'
  | 'session_rotate_invalid'
  | 'session_rotate_too_short'
  | 'session_authority_withdrawn'
  | 'session_delivery_refused'
  | 'session_delivery_timeout'
  | 'session_engine_unavailable'
  | 'session_expired'

/** Boundaries classify failures explicitly; arbitrary exception text is never retained. */
export class SessionKeeperError extends Error {
  constructor(
    readonly code: SessionKeeperFailure,
    readonly retryAfterMs?: number
  ) {
    super(failureCodes.has(code) ? code : 'session_rotate_uncertain')
    this.name = 'SessionKeeperError'

    if (!failureCodes.has(code)) {
      this.code = 'session_rotate_uncertain'
    }

    if (retryAfterMs !== undefined && !positiveInteger(retryAfterMs)) {
      throw new Error('session_keeper_invalid:retryAfterMs')
    }
  }
}

export interface SessionSource {
  /** Only a typed session_rotate_unavailable proves that issuance did not happen. */
  rotate(executorId: string): Promise<RotatedSession>
}

export interface EngineTokenSink {
  /** Fulfil only after the correlated SDK result is exactly true for this candidate. */
  apply(session: StagedSession): Promise<void>
}

export interface SessionKeeperState {
  expiresAt: number | null
  rotations: number
  failures: number
  lastError: SessionKeeperFailure | null
  /** Staged, but not acknowledged by the bound engine. */
  pending: boolean
  expired: boolean
  ready: boolean
  /**
   * a rotation is in flight and has not failed: the applied token is not "ready" until the new
   * one is acknowledged, but the executor is expected back inside `ROTATION_WINDOW_MS`. Readiness
   * consumers (the SDK sink) treat this as a normal rotation, not as an unready engine. Always
   * false once a rotation failed, the keeper stopped, or the window passed.
   */
  rotating: boolean
  generation: number
}

/** What a rotation needs of the executor's mutex (`RotationGate`): exclusive hold, bounded wait. */
export interface RotationExclusion {
  /** Resolves a release once nothing gated is in flight; null when that did not happen within waitMs. */
  beginRotation(waitMs: number): Promise<Release | null>
}

/** When a rotation may start: inside [earliest, latest]. The planner must answer inside it. */
export interface RotationSlotWindow {
  earliest: number
  latest: number
  kind: 'scheduled' | 'retry'
}

export interface SessionKeeperOptions {
  executorId: string
  source: SessionSource
  sink: EngineTokenSink
  clock?: () => number
  rotateAt?: number
  retryMs?: number
  deliveryGraceMs?: number
  /**
   * this executor's mutex. While a rotation is in flight no lease renewal, claim or dispatch
   * runs for the executor; the rotation first waits (at most `gateWaitMs`) for those in flight.
   */
  gate?: RotationExclusion
  gateWaitMs?: number
  /**
   * spread the executors. With `slot`, a scheduled rotation starts at the planner's choice
   * inside the `rotationSpreadMs` before the half-life point instead of exactly at it, and a retry
   * inside a short window after its delay, so the executors of one controller never rotate together.
   */
  slot?: (window: RotationSlotWindow) => number
  rotationSpreadMs?: number
  /** Each consecutive proven refusal multiplies the retry delay by this (default 1: a fixed delay). */
  retryFactor?: number
  /** The longest retry delay (default: `retryMs`, i.e. no growth unless the controller raises it). */
  maxRetryMs?: number
  /**
   * a keeper whose rotation is failing, within this long of its session's end, takes no new
   * work (`acceptingNewWork`); running work and its lease are untouched. Default 10 minutes.
   */
  nearExpiryMs?: number
  onState?: (state: SessionKeeperState) => void
  /** Called after invalidation, including expiry while the source or sink is hung. */
  onStop?: (failure: SessionKeeperFailure | null) => void
}

/**
 * how long a rotation in flight is a normal rotation (`SessionKeeperState.rotating`). The
 * executor's gate hold is at most 45 s, and a delivery is capped at 30 s; a rotation that is still
 * open after this long is reported unready exactly as a failed one is.
 */
export const ROTATION_WINDOW_MS = 60_000
const CALLBACK_CEILING_MS = 30_000
const MAX_TIMER_MS = 2_147_483_647
/** In-flight gated operations rarely last more than a request timeout (10 s); allow a little more. */
const GATE_WAIT_MS = 15_000
/** After the in-flight operations did not drain, try the rotation again this soon. */
const GATE_RETRY_MS = 5_000
/** A retry inside this window after its delay, when a slot planner spreads the executors. */
const RETRY_SPREAD_MS = 5_000
const NEAR_EXPIRY_MS = 10 * 60_000
/**
 * a rotation whose outcome is unknown (the platform's 5xx, a timeout, a reset) is asked again
 * after this long, doubling to the ceiling. It is a faster ladder than the refusal one on purpose: the
 * keeper is unready for all of it (nothing proves the applied credential is still good), the executor is
 * out of the race, and waiting for the old session to end takes about half an hour. Fixed and short: a
 * platform that stays down is asked about once a minute, not in a loop, and answers within a minute.
 */
export const UNKNOWN_OUTCOME_RETRY_MS = 10_000
export const UNKNOWN_OUTCOME_RETRY_MAX_MS = 60_000

const failureCodes = new Set<SessionKeeperFailure>([
  'session_rotate_unavailable',
  'session_rotate_uncertain',
  'session_rotate_invalid',
  'session_rotate_too_short',
  'session_authority_withdrawn',
  'session_delivery_refused',
  'session_delivery_timeout',
  'session_engine_unavailable',
  'session_expired'
])

const positiveInteger = (value: number) => Number.isFinite(value) && Number.isInteger(value) && value > 0

export class SessionKeeper {
  private current: Readonly<RotatedSession> | null = null
  private issuedAt = 0
  private pending: StagedSession | null = null
  private timer: ReturnType<typeof setTimeout> | null = null
  private expiryTimer: ReturnType<typeof setTimeout> | null = null
  private deliveryTimer: ReturnType<typeof setTimeout> | null = null
  private rotating: Promise<StagedSession | null> | null = null
  private delivering: Promise<void> | null = null
  private readonly stageWaiters = new Set<() => void>()
  private stopped = true
  private ready = false
  /** When the rotation in flight began (the moment the applied token stopped being authoritative); null when none. */
  private rotationOpenAt: number | null = null
  private generation = 0
  private readonly counters = { rotations: 0, failures: 0, lastError: null as SessionKeeperFailure | null }
  /** Rotation attempts that failed since the last one that was adopted (the backoff and near-expiry gate). */
  private refusals = 0
  /**
   * an attempt since the last adoption ended with an unknown outcome, so the platform may have
   * fenced the applied credential. Until a rotation is adopted the keeper is unready (a proven refusal
   * no longer vouches for the old credential) and asks again on the unknown-outcome ladder.
   */
  private unknownOutcome = false
  /** Failed attempts since the first unknown outcome (the exponent of that ladder). */
  private unknownFailures = 0
  /** The exclusive hold of the rotation in flight, freed by whichever ends first: the rotation or the keeper. */
  private gateRelease: Release | null = null
  private readonly clock: () => number
  private readonly rotateAt: number
  private readonly retryMs: number
  private readonly deliveryGraceMs: number
  private readonly gateWaitMs: number
  private readonly rotationSpreadMs: number
  private readonly retryFactor: number
  private readonly maxRetryMs: number
  private readonly nearExpiryMs: number

  constructor(private readonly options: SessionKeeperOptions) {
    this.clock = options.clock ?? Date.now
    this.rotateAt = options.rotateAt ?? 0.5
    this.retryMs = options.retryMs ?? 30_000
    this.deliveryGraceMs = options.deliveryGraceMs ?? 1_000
    this.gateWaitMs = options.gateWaitMs ?? GATE_WAIT_MS
    this.rotationSpreadMs = options.rotationSpreadMs ?? 0
    this.retryFactor = options.retryFactor ?? 1
    this.maxRetryMs = options.maxRetryMs ?? this.retryMs
    this.nearExpiryMs = options.nearExpiryMs ?? NEAR_EXPIRY_MS

    if (!Number.isFinite(this.rotateAt) || !(this.rotateAt > 0 && this.rotateAt < 1)) {
      throw new Error('session_keeper_invalid:rotateAt')
    }

    if (!positiveInteger(this.retryMs)) {
      throw new Error('session_keeper_invalid:retryMs')
    }

    if (!positiveInteger(this.deliveryGraceMs)) {
      throw new Error('session_keeper_invalid:deliveryGraceMs')
    }

    if (!positiveInteger(this.gateWaitMs)) {
      throw new Error('session_keeper_invalid:gateWaitMs')
    }

    if (!Number.isFinite(this.rotationSpreadMs) || this.rotationSpreadMs < 0) {
      throw new Error('session_keeper_invalid:rotationSpreadMs')
    }

    if (!Number.isFinite(this.retryFactor) || this.retryFactor < 1) {
      throw new Error('session_keeper_invalid:retryFactor')
    }

    if (!positiveInteger(this.maxRetryMs) || this.maxRetryMs < this.retryMs) {
      throw new Error('session_keeper_invalid:maxRetryMs')
    }

    if (!positiveInteger(this.nearExpiryMs)) {
      throw new Error('session_keeper_invalid:nearExpiryMs')
    }
  }

  /** The controller must already have bound this engine and validated its identity. */
  start(initial: RotatedSession): void {
    this.invalidate()
    this.current = null
    const now = this.clock()

    if (!this.validSession(initial, now)) {
      this.counters.failures += 1
      this.counters.lastError = 'session_rotate_invalid'
      this.emit()
      this.options.onStop?.('session_rotate_invalid')
      throw new SessionKeeperError('session_rotate_invalid')
    }

    this.current = Object.freeze({ accessToken: initial.accessToken, expiresAt: initial.expiresAt })
    this.issuedAt = now
    this.stopped = false
    this.ready = true
    this.rotationOpenAt = null
    this.refusals = 0
    this.unknownOutcome = false
    this.unknownFailures = 0
    this.counters.lastError = null
    this.armExpiry()
    this.schedule(this.nextRotationAt())
    this.emit()
  }

  stop(): void {
    const wasLive = !this.stopped
    this.invalidate()
    this.emit()

    if (wasLive) {
      this.options.onStop?.(null)
    }
  }

  state(): SessionKeeperState {
    this.enforceExpiry()

    return this.snapshot()
  }

  staged(): StagedSession | null {
    this.enforceExpiry()
    const candidate = this.pending

    return !this.stopped && candidate?.generation === this.generation && this.clock() < candidate.deliveryDeadlineAt
      ? candidate
      : null
  }

  /**
   * False when rotation keeps failing and the session is close to its end: the executor then takes
   * no new work it may not be able to finish and publish. Running work, its lease and the rotation
   * retries are untouched, so a busy term is never cut short by this.
   */
  acceptingNewWork(): boolean {
    this.enforceExpiry()

    if (this.stopped || !this.current) {
      return false
    }

    return this.refusals === 0 || this.current.expiresAt - this.clock() > this.nearExpiryMs
  }

  /** Observe only an existing staging flight. Never rotate, deliver or await an ACK. */
  waitForStaged(timeoutMs: number): Promise<StagedSession | null> {
    const candidate = this.staged()

    if (candidate) {
      return Promise.resolve(candidate)
    }

    const flight = this.rotating
    const generation = this.generation
    const remaining = (this.current?.expiresAt ?? this.clock()) - this.clock()

    if (this.stopped || !flight || !Number.isFinite(timeoutMs) || timeoutMs <= 0 || remaining <= 0) {
      return Promise.resolve(null)
    }

    const waitMs = Math.floor(Math.min(timeoutMs, CALLBACK_CEILING_MS, remaining))

    if (waitMs <= 0) {
      return Promise.resolve(null)
    }

    return new Promise(resolve => {
      let settled = false

      const finish = (value: StagedSession | null) => {
        if (settled) {
          return
        }

        settled = true
        clearTimeout(timer)
        this.stageWaiters.delete(invalidate)
        resolve(value)
      }

      const invalidate = () => finish(null)
      const timer = setTimeout(invalidate, waitMs)
      timer.unref?.()
      this.stageWaiters.add(invalidate)
      void flight.then(() => finish(this.generation === generation ? this.staged() : null))
    })
  }

  private snapshot(): SessionKeeperState {
    return {
      expiresAt: this.current?.expiresAt ?? null,
      rotations: this.counters.rotations,
      failures: this.counters.failures,
      lastError: this.counters.lastError,
      pending: this.pending !== null,
      expired: this.current !== null && this.clock() >= this.current.expiresAt,
      ready: !this.stopped && this.ready,
      rotating:
        !this.stopped &&
        !this.ready &&
        this.rotationOpenAt !== null &&
        this.clock() - this.rotationOpenAt < ROTATION_WINDOW_MS,
      generation: this.generation
    }
  }

  private emit(): void {
    this.options.onState?.(this.snapshot())
  }

  private validSession(session: RotatedSession, now: number): boolean {
    return (
      !!session &&
      typeof session.accessToken === 'string' &&
      session.accessToken.trim().length > 0 &&
      Number.isFinite(session.expiresAt) &&
      session.expiresAt > now
    )
  }

  private invalidate(): void {
    this.generation += 1
    this.stopped = true
    this.ready = false
    this.rotationOpenAt = null
    this.clearTimer('timer')
    this.clearTimer('expiryTimer')
    this.clearTimer('deliveryTimer')
    this.pending = null
    this.rotating = null
    this.delivering = null
    this.gateRelease?.()

    for (const waiter of this.stageWaiters) {
      waiter()
    }
  }

  private fail(code: SessionKeeperFailure, stop = false): void {
    this.counters.failures += 1
    this.counters.lastError = code
    this.ready = false
    this.rotationOpenAt = null // A failed rotation is not a normal one: the sink reports it unready.

    if (stop) {
      this.invalidate()
    }

    this.emit()

    if (stop) {
      this.options.onStop?.(code)
    }
  }

  private enforceExpiry(): void {
    if (!this.stopped && this.current && this.clock() >= this.current.expiresAt) {
      this.fail('session_expired', true)
    }
  }

  private live(generation: number): boolean {
    this.enforceExpiry()

    return !this.stopped && generation === this.generation
  }

  private clearTimer(field: 'timer' | 'expiryTimer' | 'deliveryTimer'): void {
    if (this[field] !== null) {
      clearTimeout(this[field])
    }

    this[field] = null
  }

  private delay(when: number): number {
    return Math.max(1, Math.min(MAX_TIMER_MS, Math.ceil(when - this.clock())))
  }

  private armExpiry(): void {
    this.clearTimer('expiryTimer')
    const generation = this.generation
    const expiresAt = this.current!.expiresAt
    this.expiryTimer = setTimeout(() => {
      if (generation !== this.generation || this.stopped || this.current?.expiresAt !== expiresAt) {
        return
      }

      this.enforceExpiry()

      if (!this.stopped) {
        this.armExpiry()
      } // A backward wall-clock jump cannot expire a valid session.
    }, this.delay(expiresAt))
    this.expiryTimer.unref?.()
  }

  private nextRotationAt(): number {
    const nominal = this.issuedAt + (this.current!.expiresAt - this.issuedAt) * this.rotateAt

    if (!this.options.slot || this.rotationSpreadMs <= 0) {
      return nominal
    }

    // Earlier than the half-life point is always safe; later never is. Keep a second of margin
    // from now so a short session still rotates after it has been adopted.
    const earliest = Math.max(this.clock() + 1_000, nominal - this.rotationSpreadMs)

    return this.plan({ earliest, latest: Math.max(earliest, nominal), kind: 'scheduled' })
  }

  /** The planner's instant, clamped into the window so a misbehaving planner cannot delay a rotation. */
  private plan(window: RotationSlotWindow): number {
    const planned = this.options.slot!(window)

    return Number.isFinite(planned) ? Math.min(window.latest, Math.max(window.earliest, planned)) : window.earliest
  }

  /** The delay before the next retry: grows with consecutive refusals, never past the session. */
  private retryDelay(retryAfter: number): number {
    const grown = Math.min(this.maxRetryMs, this.retryMs * this.retryFactor ** Math.max(0, this.refusals - 1))
    const remaining = this.current!.expiresAt - this.clock()
    // Keep trying until the end: a long delay never skips the last stretch of the session.
    const bounded = Math.min(grown, Math.max(this.retryMs, remaining / 2))

    return Math.max(bounded, retryAfter)
  }

  /** The delay before asking again after an unknown outcome: 10 s doubling to a minute, never past half of what remains. */
  private unknownOutcomeDelay(retryAfter: number): number {
    const grown = Math.min(
      UNKNOWN_OUTCOME_RETRY_MAX_MS,
      UNKNOWN_OUTCOME_RETRY_MS * 2 ** Math.max(0, this.unknownFailures - 1)
    )

    const remaining = this.current!.expiresAt - this.clock()

    return Math.max(Math.min(grown, Math.max(UNKNOWN_OUTCOME_RETRY_MS, remaining / 2)), retryAfter)
  }

  private retryAt(delay: number): number {
    const when = this.clock() + delay

    return this.options.slot
      ? this.plan({ earliest: when, latest: when + Math.min(RETRY_SPREAD_MS, delay / 2), kind: 'retry' })
      : when
  }

  private schedule(when: number): void {
    this.clearTimer('timer')
    const generation = this.generation

    if (!this.live(generation) || when >= this.current!.expiresAt) {
      return
    }

    this.timer = setTimeout(() => {
      if (!this.live(generation)) {
        return
      }

      this.timer = null

      if (this.clock() < when) {
        this.schedule(when)
      } else {
        void this.tick(generation)
      }
    }, this.delay(when))
    this.timer.unref?.()
  }

  private stage(generation: number): Promise<StagedSession | null> {
    if (this.rotating) {
      return this.rotating
    }

    this.ready = false // An outstanding rotation may already have invalidated the old token.
    // A retry after an unknown outcome is not a normal rotation: the sink stays unready until it is adopted.
    this.rotationOpenAt = this.unknownOutcome ? null : this.clock()

    const flight = Promise.resolve()
      .then(async () => {
        try {
          if (!this.live(generation)) {
            return null
          }

          const session = await this.options.source.rotate(this.options.executorId)

          if (!this.live(generation)) {
            return null
          }

          const now = this.clock()

          if (!this.validSession(session, now)) {
            throw new SessionKeeperError('session_rotate_invalid')
          }

          if (session.expiresAt <= now + this.deliveryGraceMs) {
            throw new SessionKeeperError('session_rotate_too_short')
          }

          const candidate: StagedSession = Object.freeze({
            accessToken: session.accessToken,
            expiresAt: session.expiresAt,
            generation,
            deliveryDeadlineAt: Math.min(
              this.current!.expiresAt,
              session.expiresAt - this.deliveryGraceMs,
              now + CALLBACK_CEILING_MS
            )
          })

          this.pending = candidate
          this.emit()

          return candidate
        } catch (error) {
          if (!this.live(generation)) {
            return null
          }

          const code = this.sourceFailure(error)

          if (code === 'session_rotate_unavailable') {
            this.refusals += 1

            if (this.unknownOutcome) {
              this.unknownFailures += 1
            }

            this.fail(code)

            if (!this.live(generation)) {
              return null
            }

            // A proven pre-issuance refusal leaves the applied token authoritative, unless an earlier attempt
            // ended unknown: that one may have fenced it, and a refusal now proves nothing about it.
            this.ready = !this.unknownOutcome
            const retryAfter = error instanceof SessionKeeperError ? (error.retryAfterMs ?? 0) : 0

            this.schedule(
              this.retryAt(this.unknownOutcome ? this.unknownOutcomeDelay(retryAfter) : this.retryDelay(retryAfter))
            )
            this.emit()
          } else if (code === 'session_rotate_uncertain') {
            // unready, but not for the rest of the session. Ask again soon: a rotation request
            // never creates anything the platform's own state machine does not fence (a second begin while
            // one is open is a typed refusal, a withdrawn executor is denied), and the credential this
            // keeper holds may already be dead, so waiting for its expiry only keeps the executor silent.
            this.refusals += 1
            this.unknownOutcome = true
            this.unknownFailures += 1
            this.fail(code)

            if (this.live(generation)) {
              this.schedule(this.retryAt(this.unknownOutcomeDelay(0)))
            }
          } else {
            this.refusals += 1
            this.fail(code, true) // Invalid, too short, authority withdrawn: permanent, the keeper stops.
          }

          return null
        }
      })
      .finally(() => {
        if (this.generation === generation && this.rotating === flight) {
          this.rotating = null
        }
      })

    this.rotating = flight
    this.emit()

    return flight
  }

  private sourceFailure(error: unknown): SessionKeeperFailure {
    if (error instanceof SessionKeeperError) {
      switch (error.code) {
        case 'session_rotate_unavailable':

        case 'session_rotate_invalid':

        case 'session_rotate_too_short':

        case 'session_authority_withdrawn':
          return error.code
      }
    }

    return 'session_rotate_uncertain'
  }

  private armDeliveryDeadline(candidate: StagedSession): void {
    this.clearTimer('deliveryTimer')
    this.deliveryTimer = setTimeout(() => {
      if (!this.live(candidate.generation) || this.pending !== candidate) {
        return
      }

      if (this.clock() < candidate.deliveryDeadlineAt) {
        this.armDeliveryDeadline(candidate)
      } else {
        this.fail('session_delivery_timeout', true)
      }
    }, this.delay(candidate.deliveryDeadlineAt))
    this.deliveryTimer.unref?.()
  }

  private isPending(candidate: StagedSession): boolean {
    return this.live(candidate.generation) && this.pending === candidate
  }

  private async tick(generation: number): Promise<void> {
    if (!this.live(generation) || this.delivering || this.pending) {
      return
    }

    if (!this.options.gate) {
      await this.rotate(generation)

      return
    }

    const release = await this.enterGate(generation)

    if (!release) {
      return
    }

    try {
      await this.rotate(generation)
    } finally {
      release()
    }
  }

  /**
   * Take the executor's mutex for the whole rotation, from issuance through acknowledged delivery,
   * so no renewal, claim or dispatch overlaps the platform's `rotating` window. A wait that ends
   * without the hold is not a rotation failure: the operations in flight were slow, try again soon.
   */
  private async enterGate(generation: number): Promise<Release | null> {
    const release = await this.options.gate!.beginRotation(this.gateWaitMs)

    if (!this.live(generation)) {
      release?.()

      return null
    }

    if (!release) {
      this.schedule(this.retryAt(GATE_RETRY_MS))

      return null
    }

    let released = false

    const once: Release = () => {
      if (released) {
        return
      }

      released = true

      if (this.gateRelease === once) {
        this.gateRelease = null
      }

      release()
    }

    this.gateRelease = once

    return once
  }

  private async rotate(generation: number): Promise<void> {
    const candidate = await this.stage(generation)

    if (!candidate || !this.isPending(candidate) || this.delivering) {
      return
    }

    if (Math.floor(candidate.deliveryDeadlineAt - this.clock()) <= 0) {
      this.fail('session_delivery_timeout', true)

      return
    }

    this.armDeliveryDeadline(candidate)

    const flight = Promise.resolve()
      .then(async () => {
        try {
          if (!this.isPending(candidate)) {
            return
          }

          if (Math.floor(candidate.deliveryDeadlineAt - this.clock()) <= 0) {
            this.fail('session_delivery_timeout', true)

            return
          }

          await this.options.sink.apply(candidate)

          if (!this.isPending(candidate)) {
            return
          }

          if (this.clock() >= candidate.deliveryDeadlineAt) {
            this.fail('session_delivery_timeout', true)

            return
          }

          this.adoptStaged(candidate)
        } catch (error) {
          if (!this.isPending(candidate)) {
            return
          }

          if (this.clock() >= candidate.deliveryDeadlineAt) {
            this.fail('session_delivery_timeout', true)

            return
          }

          const code =
            error instanceof SessionKeeperError &&
            (error.code === 'session_delivery_refused' ||
              error.code === 'session_delivery_timeout' ||
              error.code === 'session_engine_unavailable' ||
              error.code === 'session_authority_withdrawn')
              ? error.code
              : 'session_engine_unavailable'

          this.clearTimer('deliveryTimer')
          this.refusals += 1
          this.fail(code, code !== 'session_delivery_refused')
        }
      })
      .finally(() => {
        if (this.generation === generation && this.delivering === flight) {
          this.delivering = null
        }
      })

    this.delivering = flight
    await flight
  }

  private adoptStaged(candidate: StagedSession): void {
    if (!this.isPending(candidate) || this.clock() >= candidate.deliveryDeadlineAt) {
      return
    }

    this.current = Object.freeze({ accessToken: candidate.accessToken, expiresAt: candidate.expiresAt })
    this.issuedAt = this.clock()
    this.pending = null
    this.ready = true
    this.rotationOpenAt = null
    this.refusals = 0
    this.unknownOutcome = false
    this.unknownFailures = 0
    this.counters.rotations += 1
    this.counters.lastError = null
    this.clearTimer('deliveryTimer')
    this.armExpiry()
    this.schedule(this.nextRotationAt())
    this.emit()
  }
}
