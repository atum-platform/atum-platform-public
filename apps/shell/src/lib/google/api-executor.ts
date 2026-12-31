import { allowsPersonalRead } from './personal-access'
import { canonicalJson, GOOGLE_PERSONAL_READ, GooglePersonalScopesSchema } from '@atum/protocol';
import { HttpBodyTooLargeError, readBoundedBytes } from '../http-body.ts';
// Ported from atum-platform/atum-app@c7f21c3c268f75f4fd62bb80c12cce530594c9f5 packages/cloud-controller/src/google/api-executor.ts
// Source SHA-256 77e5982cf1d053b2e788a0d99c820b25d6c8261ce1c3c78c59cdf355331aeca8
import {
  addressOf,
  attachmentsOf,
  createLabel,
  extractMessageText,
  fetchAttachment,
  GMAIL_MAIL_HINTS,
  type GmailApi,
  GmailMailError,
  listDrafts,
  listLabels,
  mailboxChange,
  omittedMessages,
  readMessage
} from './gmail-mail'
import {
  type ComposeContext,
  type ResolvedMessage,
  composeSummary,
  OwnerAddressCache,
  ownerAddresses,
  resolveCompose,
  sendMessage,
  buildMimeMessage,
  messageUpload,
  writeDraft
} from './gmail-compose'
import type { MatrixGoogleAgendaWhen, MatrixGoogleToolRequest } from './matrix-google-tool-request'
import { MATRIX_GOOGLE_MAIL_MANAGE_SCOPE, matrixGoogleCanManageMail } from './matrix-google-tools'

import type { GoogleAttachment, GoogleToolExecution, GoogleToolExecutor } from './execution'
import { invalidateCachedGoogleAccessTokenByValue } from '../google-connection-authority'

const GMAIL = 'https://gmail.googleapis.com/gmail/v1/users/me'
const GMAIL_UPLOAD = 'https://gmail.googleapis.com/upload/gmail/v1/users/me'
const CALENDAR = 'https://www.googleapis.com/calendar/v3'
const DRIVE = 'https://www.googleapis.com/drive/v3'
const MAX_GOOGLE_RESPONSE_BYTES = 1024 * 1024
const MAX_TOOL_TEXT_BYTES = 200 * 1024
const MAX_MAIL_RESULTS = 25
const MAX_CALENDAR_RESULTS = 50
const MAX_CALENDAR_HISTORY_RESULTS = 250
const MAX_CALENDAR_AGGREGATE = 500
const MAX_CALENDARS = 25
const MAX_DRIVE_RESULTS = 20
const MAX_DRIVE_INCREMENTAL_PAGES = 5
const DEFAULT_READ_CONCURRENCY = 5
const DEFAULT_MAX_READ_RETRIES = 2
const DEFAULT_RETRY_BASE_DELAY_MS = 250
const DEFAULT_MAX_TOTAL_RETRY_DELAY_MS = 4_000
const RETRYABLE_READ_STATUSES = new Set([429, 500, 502, 503, 504])

/** The Mac's EXPORT_TYPES: Google-native files become readable text on export. */
const EXPORT_TYPES: Record<string, string> = {
  'application/vnd.google-apps.document': 'text/plain',
  'application/vnd.google-apps.presentation': 'text/plain',
  'application/vnd.google-apps.spreadsheet': 'text/csv'
}

const MODIFIED_AFTER = /^\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}(?:\.\d{1,3})?(?:Z|[+-]\d{2}:\d{2}))?$/
const CALENDAR_DATE = /^(\d{4})-(\d{2})-(\d{2})(?:T|$)/
/** Opaque provider values must survive a round trip through the request grammar. */
function opaqueValue(value: unknown, max: number): value is string {
  return typeof value === 'string' && value.length >= 1 && value.length <= max &&
    [...value].every(character => {
      const code = character.codePointAt(0)!
      return code >= 0x20 && code !== 0x7f
    })
}

function pageToken(value: unknown): value is string {
  return opaqueValue(value, 512)
}

/**
 * Drive `nextPageToken` is an opaque server-to-server cursor already bounded by
 * MAX_GOOGLE_RESPONSE_BYTES and encoded via URLSearchParams, so do not impose
 * Gmail's 512-char request-grammar limit. Reject empty, non-string, or ASCII
 * control characters without copying the token into an array.
 */
function drivePageToken(value: unknown): value is string {
  if (typeof value !== 'string' || value.length === 0) return false
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i)
    if (code < 0x20 || code === 0x7f) return false
  }
  return true
}

/** A real calendar day: Date.parse would otherwise normalize 2026-02-31 into March. */
function realCalendarDay(value: string): boolean {
  const match = CALENDAR_DATE.exec(value)
  if (!match) return false
  const year = Number(match[1])
  const month = Number(match[2])
  const day = Number(match[3])
  const date = new Date(0)
  date.setUTCFullYear(year, month - 1, day)
  return date.getUTCFullYear() === year && date.getUTCMonth() === month - 1 && date.getUTCDate() === day
}

/** A day or RFC 3339 instant, normalized to UTC so it can sit inside a Drive query literally. */
function driveModifiedAfter(value: string | undefined): string {
  if (value === undefined) return ''
  if (!MODIFIED_AFTER.test(value) || !realCalendarDay(value) || !Number.isFinite(Date.parse(value))) throw new Error('invalid_input')
  return new Date(Date.parse(value)).toISOString()
}

export const GOOGLE_GMAIL_SOURCE = 'google:gmail'
export const GOOGLE_DRIVE_SOURCE = 'google:drive'
const CALENDAR_SOURCE = 'google:calendar:'

const GMAIL_READ = 'https://www.googleapis.com/auth/gmail.readonly'
const GMAIL_SEND = 'https://www.googleapis.com/auth/gmail.send'
const GMAIL_MODIFY = MATRIX_GOOGLE_MAIL_MANAGE_SCOPE
const CALENDAR_READ = 'https://www.googleapis.com/auth/calendar.calendarlist.readonly'
const CALENDAR_EVENTS = 'https://www.googleapis.com/auth/calendar.events'
const CALENDAR_FULL = 'https://www.googleapis.com/auth/calendar'
const DRIVE_READ = 'https://www.googleapis.com/auth/drive.readonly'
const DRIVE_FULL = 'https://www.googleapis.com/auth/drive'

interface JsonRecord { [key: string]: unknown }

function record(value: unknown): JsonRecord {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('response_invalid')
  return value as JsonRecord
}

function cleanText(value: unknown, max = 2_000): string {
  return typeof value === 'string' ? value.slice(0, max) : ''
}

async function readBounded(response: Response, limit: number): Promise<Buffer> {
  try {
    return await readBoundedBytes(response, limit, { checkContentLength: 'numeric' })
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) throw new Error('too_large')
    throw error
  }
}

function responseCode(status: number): string {
  if (status === 400) return 'invalid_input'
  if (status === 401) return 'reconnect'
  if (status === 403) return 'denied'
  if (status === 404) return 'not_found'
  if (status === 409 || status === 412) return 'conflict'
  if (status === 429) return 'busy'
  return status >= 500 ? 'unavailable' : 'refused'
}

export class GoogleApiError extends Error {
  readonly retryAfterSeconds: number | undefined
  constructor(code: string, retryAfterSeconds?: number) {
    super(code)
    this.retryAfterSeconds = retryAfterSeconds
  }
}

function parseRetryAfterSeconds(headerValue: string | null, nowMs: number): number | undefined {
  if (!headerValue) return undefined
  const trimmed = headerValue.trim()
  if (!trimmed) return undefined
  if (/^\d+$/u.test(trimmed)) {
    const parsed = Number(trimmed)
    if (!Number.isSafeInteger(parsed)) return undefined
    return Math.min(86_400, Math.max(1, parsed))
  }
  const timestamp = Date.parse(trimmed)
  if (!Number.isFinite(timestamp)) return undefined
  const deltaSeconds = Math.ceil((timestamp - nowMs) / 1000)
  if (deltaSeconds <= 0) return undefined
  return Math.min(86_400, deltaSeconds)
}

function abortableSleep(ms: number, signal: AbortSignal): Promise<void> {
  if (signal.aborted) return Promise.reject(new GoogleApiError('cancelled'))
  if (ms <= 0) return Promise.resolve()
  return new Promise((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer)
      reject(new GoogleApiError('cancelled'))
    }
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', onAbort)
      resolve()
    }, ms)
    signal.addEventListener('abort', onAbort, { once: true })
  })
}

async function mapBounded<T, R>(
  items: readonly T[],
  concurrency: number,
  fn: (item: T, index: number) => Promise<R>,
): Promise<R[]> {
  if (items.length === 0) return []
  const results = new Array<R>(items.length)
  const limit = Math.max(1, Math.min(concurrency, items.length))
  let nextIndex = 0
  let firstError: unknown = null
  let hasError = false

  const worker = async () => {
    while (!hasError) {
      const index = nextIndex
      nextIndex += 1
      if (index >= items.length) return
      try {
        results[index] = await fn(items[index]!, index)
      } catch (error) {
        if (!hasError) {
          hasError = true
          firstError = error
        }
        return
      }
    }
  }

  await Promise.all(Array.from({ length: limit }, () => worker()))
  if (hasError) throw firstError
  return results
}

type MailControlRequest = Extract<MatrixGoogleToolRequest, { action:
  'read_message' | 'list_labels' | 'list_drafts' | 'mailbox' | 'create_label' | 'create_draft' | 'update_draft' }>

export interface GoogleApiExecutorOptions {
  fetchImpl?: typeof fetch
  now?: () => Date
  concurrency?: number
  maxReadRetries?: number
  retryBaseDelayMs?: number
  maxTotalRetryDelayMs?: number
  sleep?: (ms: number, signal: AbortSignal) => Promise<void>
  random?: () => number
  /** Invoked at most once per stale token on an idempotent GET 401 to evict and mint a fresh token. */
  onUnauthorized?: (staleAccessToken: string) => Promise<GoogleToolExecution['access'] | null | void>
}

/** Direct Google REST executor. The access token exists only in the Authorization header here. */
export class GoogleApiExecutor implements GoogleToolExecutor {
  private readonly fetchImpl: typeof fetch
  private readonly now: () => Date
  private readonly concurrency: number
  private readonly maxReadRetries: number
  private readonly retryBaseDelayMs: number
  private readonly maxTotalRetryDelayMs: number
  private readonly sleepImpl: (ms: number, signal: AbortSignal) => Promise<void>
  private readonly random: () => number
  private readonly onUnauthorized: GoogleApiExecutorOptions['onUnauthorized']
  private readonly activeAccess = new WeakMap<GoogleToolExecution, GoogleToolExecution['access']>()
  private readonly authRefreshInFlight = new WeakMap<GoogleToolExecution, { staleToken: string; promise: Promise<GoogleToolExecution['access'] | null> }>()
  /** Each account's own addresses (primary + verified send-as aliases) for replies, asked of Gmail once per ten minutes. */
  private readonly owners = new OwnerAddressCache()

  constructor(options: GoogleApiExecutorOptions = {}) {
    this.fetchImpl = options.fetchImpl ?? fetch
    this.now = options.now ?? (() => new Date())
    this.concurrency = Math.max(1, Math.min(10, Math.floor(options.concurrency ?? DEFAULT_READ_CONCURRENCY)))
    this.maxReadRetries = Math.max(0, Math.min(4, Math.floor(options.maxReadRetries ?? DEFAULT_MAX_READ_RETRIES)))
    this.retryBaseDelayMs = Math.max(0, Math.floor(options.retryBaseDelayMs ?? DEFAULT_RETRY_BASE_DELAY_MS))
    this.maxTotalRetryDelayMs = Math.max(0, Math.floor(options.maxTotalRetryDelayMs ?? DEFAULT_MAX_TOTAL_RETRY_DELAY_MS))
    this.sleepImpl = options.sleep ?? abortableSleep
    this.random = options.random ?? Math.random
    this.onUnauthorized = options.onUnauthorized
  }

  private checkPersonal(input: GoogleToolExecution) {
    if (GooglePersonalScopesSchema.safeParse(input.access.scopes).success &&
        !allowsPersonalRead(input.access.scopes, input.request.action)) throw new Error('scope_missing')
  }

  async execute(input: GoogleToolExecution): Promise<unknown> {
    this.checkPersonal(input)
    switch (input.request.action) {
      case 'status': return this.status(input)
      case 'agenda': return this.agenda(input, input.request)
      case 'waiting': return this.mailSearch(input, 'newer_than:7d -from:me')
      case 'search_mail': return this.mailSearch(input, input.request.query, input.request)
      case 'read_thread': return this.readThread(input, input.request)
      case 'search_drive': return this.searchDrive(input, input.request)
      case 'read_file': return this.readFile(input, input.request)
      case 'send_email': return this.sendEmail(input, input.request)
      case 'create_event': return this.writeEvent(input, input.request, false)
      case 'update_event': return this.writeEvent(input, input.request, true)
      case 'read_message': case 'list_labels': case 'list_drafts': case 'mailbox':
      case 'create_label': case 'create_draft': case 'update_draft':
        return this.mailControl(input, input.request)
      case 'download_attachment': throw new Error('invalid_input')
    }
  }

  /** Mailbox control through the shared Gmail adapters; a refusal of theirs is a typed answer, not a crash. */
  private async mailControl(input: GoogleToolExecution, request: MailControlRequest): Promise<unknown> {
    requireSource(request.sourceId, GOOGLE_GMAIL_SOURCE)
    const api = this.gmailApi(input)
    const canManage = matrixGoogleCanManageMail(input.access.scopes)

    try {
      switch (request.action) {
        case 'read_message': return { sourceId: GOOGLE_GMAIL_SOURCE, ...await readMessage(api, request) }
        case 'list_labels': return { sourceId: GOOGLE_GMAIL_SOURCE, ...await listLabels(api) }
        case 'list_drafts': {
          const { drafts, nextPageToken } = await listDrafts(api, request)
          return { sourceId: GOOGLE_GMAIL_SOURCE, drafts,
            ...(nextPageToken ? { nextPages: [{ sourceId: GOOGLE_GMAIL_SOURCE, pageToken: nextPageToken }] } : {}) }
        }
        case 'mailbox': return { sourceId: GOOGLE_GMAIL_SOURCE, ...await mailboxChange(api, request, canManage) }
        case 'create_label': return { sourceId: GOOGLE_GMAIL_SOURCE, ...await createLabel(api, request, canManage) }
        case 'create_draft': case 'update_draft':
          return { sourceId: GOOGLE_GMAIL_SOURCE, ...await writeDraft(api, request, canManage, this.composeContext(input)) }
      }
    } catch (error) {
      if (error instanceof GmailMailError) {
        return { error: error.code, ...(GMAIL_MAIL_HINTS[error.code] ? { hint: GMAIL_MAIL_HINTS[error.code] } : {}) }
      }
      throw error
    }
  }

  async checkAttachmentSize(input: GoogleToolExecution, maxBytes: number): Promise<void> {
    const request=input.request;
    if (request.action!=='download_attachment') throw new Error('invalid_input');
    requireSource(request.sourceId, GOOGLE_GMAIL_SOURCE);
    if (!this.hasScope(input, GMAIL_READ, GMAIL_MODIFY)) throw new Error('not_allowed');
    const message=await this.gmailApi(input).json(`messages/${encodeURIComponent(request.messageId)}?format=full`);
    const file=attachmentsOf(message.payload).find(item=>item.attachmentId===request.attachmentId);
    if (!file) throw new Error('not_found');
    if (!Number.isSafeInteger(file.size) || file.size<0 || file.size>maxBytes) throw new Error('too_large');
  }

  /** One attachment's bytes for the broker's raw route. Needs read access only; nothing in Gmail changes. */
  async attachment(input: GoogleToolExecution, maxBytes?: number): Promise<GoogleAttachment> {
    const request = input.request
    if (request.action !== 'download_attachment') throw new Error('invalid_input')
    requireSource(request.sourceId, GOOGLE_GMAIL_SOURCE)
    if (!this.hasScope(input, GMAIL_READ, GMAIL_MODIFY)) throw new Error('not_allowed')
    return fetchAttachment(this.gmailApi(input), request, maxBytes)
  }

  private gmailApi(input: GoogleToolExecution): GmailApi {
    return {
      json: (path, init, limit) => this.json(input, `${GMAIL}/${path}`, {
        method: init?.method ?? 'GET',
        ...(init?.body !== undefined ? { body: JSON.stringify(init.body) } : {})
      }, limit),
      // A message of up to 25 MB goes to Gmail's media-upload endpoint (the JSON `raw` field stops near 5 MB).
      upload: (request, limit) => this.json(input, `${GMAIL_UPLOAD}/${request.path}?uploadType=${request.uploadType}`, {
        method: request.method,
        headers: { 'content-type': request.contentType },
        body: request.body as unknown as BodyInit
      }, limit)
    }
  }

  private currentAccess(input: GoogleToolExecution): GoogleToolExecution['access'] {
    return this.activeAccess.get(input) ?? input.access
  }

  private async refreshAfterUnauthorized(
    input: GoogleToolExecution,
    staleToken: string,
  ): Promise<GoogleToolExecution['access'] | null> {
    if (!this.onUnauthorized) return null
    const current = this.currentAccess(input)
    if (current.accessToken !== staleToken) {
      return current
    }
    const existing = this.authRefreshInFlight.get(input)
    // One refresh per execution, including a rejected refresh. Late 401s
    // from sibling workers must observe the same outcome.
    if (existing) return existing.staleToken === staleToken ? existing.promise : null
    const promise = (async () => {
      const refreshed = await this.onUnauthorized!(staleToken)
      if (refreshed && refreshed.accessToken === staleToken) {
        invalidateCachedGoogleAccessTokenByValue(staleToken)
        return null
      }
      if (refreshed && typeof refreshed.accessToken === 'string' && refreshed.accessToken) {
        if (current.scopes.length !== refreshed.scopes.length ||
            !current.scopes.every(scope => refreshed.scopes.includes(scope))) throw new Error('scope_missing')
        this.activeAccess.set(input, refreshed)
        return refreshed
      }
      return null
    })()
    this.authRefreshInFlight.set(input, { staleToken, promise })
    return promise
  }

  private async google(input: GoogleToolExecution, url: string, init: RequestInit = {}): Promise<Response> {
    const method = (init.method ?? 'GET').toUpperCase()
    const isIdempotentRead = method === 'GET'
    let transientAttempt = 0
    let totalBackoffMs = 0
    let retriedAuth = false

    while (true) {
      if (input.signal.aborted) throw new GoogleApiError('cancelled')
      const usedToken = this.currentAccess(input).accessToken
      let response: Response
      try {
        const headers = new Headers(init.headers)
        headers.set('accept', headers.get('accept') ?? 'application/json')
        headers.set('authorization', `Bearer ${usedToken}`)
        if (init.body !== undefined && !headers.has('content-type')) headers.set('content-type', 'application/json; charset=utf-8')
        response = await this.fetchImpl(url, {
          ...init,
          redirect: isIdempotentRead ? 'follow' : 'error',
          headers,
          signal: input.signal
        })
      } catch {
        if (input.signal.aborted) throw new GoogleApiError('cancelled')
        if (isIdempotentRead && transientAttempt < this.maxReadRetries) {
          const remainingBudgetMs = this.maxTotalRetryDelayMs - totalBackoffMs
          if (remainingBudgetMs > 0 || this.retryBaseDelayMs === 0) {
            const rawDelay = Math.round(this.retryBaseDelayMs * (2 ** transientAttempt) * (1 + this.random() * 0.25))
            const delayMs = this.maxTotalRetryDelayMs > 0 ? Math.min(remainingBudgetMs, rawDelay) : 0
            transientAttempt += 1
            totalBackoffMs += delayMs
            await this.sleepImpl(delayMs, input.signal)
            continue
          }
        }
        throw new GoogleApiError('network')
      }

      if (response.ok) return response

      const retryAfterSeconds = response.status === 429 || response.status === 503
        ? parseRetryAfterSeconds(response.headers.get('retry-after'), this.now().getTime())
        : undefined
      await response.body?.cancel().catch(() => undefined)

      if (response.status === 401) {
        invalidateCachedGoogleAccessTokenByValue(usedToken)
        if (isIdempotentRead && !retriedAuth && this.onUnauthorized) {
          retriedAuth = true
          const fresh = await this.refreshAfterUnauthorized(input, usedToken)
          if (fresh) continue
        }
        throw new GoogleApiError('reconnect')
      }

      if (isIdempotentRead && RETRYABLE_READ_STATUSES.has(response.status) && transientAttempt < this.maxReadRetries) {
        const remainingBudgetMs = this.maxTotalRetryDelayMs - totalBackoffMs
        const retryAfterMs = retryAfterSeconds !== undefined ? retryAfterSeconds * 1000 : undefined
        if (retryAfterMs !== undefined) {
          // Honor Retry-After strictly; if the requested wait exceeds our remaining budget,
          // fail fast with Google's real Retry-After instead of hammering early.
          if (retryAfterMs <= remainingBudgetMs) {
            transientAttempt += 1
            totalBackoffMs += retryAfterMs
            await this.sleepImpl(retryAfterMs, input.signal)
            continue
          }
        } else if (remainingBudgetMs > 0 || this.retryBaseDelayMs === 0) {
          const rawDelay = Math.round(this.retryBaseDelayMs * (2 ** transientAttempt) * (1 + this.random() * 0.25))
          const delayMs = this.maxTotalRetryDelayMs > 0 ? Math.min(remainingBudgetMs, rawDelay) : 0
          transientAttempt += 1
          totalBackoffMs += delayMs
          await this.sleepImpl(delayMs, input.signal)
          continue
        }
      }

      throw new GoogleApiError(responseCode(response.status), retryAfterSeconds)
    }
  }

  private async json(input: GoogleToolExecution, url: string, init: RequestInit = {},
    limit = MAX_GOOGLE_RESPONSE_BYTES): Promise<JsonRecord> {
    const response = await this.google(input, url, init)
    const bytes = await readBounded(response, limit)
    try { return record(JSON.parse(bytes.toString('utf8') || '{}')) }
    catch (error) {
      if (error instanceof Error && error.message === 'too_large') throw error
      throw new Error('response_invalid')
    }
  }

  private hasScope(input: GoogleToolExecution, narrow: string, broad?: string): boolean {
    return input.access.scopes.includes(narrow) || Boolean(broad && input.access.scopes.includes(broad))
  }

  private async profile(input: GoogleToolExecution): Promise<{ email: string }> {
    const value = await this.json(input, `${GMAIL}/profile`)
    const email = cleanText(value.emailAddress, 254)
    if (!email) throw new Error('response_invalid')
    return { email }
  }

  private async calendars(input: GoogleToolExecution): Promise<Array<{
    id: string; summary: string; primary: boolean; writable: boolean
  }>> {
    const value = await this.json(input, `${CALENDAR}/users/me/calendarList?maxResults=250&showDeleted=false&showHidden=false`)
    if ('error' in value || !Array.isArray(value.items)) throw new GoogleApiError('response_invalid')
    const parsed = value.items.flatMap(item => {
      if (!item || typeof item !== 'object' || Array.isArray(item)) return []
      const row = item as JsonRecord
      const id = cleanText(row.id, 320)
      if (!id) return []
      return [{
        id,
        summary: cleanText(row.summaryOverride || row.summary, 500) || (row.primary === true ? 'Primary' : 'Calendar'),
        primary: row.primary === true,
        writable: ['owner', 'writer'].includes(cleanText(row.accessRole, 20))
      }]
    })
    const primary = parsed.findIndex(calendar => calendar.primary)
    if (primary >= MAX_CALENDARS) parsed[MAX_CALENDARS - 1] = parsed[primary]!
    return parsed.length ? parsed.slice(0, MAX_CALENDARS) : [{ id: 'primary', summary: 'Primary', primary: true, writable: true }]
  }

  private async status(input: GoogleToolExecution): Promise<unknown> {
    const gmail = this.hasScope(input, GMAIL_READ, GMAIL_MODIFY)
    const drive = this.hasScope(input, DRIVE_READ, DRIVE_FULL)
    const calendarWrite = this.hasScope(input, CALENDAR_EVENTS, CALENDAR_FULL)
    const calendar = this.hasScope(input, GOOGLE_PERSONAL_READ.calendar) ||
      (this.hasScope(input, CALENDAR_READ, CALENDAR_FULL) && calendarWrite)
    const [profile, calendars] = await Promise.all([
      gmail ? this.profile(input) : undefined, calendar ? this.calendars(input) : []
    ])
    return {
      accounts: [{
        ...(profile && { account: profile.email }),
        gmail, calendar, drive,
        send: this.hasScope(input, GMAIL_SEND, GMAIL_MODIFY),
        manage: matrixGoogleCanManageMail(input.access.scopes),
        sources: [
          ...(profile ? [{ sourceId: GOOGLE_GMAIL_SOURCE, kind: 'email', label: profile.email, enabled: true,
            writable: this.hasScope(input, GMAIL_SEND, GMAIL_MODIFY) }] : []),
          ...calendars.map(item => ({
            sourceId: calendarSource(item.id), kind: 'calendar', label: item.summary,
            enabled: true, writable: calendarWrite && item.writable
          })),
          ...(drive ? [{ sourceId: GOOGLE_DRIVE_SOURCE, kind: 'drive', ...(profile && { label: profile.email }), enabled: true }] : [])
        ]
      }]
    }
  }

  private async agenda(input: GoogleToolExecution, request: Extract<MatrixGoogleToolRequest, { action: 'agenda' }>): Promise<unknown> {
    const timeZone = validTimeZone(input.timeZone) ? input.timeZone! : 'UTC'
    const range = googleAgendaRange(request.when, this.now(), timeZone)
    const calendars = await this.calendars(input)
    const history = request.when === 'past_30d' || request.when === 'past_365d'
    const maxResults = history ? MAX_CALENDAR_HISTORY_RESULTS : MAX_CALENDAR_RESULTS
    type CalendarOutcome =
      | { ok: true; truncated: boolean; events: Array<Record<string, unknown>> }
      | { ok: false; calendar: typeof calendars[number]; code: string; error: unknown }

    const outcomes = await mapBounded(calendars, this.concurrency, async (calendar): Promise<CalendarOutcome> => {
      const query = new URLSearchParams({
        singleEvents: 'true', orderBy: 'startTime', maxResults: String(maxResults),
        timeMin: range.start, timeMax: range.end, timeZone
      })
      try {
        const value = await this.json(input, `${CALENDAR}/calendars/${encodeURIComponent(calendar.id)}/events?${query}`)
        if (!Array.isArray(value.items) || 'error' in value) throw new GoogleApiError('response_invalid')
        const calEvents: Array<Record<string, unknown>> = []
        for (const item of value.items) {
          if (!item || typeof item !== 'object' || Array.isArray(item)) throw new GoogleApiError('response_invalid')
          const event = item as JsonRecord
          const start = event.start && typeof event.start === 'object' && !Array.isArray(event.start) ? event.start as JsonRecord : {}
          const end = event.end && typeof event.end === 'object' && !Array.isArray(event.end) ? event.end as JsonRecord : {}
          calEvents.push({
            title: cleanText(event.summary, 500),
            start: cleanText(start.dateTime || start.date, 64),
            end: cleanText(end.dateTime || end.date, 64),
            ...(typeof start.date === 'string' ? { allDay: true } : {}),
            ...(event.location ? { location: cleanText(event.location, 300) } : {}),
            ...(event.description ? { notes: cleanText(event.description, 500) } : {}),
            calendar: calendar.summary,
            sourceId: calendarSource(calendar.id),
            eventId: cleanText(event.id, 1024)
          })
        }
        return { ok: true, truncated: Boolean(value.nextPageToken), events: calEvents }
      } catch (error) {
        // Only local REST failures are partial. A refresh may throw an
        // authorization/binding error, whose text is never response data.
        if (input.signal.aborted || !(error instanceof GoogleApiError)
          || !['denied', 'not_found', 'busy', 'network', 'unavailable'].includes(error.message)) throw error
        return { ok: false, calendar, code: error.message, error }
      }
    })

    if (input.signal.aborted) throw new GoogleApiError('cancelled')
    const primaryFailure = outcomes.find((outcome): outcome is Extract<CalendarOutcome, { ok: false }> => !outcome.ok && outcome.calendar.primary)
    if (primaryFailure) throw primaryFailure.error

    const succeeded = outcomes.filter((outcome): outcome is Extract<CalendarOutcome, { ok: true }> => outcome.ok)
    if (succeeded.length === 0) {
      const firstFailure = outcomes.find((outcome): outcome is Extract<CalendarOutcome, { ok: false }> => !outcome.ok)
      if (firstFailure) throw firstFailure.error
    }

    const events: Array<Record<string, unknown>> = []
    const calendarErrors: Array<{ calendar: string; sourceId: string; error: string }> = []
    let truncated = false
    for (const outcome of outcomes) {
      if (outcome.ok) {
        if (outcome.truncated) truncated = true
        events.push(...outcome.events)
      } else {
        calendarErrors.push({
          calendar: outcome.calendar.summary,
          sourceId: calendarSource(outcome.calendar.id),
          error: outcome.code,
        })
      }
    }

    events.sort((left, right) => String(left.start).localeCompare(String(right.start)))
    if (events.length > MAX_CALENDAR_AGGREGATE) {
      truncated = true
      // History keeps the most recent events; a forward window keeps the nearest.
      if (history) events.splice(0, events.length - MAX_CALENDAR_AGGREGATE)
      else events.length = MAX_CALENDAR_AGGREGATE
    }
    return {
      when: request.when,
      timeZone,
      events,
      ...(truncated ? { truncated: true } : {}),
      ...(calendarErrors.length > 0 ? { partial: true, calendarErrors } : {}),
    }
  }

  private async mailSearch(input: GoogleToolExecution, queryText: string,
    page?: Extract<MatrixGoogleToolRequest, { action: 'search_mail' }>): Promise<unknown> {
    // The controller serves one mailbox; a named one must be it, and a cursor must be Gmail's own.
    if (page?.sourceId !== undefined) requireSource(page.sourceId, GOOGLE_GMAIL_SOURCE)
    if (page?.pageToken !== undefined && !pageToken(page.pageToken)) throw new Error('invalid_input')
    const query = new URLSearchParams({ q: queryText, maxResults: String(MAX_MAIL_RESULTS),
      ...(page?.pageToken ? { pageToken: page.pageToken } : {}) })
    const listed = await this.json(input, `${GMAIL}/threads?${query}`)
    const nextPageToken = pageToken(listed.nextPageToken)
      ? listed.nextPageToken : undefined
    const threadIds = (Array.isArray(listed.threads) ? listed.threads : [])
      .slice(0, MAX_MAIL_RESULTS)
      .map(item => cleanText((item as JsonRecord | undefined)?.id, 200))
      .filter(Boolean)
    const threads = await mapBounded(threadIds, this.concurrency, async (id) => {
      const params = new URLSearchParams({ format: 'metadata' })
      for (const name of ['From', 'Subject', 'Date', 'Message-ID', 'Reply-To']) params.append('metadataHeaders', name)
      const thread = await this.json(input, `${GMAIL}/threads/${encodeURIComponent(id)}?${params}`)
      const messages = Array.isArray(thread.messages) ? thread.messages : []
      const latest = record(messages.at(-1) ?? {})
      const headers = gmailHeaders(latest)
      return {
        sourceId: GOOGLE_GMAIL_SOURCE,
        threadId: id,
        subject: cleanText(headers.subject, 500),
        from: cleanText(headers.from, 500),
        date: cleanText(headers.date, 128),
        snippet: cleanText(latest.snippet, 1_000),
        ...(input.internalSweep ? { latestMessageId: cleanText(latest.id, 200) } : {}),
        messages: messages.length
      }
    })
    return { threads, ...(page && nextPageToken ? { nextPages: [{ sourceId: GOOGLE_GMAIL_SOURCE, pageToken: nextPageToken }] } : {}) }
  }

  private async readThread(input: GoogleToolExecution,
    request: Extract<MatrixGoogleToolRequest, { action: 'read_thread' }>): Promise<unknown> {
    requireSource(request.sourceId, GOOGLE_GMAIL_SOURCE)
    const value = await this.json(input, `${GMAIL}/threads/${encodeURIComponent(request.threadId)}?format=full`)
    const all = Array.isArray(value.messages) ? value.messages : []
    let cut = false
    const messages = all.slice(-20).flatMap(message => {
      if (!message || typeof message !== 'object' || Array.isArray(message)) return []
      const row = message as JsonRecord
      const headers = gmailHeaders(row)
      const full = gmailText(row)
      const clipped = full.length > 20_000
      if (clipped) cut = true
      return [{
        id: cleanText(row.id, 200),
        from: cleanText(headers.from, 500),
        to: cleanText(headers.to, 1_000),
        date: cleanText(headers.date, 128),
        subject: cleanText(headers.subject, 500),
        messageId: cleanText(headers['message-id'], 1_000),
        text: full.slice(0, 20_000),
        // A cut body says so; read_message with this id continues it.
        ...(clipped ? { truncated: true, textLength: full.length } : {}),
        snippet: cleanText(row.snippet, 1_000),
        attachments: attachmentsOf(row.payload)
      }]
    })
    const last = messages.at(-1)
    const replyTo = last ? addressOf(String((last as JsonRecord).from ?? '')) : ''
    const subject = String((last as JsonRecord | undefined)?.subject ?? '')
    const older = omittedMessages(all, messages.length)
    return {
      sourceId: GOOGLE_GMAIL_SOURCE,
      threadId: request.threadId,
      messages,
      // Never silent: older messages and cut bodies are named, with the way to read them.
      ...(older.olderMessages || cut ? {
        truncated: true,
        ...older,
        hint: 'This thread is longer than one answer: call read_message with a message id for the full text or an older message.'
      } : {}),
      ...(last && replyTo ? { reply: {
        to: [replyTo], subject: /^re:/i.test(subject) ? subject : `Re: ${subject}`,
        threadId: request.threadId, inReplyTo: String((last as JsonRecord).messageId ?? '')
      } } : {})
    }
  }

  /** The owner's own addresses for a reply-all: the mailbox account, asked of Gmail only when a reply needs it. */
  private composeContext(input: GoogleToolExecution): ComposeContext {
    return {
      owner: async () => {
        const email = (await this.profile(input)).email
        return ownerAddresses(this.gmailApi(input), email, this.owners)
      }
    }
  }

  /** Sends through the shared composer: CC/BCC, reply and forward, attachments, one MIME builder for Mac and cloud. */
  private async sendEmail(input: GoogleToolExecution,
    request: Extract<MatrixGoogleToolRequest, { action: 'send_email' }>): Promise<unknown> {
    requireSource(request.sourceId, GOOGLE_GMAIL_SOURCE)

    try {
      return await sendMessage(this.gmailApi(input), request, this.composeContext(input))
    } catch (error) {
      if (error instanceof GmailMailError) {
        return { error: error.code, ...(GMAIL_MAIL_HINTS[error.code] ? { hint: GMAIL_MAIL_HINTS[error.code] } : {}) }
      }
      throw error
    }
  }

  /**
   * The exact message a reply or forward will send (final recipients, subject, quoted original and file
   * names), for the owner's confirmation. Reads the original; sends and changes nothing.
   */
  async preview(input: GoogleToolExecution): Promise<Record<string, unknown>> {
    this.checkPersonal(input)
    const request = input.request
    if (request.action !== 'send_email' && request.action !== 'create_draft' && request.action !== 'update_draft')
      throw new Error('invalid_input')
    requireSource(request.sourceId, GOOGLE_GMAIL_SOURCE)

    try {
      const message = await resolveCompose(this.gmailApi(input), request, this.composeContext(input), { bytes: true, send: request.action === 'send_email' })
      return this.composePreview(request, message)
    } catch (error) {
      if (error instanceof GmailMailError) {
        return { error: error.code, ...(GMAIL_MAIL_HINTS[error.code] ? { hint: GMAIL_MAIL_HINTS[error.code] } : {}) }
      }
      throw error
    }
  }

  /** Resolve once with bytes, compare the confirmed draft, then dispatch those exact bytes. */
  async executeConfirmed(input: GoogleToolExecution, expected: Record<string, unknown>,
    beforeWrite?: () => Promise<void>): Promise<unknown> {
    this.checkPersonal(input)
    const request = input.request;
    if (request.action !== 'send_email' && request.action !== 'create_draft' && request.action !== 'update_draft')
      throw new Error('invalid_input');
    requireSource(request.sourceId, GOOGLE_GMAIL_SOURCE);
    const api = this.gmailApi(input);
    const context = this.composeContext(input);
    const check = async (message: ResolvedMessage) => {
      if (canonicalJson(this.composePreview(request, message)) !== canonicalJson(expected)) throw new Error('confirmation_changed');
      await beforeWrite?.();
    };
    if (request.action !== 'send_email')
      return { sourceId: GOOGLE_GMAIL_SOURCE, ...await writeDraft(api, request, matrixGoogleCanManageMail(input.access.scopes), context, check) };
    const message = await resolveCompose(api, request, context, { bytes: true, send: true });
    await check(message);
    const receipt = await api.upload(messageUpload('send', buildMimeMessage(message), { threadId: message.threadId }));
    if (typeof receipt.id !== 'string' || !receipt.id) throw new Error('outcome_unknown');
    return { done: true, messageId: receipt.id, threadId: receipt.threadId };
  }

  private composePreview(request: Extract<MatrixGoogleToolRequest, { action: 'send_email' | 'create_draft' | 'update_draft' }>,
    message: ResolvedMessage): JsonRecord {
    return { ...composeSummary(message), quote: message.quote ?? '', references: message.references ?? [],
      ...(request.action === 'send_email' ? {} : { action: request.action, sourceId: request.sourceId,
        ...(request.draftId ? { draftId: request.draftId } : {}) }) };
  }

  private async writeEvent(input: GoogleToolExecution,
    request: Extract<MatrixGoogleToolRequest, { action: 'create_event' | 'update_event' }>, update: boolean): Promise<unknown> {
    const calendarId = calendarIdOf(request.sourceId)
    if (!calendarId || !Number.isFinite(Date.parse(request.start)) || !Number.isFinite(Date.parse(request.end)) ||
        Date.parse(request.end) <= Date.parse(request.start)) throw new Error('invalid_input')
    const body = {
      summary: request.title,
      start: { dateTime: request.start },
      end: { dateTime: request.end },
      ...(request.location !== undefined ? { location: request.location } : {}),
      ...(request.description !== undefined ? { description: request.description } : {})
    }
    const suffix = update ? `/${encodeURIComponent(request.eventId!)}` : ''
    const value = await this.json(input, `${CALENDAR}/calendars/${encodeURIComponent(calendarId)}/events${suffix}`, {
      method: update ? 'PATCH' : 'POST',
      body: JSON.stringify(body)
    })
    if (typeof value.id !== 'string' || !value.id) throw new Error('outcome_unknown');
    return {
      done: true,
      sourceId: request.sourceId,
      eventId: cleanText(value.id, 1024),
      title: cleanText(value.summary, 500) || request.title,
      start: eventTime(value.start) || request.start,
      end: eventTime(value.end) || request.end
    }
  }

  private async searchDrive(input: GoogleToolExecution,
    request: Extract<MatrixGoogleToolRequest, { action: 'search_drive' }>): Promise<unknown> {
    const after = driveModifiedAfter(request.modifiedAfter)
    const q = [
      'trashed = false',
      ...(request.query ? [`fullText contains '${request.query.replaceAll('\\', '\\\\').replaceAll("'", "\\'")}'`] : []),
      ...(after ? [`modifiedTime > '${after}'`] : [])
    ].join(' and ')
    const orderBy = request.sort === 'viewed' ? 'viewedByMeTime desc' : 'modifiedTime desc'
    const incremental = Boolean(after) && !request.query && request.sort !== 'viewed'
    const maxPages = incremental ? MAX_DRIVE_INCREMENTAL_PAGES : 1
    const files: Array<Record<string, unknown>> = []
    const seenTokens = new Set<string>()
    let cursorToken: string | undefined
    let truncated = false

    for (let page = 0; page < maxPages; page += 1) {
      // A stale, dense search would otherwise replay the newest rows forever.
      // Reserve the last read for a separate oldest-first page. Never continue a
      // descending page token in another order or claim the middle was covered.
      const oldest = incremental && !request.sort && page === MAX_DRIVE_INCREMENTAL_PAGES - 1 &&
        this.now().getTime() - Date.parse(after) > 3_600_000
      const query = new URLSearchParams({
        q, pageSize: String(MAX_DRIVE_RESULTS), orderBy: oldest ? 'modifiedTime' : orderBy,
        fields: 'nextPageToken,incompleteSearch,files(id,name,mimeType,modifiedTime,viewedByMeTime,size)',
        ...(cursorToken && !oldest ? { pageToken: cursorToken } : {})
      })
      const value = await this.json(input, `${DRIVE}/files?${query}`)
      if ('error' in value || !Array.isArray(value.files) || value.files.length > MAX_DRIVE_RESULTS) {
        throw new GoogleApiError('response_invalid')
      }
      if (value.incompleteSearch !== undefined && typeof value.incompleteSearch !== 'boolean') {
        throw new GoogleApiError('response_invalid')
      }
      const next = value.nextPageToken
      if (next !== undefined && (!drivePageToken(next) || (!oldest && seenTokens.has(next)))) {
        throw new GoogleApiError('response_invalid')
      }
      const rows = value.files.map(file => {
        if (!file || typeof file !== 'object' || Array.isArray(file)) throw new GoogleApiError('response_invalid')
        const row = file as JsonRecord
        const id = row.id
        if ('error' in row || !opaqueValue(id, 200) || !id.trim()) throw new GoogleApiError('response_invalid')
        // Incremental readers use the version timestamp to distinguish edits.
        if (incremental && value.incompleteSearch === false &&
            (typeof row.modifiedTime !== 'string' || row.modifiedTime.length > 64 ||
             !row.modifiedTime.includes('T') || !realCalendarDay(row.modifiedTime) ||
             !Number.isFinite(Date.parse(row.modifiedTime)))) throw new GoogleApiError('response_invalid')
        return {
          sourceId: GOOGLE_DRIVE_SOURCE, fileId: id, name: cleanText(row.name, 500),
          mimeType: cleanText(row.mimeType, 200), modifiedAt: cleanText(row.modifiedTime, 64),
          ...(row.viewedByMeTime ? { viewedAt: cleanText(row.viewedByMeTime, 64) } : {}),
          ...(row.size !== undefined ? { size: Number(row.size) } : {})
        }
      })
      if (oldest) {
        return { files, truncated: true, ...(value.incompleteSearch === false ? { oldestFiles: rows } : {}) }
      }
      files.push(...rows)
      if (value.incompleteSearch !== false) {
        truncated = true
        break
      }
      if (!next) break
      if (page + 1 >= maxPages) {
        truncated = true
        break
      }
      seenTokens.add(next)
      cursorToken = next
    }
    return { files, truncated }
  }

  private async readFile(input: GoogleToolExecution,
    request: Extract<MatrixGoogleToolRequest, { action: 'read_file' }>): Promise<unknown> {
    requireSource(request.sourceId, GOOGLE_DRIVE_SOURCE)
    const metadata = await this.json(input, `${DRIVE}/files/${encodeURIComponent(request.fileId)}?fields=id,name,mimeType,modifiedTime,size`)
    const mimeType = cleanText(metadata.mimeType, 200)
    const exportType = EXPORT_TYPES[mimeType]
    const plainText = /^text\//.test(mimeType) || mimeType === 'application/json' || mimeType === 'application/xml'
    const file = { sourceId: GOOGLE_DRIVE_SOURCE, fileId: request.fileId, name: cleanText(metadata.name, 500), mimeType }
    if (!exportType && !plainText) {
      return {
        ...file,
        contentUnavailable: 'unsupported_type',
        contentNote: 'Atum can read Google Docs, Sheets, Slides and plain text; PDF and Word files are not supported yet.'
      }
    }
    const url = exportType
      ? `${DRIVE}/files/${encodeURIComponent(request.fileId)}/export?mimeType=${encodeURIComponent(exportType)}`
      : `${DRIVE}/files/${encodeURIComponent(request.fileId)}?alt=media`
    const response = await this.google(input, url, {
      headers: { accept: exportType === 'text/csv' ? 'text/csv,text/plain' : 'text/plain,application/octet-stream' }
    })
    const bytes = await readBounded(response, MAX_TOOL_TEXT_BYTES)
    return {
      ...file,
      content: bytes.toString('utf8'),
      ...(exportType === 'text/csv' ? { contentNote: 'First sheet only (CSV export).' } : {})
    }
  }
}

function requireSource(actual: string, expected: string): void {
  if (actual !== expected) throw new Error('not_allowed')
}

export function calendarSource(calendarId: string): string {
  return `${CALENDAR_SOURCE}${Buffer.from(calendarId, 'utf8').toString('base64url')}`
}

export function calendarIdOf(sourceId: string): string | null {
  if (!sourceId.startsWith(CALENDAR_SOURCE)) return null
  const encoded = sourceId.slice(CALENDAR_SOURCE.length)
  if (!/^[A-Za-z0-9_-]{1,440}$/.test(encoded)) return null
  try {
    const decoded = Buffer.from(encoded, 'base64url').toString('utf8')
    return decoded && Buffer.from(decoded, 'utf8').toString('base64url') === encoded && Buffer.byteLength(decoded) <= 320
      ? decoded : null
  } catch { return null }
}

function validTimeZone(value: string | undefined): boolean {
  if (!value) return false
  try { new Intl.DateTimeFormat('en-US', { timeZone: value }).format(); return true }
  catch { return false }
}

interface LocalDate { year: number; month: number; day: number }

function localDate(value: Date, timeZone: string): LocalDate {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone, year: 'numeric', month: '2-digit', day: '2-digit'
  }).formatToParts(value)
  const read = (type: string) => Number(parts.find(part => part.type === type)?.value)
  return { year: read('year'), month: read('month'), day: read('day') }
}

function addDays(value: LocalDate, days: number): LocalDate {
  const date = new Date(Date.UTC(value.year, value.month - 1, value.day + days))
  return { year: date.getUTCFullYear(), month: date.getUTCMonth() + 1, day: date.getUTCDate() }
}

function zoneOffset(at: Date, timeZone: string): number {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone, hour12: false, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', second: '2-digit'
  }).formatToParts(at)
  const read = (type: string) => Number(parts.find(part => part.type === type)?.value)
  return Date.UTC(read('year'), read('month') - 1, read('day'), read('hour') % 24, read('minute'), read('second')) - at.getTime()
}

function midnight(value: LocalDate, timeZone: string): string {
  const target = Date.UTC(value.year, value.month - 1, value.day)
  let candidate = target
  for (let pass = 0; pass < 3; pass += 1) candidate = target - zoneOffset(new Date(candidate), timeZone)
  return new Date(candidate).toISOString()
}

export function googleAgendaRange(when: MatrixGoogleAgendaWhen, now: Date, timeZone: string): { start: string; end: string } {
  const date = localDate(now, timeZone)
  const bounds: Record<MatrixGoogleAgendaWhen, [number, number]> = {
    today: [0, 1],
    tomorrow: [1, 2],
    today_and_tomorrow: [0, 2],
    next_7d: [0, 7],
    past_30d: [-30, 1],
    past_365d: [-365, 1]
  }
  const [from, to] = bounds[when]
  return { start: midnight(addDays(date, from), timeZone), end: midnight(addDays(date, to), timeZone) }
}

function gmailHeaders(message: JsonRecord): Record<string, string> {
  const payload = message.payload && typeof message.payload === 'object' && !Array.isArray(message.payload)
    ? message.payload as JsonRecord : {}
  const headers = Array.isArray(payload.headers) ? payload.headers : []
  const result: Record<string, string> = {}
  for (const item of headers) {
    if (!item || typeof item !== 'object' || Array.isArray(item)) continue
    const row = item as JsonRecord
    if (typeof row.name === 'string' && typeof row.value === 'string') result[row.name.toLowerCase()] = row.value
  }
  return result
}

const gmailText = extractMessageText

function eventTime(value: unknown): string {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return ''
  const row = value as JsonRecord
  return cleanText(row.dateTime || row.date, 64)
}
