// @vitest-environment node
// Ported tests from atum-platform/atum-app@c7f21c3c26 packages/cloud-controller/test/google-api-executor.test.ts
import { describe, expect, it, vi } from 'vitest'

import type { MatrixGoogleToolRequest } from '../google/matrix-google-tool-request'
import { decodeMime, decodeRaw, decodeWords, parseUpload } from '../google/gmail-mime-test-utils'
import { GoogleApiExecutor, GOOGLE_GMAIL_SOURCE, calendarSource, googleAgendaRange } from '../google/api-executor'

const ACCESS = 'ya29.SYNTHETIC_ACCESS_TOKEN_NOT_REAL_0123456789'
const scopes = [
  'https://www.googleapis.com/auth/gmail.readonly', 'https://www.googleapis.com/auth/gmail.send',
  'https://www.googleapis.com/auth/calendar.calendarlist.readonly', 'https://www.googleapis.com/auth/calendar.events',
  'https://www.googleapis.com/auth/drive.readonly'
]

function execution(request: MatrixGoogleToolRequest) {
  return { access: { accessToken: ACCESS, expiresAt: Date.now() + 60_000, scopes }, request,
    executorId: '20000000-0000-4000-8000-000000000002', invocationId: '40000000-0000-4000-8000-000000000004',
    timeZone: 'Asia/Ho_Chi_Minh', signal: new AbortController().signal }
}

function response(value: unknown, status = 200) {
  return Response.json(value, { status })
}

const UPLOAD_PREFIX = '/upload/gmail/v1/users/me/'

/**
 * One Gmail write as the executor makes it: a media upload of the RFC 822 bytes. Returned in the legacy
 * `{ raw, threadId }` / `{ message: { raw, threadId } }` shape the assertions read, plus how it was uploaded.
 */
function uploaded(target: URL, init: RequestInit) {
  const path = target.pathname.slice(UPLOAD_PREFIX.length)
  const headers = new Headers(init.headers)
  const read = parseUpload(headers.get('content-type')!, init.body as Uint8Array)
  const metadata = read.metadata as any
  const threadId = metadata?.threadId ?? metadata?.message?.threadId
  const raw = read.mime.toString('base64url')

  return {
    path, uploadType: target.searchParams.get('uploadType'), metadata, mime: read.mime,
    body: path.startsWith('drafts') ? { message: { raw, ...(threadId ? { threadId } : {}) } } : { raw, ...(threadId ? { threadId } : {}) }
  }
}

describe('the controller Google REST adapter', () => {
  it('turns agenda into Calendar list/events calls and returns stable source and event IDs', async () => {
    const calls: Array<{ url: string; init: RequestInit }> = []
    const fetchImpl = vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
      calls.push({ url: String(url), init: init! })
      if (String(url).includes('/users/me/calendarList')) return response({ items: [
        { id: 'primary@example.test', summary: 'Work', primary: true, accessRole: 'owner' }
      ] })
      return response({ items: [{ id: 'event-1', summary: 'Standup',
        start: { dateTime: '2026-10-20T09:00:00+07:00' }, end: { dateTime: '2026-10-20T09:15:00+07:00' } }] })
    }) as typeof fetch
    const executor = new GoogleApiExecutor({ fetchImpl, now: () => new Date('2026-10-20T03:00:00Z') })

    const result = await executor.execute(execution({ action: 'agenda', when: 'today' })) as any

    expect(result).toEqual({ when: 'today', timeZone: 'Asia/Ho_Chi_Minh', events: [{
      title: 'Standup', start: '2026-10-20T09:00:00+07:00', end: '2026-10-20T09:15:00+07:00',
      calendar: 'Work', sourceId: calendarSource('primary@example.test'), eventId: 'event-1'
    }] })
    expect(calls).toHaveLength(2)
    const events = new URL(calls[1]!.url)
    expect(events.pathname).toContain('/calendars/primary%40example.test/events')
    expect(events.searchParams.get('timeMin')).toBe('2026-10-19T17:00:00.000Z')
    expect(events.searchParams.get('timeMax')).toBe('2026-10-20T17:00:00.000Z')
    expect(new Headers(calls[1]!.init.headers).get('authorization')).toBe(`Bearer ${ACCESS}`)
    expect(JSON.stringify(result)).not.toContain(ACCESS)
  })

  it('caps a long history across calendars and reports truncation', async () => {
    const calendars = ['work', 'personal', 'shared']
    const base = Date.parse('2025-10-19T00:00:00Z')
    const fetchImpl = vi.fn(async (url: string | URL | Request) => {
      const target = new URL(String(url))
      if (target.pathname.includes('/users/me/calendarList')) {
        return response({ items: calendars.map(id => ({ id: `${id}@example.test`, summary: id, accessRole: 'owner' })) })
      }
      const id = decodeURIComponent(target.pathname.split('/calendars/')[1]!.split('/events')[0]!)
      const index = calendars.indexOf(id.replace('@example.test', ''))
      return response({ items: Array.from({ length: 250 }, (_, item) => ({
        id: `${id}-${item}`,
        summary: `Event ${item}`,
        start: { dateTime: new Date(base + (index * 250 + item) * 60_000).toISOString() },
        end: { dateTime: new Date(base + (index * 250 + item) * 60_000 + 30_000).toISOString() }
      })) })
    }) as typeof fetch
    const executor = new GoogleApiExecutor({ fetchImpl, now: () => new Date('2026-10-20T03:00:00Z') })

    const result = await executor.execute(execution({ action: 'agenda', when: 'past_365d' })) as any

    expect(result.truncated).toBe(true)
    expect(result.events).toHaveLength(500)
    expect(result.events[0].eventId).toBe('personal@example.test-0')
    expect(result.events.every((event: any, index: number) => index === 0 || event.start >= result.events[index - 1].start)).toBe(true)
  })

  it('reports truncation when any calendar page is cut', async () => {
    const executor = new GoogleApiExecutor({ fetchImpl: (async (url) => {
      if (String(url).includes('/users/me/calendarList')) {
        return response({ items: [{ id: 'primary@example.test', summary: 'Primary', primary: true, accessRole: 'owner' }] })
      }
      return response({ items: [{ id: 'event-1', summary: 'One',
        start: { dateTime: '2026-10-20T09:00:00Z' }, end: { dateTime: '2026-10-20T09:30:00Z' } }], nextPageToken: 'next' })
    }) as typeof fetch })

    const result = await executor.execute(execution({ action: 'agenda', when: 'past_30d' })) as any

    expect(result.events).toHaveLength(1)
    expect(result.truncated).toBe(true)
  })

  it('rejects an impossible Drive calendar day before any request', async () => {
    const fetchImpl = vi.fn() as typeof fetch
    const executor = new GoogleApiExecutor({ fetchImpl })

    await expect(executor.execute(execution({ action: 'search_drive', modifiedAfter: '2026-02-31' })))
      .rejects.toThrow('invalid_input')
    expect(fetchImpl).not.toHaveBeenCalled()
  })

  it('uses Gmail thread-list and metadata shapes without accepting a caller account', async () => {
    const calls: Array<{ url: string; init: RequestInit }> = []
    const fetchImpl = vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
      calls.push({ url: String(url), init: init! })
      if (String(url).includes('/threads?')) return response({ threads: [{ id: 'thread-1' }] })
      return response({ messages: [{ id: 'message-1', snippet: 'Can you review?', payload: { headers: [
        { name: 'From', value: 'Lan <lan@example.test>' }, { name: 'Subject', value: 'Quote' },
        { name: 'Date', value: 'Tue, 20 Oct 2026 08:00:00 +0700' }
      ] } }] })
    }) as typeof fetch
    const executor = new GoogleApiExecutor({ fetchImpl })

    const result = await executor.execute(execution({ action: 'search_mail', query: 'from:lan newer_than:7d' })) as any

    expect(result.threads).toEqual([{ sourceId: GOOGLE_GMAIL_SOURCE, threadId: 'thread-1', subject: 'Quote',
      from: 'Lan <lan@example.test>', date: 'Tue, 20 Oct 2026 08:00:00 +0700', snippet: 'Can you review?', messages: 1 }])
    expect(new URL(calls[0]!.url).searchParams.get('q')).toBe('from:lan newer_than:7d')
    expect(calls[1]!.url).toContain('/threads/thread-1?')
    expect(calls.every(call => new Headers(call.init.headers).get('authorization') === `Bearer ${ACCESS}`)).toBe(true)

    const internal = await executor.execute({ ...execution({ action: 'search_mail', query: 'is:unread' }), internalSweep: true }) as any
    expect(internal.threads[0]).toMatchObject({ threadId: 'thread-1', latestMessageId: 'message-1' })
  })

  it('caps one mail search at the 25-thread read budget', async () => {
    const calls: Array<{ url: string; init: RequestInit }> = []
    const fetchImpl = vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
      calls.push({ url: String(url), init: init! })
      if (String(url).includes('/threads?')) {
        return response({ threads: Array.from({ length: 30 }, (_, index) => ({ id: `thread-${index}` })) })
      }
      return response({ messages: [{ id: 'message-1', snippet: 'Hello', payload: { headers: [] } }] })
    }) as typeof fetch
    const executor = new GoogleApiExecutor({ fetchImpl })

    const result = await executor.execute(execution({ action: 'search_mail', query: 'category:promotions newer_than:90d' })) as any

    expect(result.threads).toHaveLength(25)
    expect(new URL(calls[0]!.url).searchParams.get('maxResults')).toBe('25')
    expect(calls).toHaveLength(26)
  })

  it('follows a bounded Gmail page cursor for its own mailbox only', async () => {
    const calls: string[] = []
    const fetchImpl = vi.fn(async (url: string | URL | Request) => {
      calls.push(String(url))
      if (String(url).includes('/threads?')) return response({ threads: [{ id: 'thread-9' }], nextPageToken: '2222' })
      return response({ messages: [{ id: 'message-9', snippet: 'Old', payload: { headers: [] } }] })
    }) as typeof fetch
    const executor = new GoogleApiExecutor({ fetchImpl })

    const page = await executor.execute(execution({ action: 'search_mail', query: 'after:2020/01/01',
      sourceId: GOOGLE_GMAIL_SOURCE, pageToken: '1111' })) as any

    expect(new URL(calls[0]!).searchParams.get('pageToken')).toBe('1111')
    expect(page.nextPages).toEqual([{ sourceId: GOOGLE_GMAIL_SOURCE, pageToken: '2222' }])
    const first = await executor.execute(execution({ action: 'search_mail', query: 'after:2020/01/01' })) as any
    expect(first.nextPages).toEqual([{ sourceId: GOOGLE_GMAIL_SOURCE, pageToken: '2222' }])
    // A waiting read never pages, and a cursor names this mailbox or nothing.
    const waiting = await executor.execute(execution({ action: 'waiting' })) as any
    expect(waiting).not.toHaveProperty('nextPages')
    await expect(executor.execute(execution({ action: 'search_mail', query: 'x', sourceId: 'google:drive', pageToken: '1' })))
      .rejects.toThrow('not_allowed')
  })

  it('reads an HTML-only Gmail body instead of returning only its search snippet', async () => {
    const fetchImpl = vi.fn(async () => response({ messages: [{
      id: 'message-html',
      snippet: 'Your budget reached the preview threshold',
      payload: {
        mimeType: 'multipart/alternative',
        headers: [
          { name: 'From', value: 'Alerts <alerts@example.test>' },
          { name: 'Subject', value: 'Budget alert' },
          { name: 'Date', value: 'Sat, 31 Oct 2026 08:00:00 +0700' }
        ],
        parts: [{ mimeType: 'text/html', body: { data: Buffer.from(
          '<html><style>.hidden{display:none}</style><body><p>Project Atlas reached <b>$200</b>.</p><div>Review the usage by team.</div></body></html>'
        ).toString('base64url') } }]
      }
    }] })) as typeof fetch
    const executor = new GoogleApiExecutor({ fetchImpl })

    const result = await executor.execute(execution({ action: 'read_thread', sourceId: GOOGLE_GMAIL_SOURCE,
      threadId: 'thread-html' })) as any

    expect(result.messages[0].text).toBe('Project Atlas reached $200.\nReview the usage by team.')
    expect(result.messages[0].snippet).toBe('Your budget reached the preview threshold')
    expect(fetchImpl).toHaveBeenCalledWith(expect.stringContaining('/threads/thread-html?format=full'), expect.anything())
  })

  it('mirrors Drive sort and modifiedAfter in the provider query', async () => {
    const calls: Array<{ url: string; init: RequestInit }> = []
    const executor = new GoogleApiExecutor({ fetchImpl: (async (url, init) => {
      calls.push({ url: String(url), init: init! })
      return response({ files: [{ id: 'file-1', name: 'Budget', mimeType: 'application/pdf', viewedByMeTime: '2026-10-19T10:00:00Z' }] })
    }) as typeof fetch })

    const result = await executor.execute(execution({
      action: 'search_drive', query: 'budget', sort: 'viewed', modifiedAfter: '2026-01-01'
    })) as any

    const params = new URL(calls[0]!.url).searchParams
    expect(params.get('orderBy')).toBe('viewedByMeTime desc')
    expect(params.get('q')).toBe(
      "trashed = false and fullText contains 'budget' and modifiedTime > '2026-01-01T00:00:00.000Z'"
    )
    expect(result.files[0]).toMatchObject({ fileId: 'file-1', viewedAt: '2026-10-19T10:00:00Z' })
  })

  it('exports Docs, Sheets and Slides, and declines PDF and Word honestly', async () => {
    for (const [mimeType, exportType] of [
      ['application/vnd.google-apps.document', 'text/plain'],
      ['application/vnd.google-apps.presentation', 'text/plain'],
      ['application/vnd.google-apps.spreadsheet', 'text/csv']
    ] as const) {
      const calls: string[] = []
      const executor = new GoogleApiExecutor({ fetchImpl: (async url => {
        calls.push(String(url))
        return String(url).includes('/export')
          ? new Response('Synthetic contents')
          : response({ id: 'file-1', name: 'File', mimeType })
      }) as typeof fetch })

      const result = await executor.execute(execution({ action: 'read_file', sourceId: 'google:drive', fileId: 'file-1' })) as any

      expect(result.content).toBe('Synthetic contents')
      expect(result.contentUnavailable).toBeUndefined()
      expect(new URL(calls[1]!).searchParams.get('mimeType')).toBe(exportType)
      expect(result.contentNote).toBe(exportType === 'text/csv' ? 'First sheet only (CSV export).' : undefined)
    }

    const calls: string[] = []
    const executor = new GoogleApiExecutor({ fetchImpl: (async url => {
      calls.push(String(url))
      return response({ id: 'file-2', name: 'Contract', mimeType: 'application/pdf' })
    }) as typeof fetch })

    const result = await executor.execute(execution({ action: 'read_file', sourceId: 'google:drive', fileId: 'file-2' })) as any

    expect(result).toMatchObject({ contentUnavailable: 'unsupported_type', mimeType: 'application/pdf' })
    expect(result.content).toBeUndefined()
    expect(result.contentNote).toContain('PDF and Word files are not supported yet')
    expect(calls).toHaveLength(1)
  })

  it('builds a Gmail send payload only for the fixed mailbox source', async () => {
    const calls: Array<{ url: string; init: RequestInit }> = []
    const executor = new GoogleApiExecutor({ fetchImpl: (async (url, init) => {
      calls.push({ url: String(url), init: init! })
      return response({ id: 'message-2', threadId: 'thread-1' })
    }) as typeof fetch })
    const request: Extract<MatrixGoogleToolRequest, { action: 'send_email' }> = {
      action: 'send_email', sourceId: GOOGLE_GMAIL_SOURCE, to: ['lan@example.test'],
      subject: 'Re: Quote', body: 'Approved.', threadId: 'thread-1', inReplyTo: '<message-1@example.test>',
      operationId: '70000000-0000-4000-8000-000000000007' }

    await expect(executor.execute(execution({ ...request, sourceId: 'other-account' }))).rejects.toThrow('not_allowed')
    expect(calls).toHaveLength(0)
    await expect(executor.execute(execution(request))).resolves.toEqual({ done: true, messageId: 'message-2', threadId: 'thread-1' })

    // Gmail's media-upload endpoint (a ~5 MB limit applies to the JSON one), with the thread kept by a metadata part.
    expect(calls[0]!.url).toBe('https://gmail.googleapis.com/upload/gmail/v1/users/me/messages/send?uploadType=multipart')
    expect(calls[0]!.init.method).toBe('POST')
    const sent = uploaded(new URL(calls[0]!.url), calls[0]!.init)
    const mail = decodeMime(sent.mime)
    expect(sent.metadata).toEqual({ threadId: 'thread-1' })
    expect(mail.headers.to).toBe('lan@example.test')
    expect(decodeWords(mail.headers.subject!)).toBe('Re: Quote')
    expect(mail.headers['in-reply-to']).toBe('<message-1@example.test>')
    expect(mail.text).toBe('Approved.')
    expect(Buffer.from(String(calls[0]!.init.body)).toString('latin1')).not.toContain(request.operationId)
  })

  it('builds Calendar create and update bodies only from their source-bound action shapes', async () => {
    const calls: Array<{ url: string; init: RequestInit }> = []
    const executor = new GoogleApiExecutor({ fetchImpl: (async (url, init) => {
      calls.push({ url: String(url), init: init! })
      const body = JSON.parse(String(init?.body))
      return response({ id: calls.length === 1 ? 'created-1' : 'event-1', summary: body.summary,
        start: body.start, end: body.end })
    }) as typeof fetch })
    const sourceId = calendarSource('primary@example.test')
    const common = { sourceId, title: 'Review', start: '2026-10-20T10:00:00+07:00',
      end: '2026-10-20T10:30:00+07:00', location: 'Room 1', description: 'Draft review' }

    await executor.execute(execution({ action: 'create_event', ...common }))
    await executor.execute(execution({ action: 'update_event', ...common, eventId: 'event-1' }))

    expect(calls.map(call => call.init.method)).toEqual(['POST', 'PATCH'])
    expect(calls[0]!.url.endsWith('/calendars/primary%40example.test/events')).toBe(true)
    expect(calls[1]!.url.endsWith('/calendars/primary%40example.test/events/event-1')).toBe(true)
    expect(JSON.parse(String(calls[0]!.init.body))).toEqual({ summary: 'Review',
      start: { dateTime: common.start }, end: { dateTime: common.end }, location: 'Room 1', description: 'Draft review' })
    await expect(executor.execute(execution({ action: 'create_event', ...common, sourceId: 'google:calendar:not-base64!' })))
      .rejects.toThrow('invalid_input')
  })

  it('maps Google authentication, permission, throttling and refresh-visible failures to closed codes', async () => {
    for (const [status, code] of [[401, 'reconnect'], [403, 'denied'], [429, 'busy'], [503, 'unavailable']] as const) {
      const executor = new GoogleApiExecutor({ fetchImpl: (async () => response({ error: { message: `secret ${ACCESS}` } }, status)) as typeof fetch })
      await expect(executor.execute(execution({ action: 'search_mail', query: 'x' }))).rejects.toThrow(code)
    }
  })
})

const MODIFY = 'https://www.googleapis.com/auth/gmail.modify'
const b64 = (value: string | Buffer) => Buffer.from(value).toString('base64url')
const PDF = Buffer.from('%PDF-1.4 canary')

/** A fake Gmail with real labels and one message carrying a PDF; every mutating call is recorded. */
function mailbox() {
  const calls: Array<{ method: string; path: string; body: any }> = []
  const message = {
    id: 'm1', threadId: 't1', labelIds: ['INBOX', 'UNREAD'], snippet: 'Invoice',
    payload: {
      mimeType: 'multipart/mixed',
      headers: [{ name: 'From', value: 'Lan <lan@example.com>' }, { name: 'Subject', value: 'Invoice' }, { name: 'Message-ID', value: '<a@m.test>' }, { name: 'X-Trace', value: 'one' }],
      parts: [
        { mimeType: 'text/plain', body: { data: b64('x'.repeat(30_000) + 'END') } },
        { mimeType: 'application/pdf', filename: 'invoice.pdf', body: { attachmentId: 'ATT-1', size: PDF.length } }
      ]
    }
  }
  const fetchImpl = vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
    const target = new URL(String(url))
    const isUpload = target.pathname.startsWith(UPLOAD_PREFIX)
    const path = isUpload ? target.pathname.slice(UPLOAD_PREFIX.length) : target.pathname.replace('/gmail/v1/users/me/', '')
    const method = init?.method ?? 'GET'
    const body = isUpload ? uploaded(target, init!).body : typeof init?.body === 'string' ? JSON.parse(init.body) : undefined
    if (method !== 'GET') calls.push({ method, path, body })
    if (method === 'GET' && path === 'messages/m1') return response(message)
    if (method === 'GET' && path === 'messages/m1/attachments/ATT-1') return response({ size: PDF.length, data: b64(PDF) })
    if (method === 'GET' && path === 'labels') return response({ labels: [{ id: 'Label_7', name: 'Receipts', type: 'user' }] })
    if (method === 'POST' && path === 'drafts') return response({ id: 'd1', message: { id: 'dm1', threadId: 'new' } })
    return method === 'GET' ? response({}, 404) : response({ id: path.split('/')[1] })
  }) as typeof fetch
  return { calls, executor: new GoogleApiExecutor({ fetchImpl }) }
}

const withScopes = (request: MatrixGoogleToolRequest, granted: string[]) =>
  ({ ...execution(request), access: { accessToken: ACCESS, expiresAt: Date.now() + 60_000, scopes: granted } })

describe('mailbox control on the controller', () => {
  it('answers scope_missing, with a hint, when the grant lacks gmail.modify, and calls nothing', async () => {
    const { executor, calls } = mailbox()
    const fetchImpl = vi.fn()
    const refused = new GoogleApiExecutor({ fetchImpl: fetchImpl as unknown as typeof fetch })

    for (const request of [
      { action: 'mailbox', sourceId: GOOGLE_GMAIL_SOURCE, operation: 'archive', threadId: 't1' },
      { action: 'create_label', sourceId: GOOGLE_GMAIL_SOURCE, name: 'Work' },
      { action: 'create_draft', sourceId: GOOGLE_GMAIL_SOURCE, to: [], subject: 'x', body: 'y' }
    ] as MatrixGoogleToolRequest[]) {
      const result = await refused.execute(execution(request)) as any
      expect(result.error).toBe('scope_missing')
      expect(result.hint).toContain('reconnected')
    }

    expect(fetchImpl).not.toHaveBeenCalled()
    expect(calls).toEqual([])
    // Reading is unaffected.
    expect((await executor.execute(execution({ action: 'read_message', sourceId: GOOGLE_GMAIL_SOURCE, messageId: 'm1' })) as any).subject).toBe('Invoice')
  })

  it('archives, labels by name, trashes and drafts through the same Gmail calls as the Mac', async () => {
    const { executor, calls } = mailbox()
    const run = (request: Record<string, unknown>) => executor.execute(withScopes({ sourceId: GOOGLE_GMAIL_SOURCE, ...request } as MatrixGoogleToolRequest, [...scopes, MODIFY])) as Promise<any>

    expect(await run({ action: 'mailbox', operation: 'archive', threadId: 't1' })).toMatchObject({ done: true, target: 'thread', id: 't1' })
    await run({ action: 'mailbox', operation: 'add_labels', messageId: 'm1', labels: ['receipts'] })
    await run({ action: 'mailbox', operation: 'trash', messageId: 'm1' })
    expect(await run({ action: 'create_draft', to: ['lan@example.com'], subject: 'Hi', body: 'Body' })).toMatchObject({ done: true, sent: false, draftId: 'd1' })

    expect(calls.map(call => `${call.method} ${call.path}`)).toEqual([
      'POST threads/t1/modify', 'POST messages/m1/modify', 'POST messages/m1/trash', 'POST drafts'
    ])
    expect(calls[0]!.body).toEqual({ removeLabelIds: ['INBOX'] })
    expect(calls[1]!.body).toEqual({ addLabelIds: ['Label_7'] })
    await expect(run({ action: 'mailbox', operation: 'add_labels', messageId: 'm1', labels: ['Nope'] })).resolves.toMatchObject({ error: 'label_not_found' })
  })

  it('reads a message with every header, a continuation, and its attachments', async () => {
    const { executor } = mailbox()
    const read = (offset?: number) => executor.execute(execution({ action: 'read_message', sourceId: GOOGLE_GMAIL_SOURCE, messageId: 'm1', ...(offset ? { offset } : {}) })) as Promise<any>

    const first = await read()
    expect(first.headers.map((header: any) => header.name)).toContain('X-Trace')
    expect(first).toMatchObject({ truncated: true, nextOffset: 20_000, textLength: 30_003, attachments: [{ attachmentId: 'ATT-1', filename: 'invoice.pdf' }] })
    expect(first.text).toHaveLength(20_000)
    expect((await read(20_000)).text.endsWith('END')).toBe(true)
  })

  it('fetches an attachment as bytes only for the message that owns it', async () => {
    const { executor } = mailbox()
    const get = (attachmentId: string) => executor.attachment(execution({ action: 'download_attachment', sourceId: GOOGLE_GMAIL_SOURCE, messageId: 'm1', attachmentId }))

    const file = await get('ATT-1')
    expect(file).toMatchObject({ filename: 'invoice.pdf', mimeType: 'application/pdf' })
    expect(file.bytes.equals(PDF)).toBe(true)
    await expect(get('ATT-ELSEWHERE')).rejects.toThrow('not_found')
    // The JSON executor path never carries attachment bytes.
    await expect(executor.execute(execution({ action: 'download_attachment', sourceId: GOOGLE_GMAIL_SOURCE, messageId: 'm1', attachmentId: 'ATT-1' }))).rejects.toThrow('invalid_input')
  })

  it('says when a thread read left messages out or cut a body, and how to read them', async () => {
    const thread = { id: 't1', messages: Array.from({ length: 23 }, (_, index) => ({
      id: `m${index}`, snippet: `s${index}`, payload: { mimeType: 'text/plain',
        headers: [{ name: 'From', value: 'lan@example.com' }, { name: 'Date', value: `d${index}` }],
        body: { data: b64(index === 22 ? 'y'.repeat(25_000) : 'short') } } })) }
    const executor = new GoogleApiExecutor({ fetchImpl: (async () => response(thread)) as typeof fetch })
    const read = await executor.execute(execution({ action: 'read_thread', sourceId: GOOGLE_GMAIL_SOURCE, threadId: 't1' })) as any

    expect(read.truncated).toBe(true)
    expect(read.messages).toHaveLength(20)
    expect(read.olderMessages.map((message: any) => message.id)).toEqual(['m0', 'm1', 'm2'])
    expect(read.messages.at(-1)).toMatchObject({ truncated: true, textLength: 25_000 })
    expect(read.hint).toContain('read_message')
  })

  it('reports whether the grant can manage mail in status', async () => {
    const fetchImpl = (async (url: string | URL | Request) => String(url).includes('calendarList')
      ? response({ items: [] }) : response({ emailAddress: 'minh@example.com' })) as typeof fetch
    const executor = new GoogleApiExecutor({ fetchImpl })

    expect(((await executor.execute(execution({ action: 'status' }))) as any).accounts[0].manage).toBe(false)
    expect(((await executor.execute(withScopes({ action: 'status' }, [...scopes, MODIFY]))) as any).accounts[0].manage).toBe(true)
  })
})

const OWNER = 'minh@example.com'

/** A fake Gmail for outgoing mail: the account profile, one message with a PDF and an inline logo, and every send/draft recorded. */
function outgoing(size = PDF.length, sendAs: () => Array<Record<string, unknown>> = () => [{ sendAsEmail: OWNER, isPrimary: true }], headers?: Array<{ name: string; value: string }>, refuseSendAs = false) {
  const calls: Array<{ method: string; path: string; body: any }> = []
  const reads: string[] = []
  const message = {
    id: 'm1', threadId: 't1',
    payload: {
      mimeType: 'multipart/mixed',
      headers: headers ?? [
        { name: 'From', value: 'Lan <lan@example.com>' }, { name: 'Reply-To', value: 'desk@example.com' },
        { name: 'To', value: `${OWNER}, Binh <binh@example.com>` }, { name: 'Cc', value: 'BINH@example.com, boss@example.com' },
        { name: 'Subject', value: 'Invoice' }, { name: 'Message-ID', value: '<a@m.test>' }, { name: 'Date', value: 'Fri, 07 Nov 2026' }
      ],
      parts: [
        { mimeType: 'text/plain', body: { data: b64('Please pay.') } },
        { mimeType: 'application/pdf', filename: 'invoice.pdf', body: { attachmentId: 'ATT-1', size } },
        { mimeType: 'image/png', filename: 'logo.png', headers: [{ name: 'Content-Disposition', value: 'inline' }], body: { attachmentId: 'ATT-LOGO', size: 5 } }
      ]
    }
  }
  const fetchImpl = vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
    const target = new URL(String(url))
    const isUpload = target.pathname.startsWith(UPLOAD_PREFIX)
    const path = isUpload ? target.pathname.slice(UPLOAD_PREFIX.length) : target.pathname.replace('/gmail/v1/users/me/', '')
    const method = init?.method ?? 'GET'
    if (method !== 'GET') {
      // Nothing may be written through the ordinary JSON endpoints: only the media-upload ones.
      if (!isUpload) throw new Error(`a write must be a media upload, not ${method} ${target.pathname}`)
      const write = uploaded(target, init!)
      calls.push({ method, path, body: write.body, uploadType: write.uploadType, metadata: write.metadata, mime: write.mime } as any)
      return response(path.startsWith('drafts') ? { id: 'd1', message: { id: 'dm1', threadId: 'new' } } : { id: 'sent-1', threadId: (write.body as any).threadId ?? 'sent-thread' })
    }
    reads.push(`${path}${target.search}`)
    if (path === 'profile') return response({ emailAddress: OWNER })
    if (path === 'settings/sendAs') return refuseSendAs ? response({ error: { message: 'no' } }, 403) : response({ sendAs: sendAs() })
    if (path === 'messages/m1') return response(message)
    if (path === 'messages/m1/attachments/ATT-1') return response({ size: PDF.length, data: b64(PDF) })
    return response({}, 404)
  }) as typeof fetch
  return { calls, reads, executor: new GoogleApiExecutor({ fetchImpl }), fetchImpl }
}

const mailRequest = (fields: Record<string, unknown>) =>
  ({ action: 'send_email', sourceId: GOOGLE_GMAIL_SOURCE, to: [], subject: '', body: 'Hello', ...fields }) as MatrixGoogleToolRequest

describe('outgoing mail on the controller', () => {
  it('sends Cc and Bcc, once each, with an encoded subject and a base64 body (not the old raw 8bit text)', async () => {
    const { executor, calls } = outgoing()
    const result = await executor.execute(execution(mailRequest({ to: ['a@example.com'], cc: ['b@example.com'], bcc: ['c@example.com', 'a@example.com'], subject: 'Cập nhật', body: 'Xin chào' })))

    expect(result).toEqual({ done: true, messageId: 'sent-1', threadId: 'sent-thread' })
    const mail = decodeRaw(calls[0]!.body.raw)
    expect([mail.headers.to, mail.headers.cc, mail.headers.bcc]).toEqual(['a@example.com', 'b@example.com', 'c@example.com'])
    expect(decodeWords(mail.headers.subject!)).toBe('Cập nhật')
    expect(mail.text).toBe('Xin chào')
    expect(mail.headers.from).toBeUndefined()
  })

  it('replies to Reply-To, answers all except the owner, and stays in the thread', async () => {
    const { executor, calls, reads } = outgoing()
    await executor.execute(execution(mailRequest({ reply: { messageId: 'm1', all: true }, body: 'Paid.' })))

    const sent = calls[0]!.body
    const mail = decodeRaw(sent.raw)
    expect(sent.threadId).toBe('t1')
    expect(mail.headers.to).toBe('desk@example.com')
    expect(mail.headers.cc).toBe('binh@example.com, boss@example.com')
    expect(decodeWords(mail.headers.subject!)).toBe('Re: Invoice')
    expect(mail.headers['in-reply-to']).toBe('<a@m.test>')
    expect(reads).toContain('profile')
  })

  it('previews the resolved reply or forward and hashes attachment bytes without sending', async () => {
    const { executor, calls, reads } = outgoing()
    const reply = await executor.preview!(execution(mailRequest({ reply: { messageId: 'm1', all: true } }))) as any
    const forward = await executor.preview!(execution(mailRequest({ to: ['x@example.com'], forward: { messageId: 'm1' } }))) as any

    expect(reply).toMatchObject({ to: ['desk@example.com'], cc: ['binh@example.com', 'boss@example.com'], subject: 'Re: Invoice', threadId: 't1' })
    expect(forward).toMatchObject({ to: ['x@example.com'], subject: 'Fwd: Invoice', attachments: [{ filename: 'invoice.pdf', size: PDF.length }] })
    expect(forward.forwarded.quotePreview).toContain('Please pay.')
    expect(calls).toEqual([])
    expect(reads.some(path => path.includes('/attachments/'))).toBe(true)
  })

  it.each(['send_email', 'create_draft', 'update_draft'])('checks the exact preview before writing %s', async action => {
    const { executor, calls } = outgoing()
    const request = mailRequest({ action, to: ['a@example.com'], subject: 'Reviewed', body: 'Original',
      ...(action === 'update_draft' ? { draftId: 'd7' } : {}) })
    const input = withScopes(request, [...scopes, MODIFY])
    const draft = await executor.preview(input)
    const check = vi.fn(async () => {})

    await expect(executor.executeConfirmed(input, { ...draft, body: 'Changed' }, check))
      .rejects.toThrow('confirmation_changed')
    expect(check).not.toHaveBeenCalled()
    expect(calls).toEqual([])

    await expect(executor.executeConfirmed(input, draft, check)).resolves.toMatchObject({ done: true })
    expect(check).toHaveBeenCalledOnce()
    expect(calls.map(call => [call.method, call.path])).toEqual([
      action === 'send_email' ? ['POST', 'messages/send'] :
        action === 'create_draft' ? ['POST', 'drafts'] : ['PUT', 'drafts/d7'],
    ])
  })

  it('forwards with the original file attached, byte for byte, and without it when asked', async () => {
    const { executor, calls } = outgoing()
    await executor.execute(execution(mailRequest({ to: ['x@example.com'], body: 'FYI', forward: { messageId: 'm1' } })))
    await executor.execute(execution(mailRequest({ to: ['x@example.com'], body: 'FYI', forward: { messageId: 'm1', attachments: false } })))

    const withFile = decodeRaw(calls[0]!.body.raw)
    expect(withFile.files.map(file => file.params.filename)).toEqual(['invoice.pdf'])
    expect(withFile.files[0]!.bytes!.equals(PDF)).toBe(true)
    expect(withFile.text).toContain('---------- Forwarded message ---------')
    expect(decodeRaw(calls[1]!.body.raw).files).toEqual([])
  })

  it('attaches the agent’s files, refuses an oversized message with a typed answer, and sends nothing', async () => {
    const { executor, calls } = outgoing()
    const file = (bytes: Buffer, filename = 'tệp.bin') => ({ filename, data: bytes.toString('base64') })
    const bytes = Buffer.from(Array.from({ length: 3000 }, (_, index) => index % 256))

    await executor.execute(execution(mailRequest({ to: ['a@example.com'], subject: 'Files', attachments: [file(bytes)] })))
    const mail = decodeRaw(calls[0]!.body.raw)
    expect(mail.files[0]!.params.filename).toBe('tệp.bin')
    expect(mail.files[0]!.bytes!.equals(bytes)).toBe(true)

    const refused = await executor.execute(execution(mailRequest({ to: ['a@example.com'], subject: 'Big', attachments: [file(Buffer.alloc(20 * 1024 * 1024, 1))] }))) as any
    expect(refused).toMatchObject({ error: 'message_too_large' })
    expect(refused.hint).toContain('25 MB')
    expect(calls).toHaveLength(1)
  })

  it('refuses a header-injecting address with a typed answer and sends nothing', async () => {
    const { executor, calls } = outgoing()
    const refused = await executor.execute(execution(mailRequest({ to: ['a@example.com'], cc: ['b@example.com\r\nBcc: spy@example.com'], subject: 'x' }))) as any

    expect(refused.error).toBe('invalid_input')
    expect(calls).toEqual([])
  })

  it('saves reply drafts with attachments, and still needs gmail.modify', async () => {
    const { executor, calls } = outgoing()
    const draft = mailRequest({ action: 'create_draft', cc: ['c@example.com'], reply: { messageId: 'm1' }, attachments: [{ filename: 'n.txt', data: Buffer.from('note').toString('base64') }] })

    expect(await executor.execute(execution(draft))).toMatchObject({ error: 'scope_missing' })
    expect(calls).toEqual([])
    const saved = await executor.execute(withScopes(draft, [...scopes, MODIFY])) as any

    expect(saved).toMatchObject({ done: true, sent: false, draftId: 'd1', attachments: ['n.txt'] })
    const mail = decodeRaw(calls[0]!.body.message.raw)
    expect(calls[0]!.body.message.threadId).toBe('t1')
    expect(mail.headers.to).toBe('desk@example.com')
    expect(mail.headers.cc).toBe('c@example.com')
    expect(mail.files[0]!.bytes!.toString()).toBe('note')
  })
})

describe('outgoing mail transport and the owner’s aliases on the controller', () => {
  const ALIAS = 'minh.work@example.com'
  const aliases = () => [{ sendAsEmail: OWNER, isPrimary: true, verificationStatus: 'accepted' }, { sendAsEmail: ALIAS, verificationStatus: 'accepted' }]

  it('sends a small message as a media upload, a threaded reply as a multipart upload, and never as JSON `raw`', async () => {
    const { executor, calls, fetchImpl } = outgoing()
    await executor.execute(execution(mailRequest({ to: ['a@example.com'], subject: 'Hi' })))
    await executor.execute(execution(mailRequest({ reply: { messageId: 'm1' }, body: 'Paid.' })))

    expect(calls.map(call => [call.method, call.path, (call as any).uploadType, (call as any).metadata])).toEqual([
      ['POST', 'messages/send', 'media', undefined],
      ['POST', 'messages/send', 'multipart', { threadId: 't1' }]
    ])
    const urls = vi.mocked(fetchImpl).mock.calls.map(([url]) => String(url)).filter(url => url.includes('messages/send'))
    expect(urls).toEqual([
      'https://gmail.googleapis.com/upload/gmail/v1/users/me/messages/send?uploadType=media',
      'https://gmail.googleapis.com/upload/gmail/v1/users/me/messages/send?uploadType=multipart'
    ])
    const headers = vi.mocked(fetchImpl).mock.calls.filter(([url]) => String(url).includes('messages/send')).map(([, init]) => new Headers(init!.headers).get('content-type'))
    expect(headers[0]).toBe('message/rfc822')
    expect(headers[1]).toMatch(/^multipart\/related; boundary=/)
  })

  it('sends a 17 MB attachment whole (the JSON endpoint stops near 5 MB) and creates and updates drafts by upload', async () => {
    const { executor, calls } = outgoing()
    const big = Buffer.from(Array.from({ length: 17 * 1024 * 1024 }, (_unused, index) => (index * 7) % 253))

    await executor.execute(execution(mailRequest({ to: ['a@example.com'], subject: 'Big', attachments: [{ filename: 'big.bin', data: big.toString('base64') }] })))
    expect(decodeMime((calls[0] as any).mime).files[0]!.bytes!.equals(big)).toBe(true)

    const draft = (fields: Record<string, unknown>) => executor.execute(withScopes(mailRequest({ to: ['a@example.com'], subject: 'S', ...fields }), [...scopes, MODIFY]))
    await draft({ action: 'create_draft' })
    await draft({ action: 'update_draft', draftId: 'd7', body: 'v2' })
    expect(calls.slice(1).map(call => [call.method, call.path, (call as any).uploadType, (call as any).metadata])).toEqual([
      ['POST', 'drafts', 'media', undefined],
      ['PUT', 'drafts/d7', 'multipart', { id: 'd7' }]
    ])
  })

  const replyAll = (executor: GoogleApiExecutor) =>
    executor.execute(execution(mailRequest({ reply: { messageId: 'm1', all: true }, body: 'ok' })))

  it('replies to the original recipients when the owner wrote it from a send-as alias, with no Delivered-To', async () => {
    const { executor, calls } = outgoing(PDF.length, aliases, [
      { name: 'From', value: `Minh <${ALIAS}>` }, { name: 'To', value: 'lan@example.com, binh@example.com' },
      { name: 'Subject', value: 'Plan' }, { name: 'Message-ID', value: '<a@m.test>' }
    ])
    await replyAll(executor)

    const mail = decodeRaw(calls[0]!.body.raw)
    expect(mail.headers.to).toBe('lan@example.com, binh@example.com')
    expect(mail.headers.cc).toBeUndefined()
  })

  it('leaves the owner’s other alias out of a reply-all, and asks Gmail for the aliases once', async () => {
    const { executor, calls, reads } = outgoing(PDF.length, aliases, [
      { name: 'From', value: 'Lan <lan@example.com>' }, { name: 'To', value: `${OWNER}, ${ALIAS}` },
      { name: 'Cc', value: 'Boss@example.com' }, { name: 'Subject', value: 'Plan' }, { name: 'Message-ID', value: '<a@m.test>' }
    ])
    await replyAll(executor)
    await replyAll(executor)

    for (const call of calls) {
      const mail = decodeRaw(call.body.raw)
      expect([mail.headers.to, mail.headers.cc]).toEqual(['lan@example.com', 'Boss@example.com'])
    }

    expect(reads.filter(path => path === 'settings/sendAs')).toHaveLength(1)
  })

  it('falls back on the primary address and Delivered-To when Gmail refuses the alias list, and does not remember the refusal', async () => {
    const { executor, calls, reads } = outgoing(PDF.length, aliases, [
      { name: 'From', value: 'Lan <lan@example.com>' }, { name: 'To', value: `${OWNER}, ${ALIAS}` }, { name: 'Delivered-To', value: ALIAS },
      { name: 'Subject', value: 'Plan' }, { name: 'Message-ID', value: '<a@m.test>' }
    ], true)
    await replyAll(executor)
    await replyAll(executor)

    expect(decodeRaw(calls[0]!.body.raw).headers.cc).toBeUndefined()
    expect(reads.filter(path => path === 'settings/sendAs')).toHaveLength(2)
  })
})

describe('calendar boundaries', () => {
  it('uses the owner zone rather than the controller host zone', () => {
    expect(googleAgendaRange('today', new Date('2026-10-20T03:00:00Z'), 'Asia/Ho_Chi_Minh')).toEqual({
      start: '2026-10-19T17:00:00.000Z', end: '2026-10-20T17:00:00.000Z'
    })
  })

  it('reads forward a week and back as far as a year in the same owner zone', () => {
    const now = new Date('2026-10-20T03:00:00Z')

    expect(googleAgendaRange('next_7d', now, 'Asia/Ho_Chi_Minh')).toEqual({
      start: '2026-10-19T17:00:00.000Z', end: '2026-10-26T17:00:00.000Z'
    })
    expect(googleAgendaRange('past_30d', now, 'Asia/Ho_Chi_Minh')).toEqual({
      start: '2026-09-19T17:00:00.000Z', end: '2026-10-20T17:00:00.000Z'
    })
    expect(googleAgendaRange('past_365d', now, 'Asia/Ho_Chi_Minh')).toEqual({
      start: '2025-10-19T17:00:00.000Z', end: '2026-10-20T17:00:00.000Z'
    })
  })
})

describe('P0-GG2 & P0-GG3: bounded concurrency, transient GET retry, 401 refresh-once, and per-calendar fault isolation', () => {
  it('bounds mailSearch thread metadata fetches to concurrency=5 while preserving thread order', async () => {
    let active = 0
    let maxActive = 0
    const fetchImpl = vi.fn(async (url: string | URL | Request) => {
      const target = String(url)
      if (target.includes('/threads?')) {
        return response({ threads: Array.from({ length: 15 }, (_, index) => ({ id: `thread-${index}` })) })
      }
      active += 1
      maxActive = Math.max(maxActive, active)
      await new Promise(resolve => setTimeout(resolve, 15))
      active -= 1
      const id = target.split('/threads/')[1]!.split('?')[0]!
      return response({
        messages: [{ id: `msg-${id}`, snippet: `snip-${id}`, payload: { headers: [{ name: 'Subject', value: `Subj ${id}` }] } }]
      })
    }) as typeof fetch

    const executor = new GoogleApiExecutor({ fetchImpl, concurrency: 5 })
    const result = await executor.execute(execution({ action: 'search_mail', query: 'in:inbox' })) as any

    expect(result.threads).toHaveLength(15)
    expect(result.threads.map((t: any) => t.threadId)).toEqual(Array.from({ length: 15 }, (_, i) => `thread-${i}`))
    expect(maxActive).toBeGreaterThan(1)
    expect(maxActive).toBeLessThanOrEqual(5)
  })

  it('retries transient 429/503 idempotent GET reads respecting Retry-After and NEVER retries POST/PATCH writes', async () => {
    const delays: number[] = []
    let getAttempts = 0
    const getFetch = vi.fn(async (url: string | URL | Request) => {
      if (String(url).includes('/threads?')) {
        getAttempts += 1
        if (getAttempts === 1) {
          return new Response(JSON.stringify({ error: 'rate' }), { status: 429, headers: { 'retry-after': '1' } })
        }
        if (getAttempts === 2) {
          return new Response(JSON.stringify({ error: 'down' }), { status: 503 })
        }
        return response({ threads: [] })
      }
      return response({})
    }) as typeof fetch

    const readExecutor = new GoogleApiExecutor({
      fetchImpl: getFetch,
      retryBaseDelayMs: 100,
      maxTotalRetryDelayMs: 4_000,
      random: () => 0,
      sleep: async (ms) => { delays.push(ms) },
    })

    const searchRes = await readExecutor.execute(execution({ action: 'search_mail', query: 'x' })) as any
    expect(searchRes).toEqual({ threads: [] })
    expect(getAttempts).toBe(3)
    expect(delays).toEqual([1_000, 200])

    // Fails fast when Retry-After exceeds remaining budget (propagating real Retry-After seconds).
    const fastFailDelays: number[] = []
    const retryAfterFetch = vi.fn(async () => new Response('{}', { status: 429, headers: { 'retry-after': '42' } })) as typeof fetch
    const fastFailExecutor = new GoogleApiExecutor({
      fetchImpl: retryAfterFetch,
      maxTotalRetryDelayMs: 4_000,
      sleep: async (ms) => { fastFailDelays.push(ms) },
    })
    await expect(fastFailExecutor.execute(execution({ action: 'search_mail', query: 'x' }))).rejects.toMatchObject({
      message: 'busy',
      retryAfterSeconds: 42,
    })
    expect(retryAfterFetch).toHaveBeenCalledTimes(1)
    expect(fastFailDelays).toEqual([])

    // Non-idempotent writes (POST send_email, POST create_event, PATCH update_event) MUST NEVER retry on 429 or 503!
    for (const status of [429, 503] as const) {
      const writeFetch = vi.fn(async () => new Response('{}', { status })) as typeof fetch
      const writeExecutor = new GoogleApiExecutor({
        fetchImpl: writeFetch,
        sleep: async () => {},
      })
      await expect(writeExecutor.execute(execution({
        action: 'send_email', sourceId: GOOGLE_GMAIL_SOURCE, to: ['a@example.test'], subject: 'Hi', body: 'Hello',
      }))).rejects.toThrow(status === 429 ? 'busy' : 'unavailable')
      expect(writeFetch).toHaveBeenCalledTimes(1)

      vi.mocked(writeFetch).mockClear()
      await expect(writeExecutor.execute(execution({
        action: 'create_event', sourceId: calendarSource('primary@example.test'),
        title: 'Sync', start: '2026-10-20T10:00:00Z', end: '2026-10-20T11:00:00Z',
      }))).rejects.toThrow(status === 429 ? 'busy' : 'unavailable')
      expect(writeFetch).toHaveBeenCalledTimes(1)
    }
  })

  it('evicts cached token on 401 and retries an idempotent GET read ONCE with a fresh token (never loops or retries writes)', async () => {
    const FRESH = 'ya29.FRESH_ACCESS_TOKEN_AFTER_401_0123456789'
    const seenTokens: string[] = []
    const fetchImpl = vi.fn(async (_url: string | URL | Request, init?: RequestInit) => {
      const auth = new Headers(init?.headers).get('authorization') ?? ''
      seenTokens.push(auth)
      if (auth === `Bearer ${ACCESS}`) {
        return response({ error: 'invalid_token' }, 401)
      }
      return response({ threads: [] })
    }) as typeof fetch

    const onUnauthorized = vi.fn(async (stale: string) => {
      expect(stale).toBe(ACCESS)
      return { accessToken: FRESH, expiresAt: Date.now() + 3_600_000, scopes }
    })

    const executor = new GoogleApiExecutor({ fetchImpl, onUnauthorized })
    const result = await executor.execute(execution({ action: 'search_mail', query: 'x' }))
    expect(result).toEqual({ threads: [] })
    expect(onUnauthorized).toHaveBeenCalledTimes(1)
    expect(seenTokens).toEqual([`Bearer ${ACCESS}`, `Bearer ${FRESH}`])

    // If retry also returns 401 -> fails closed with reconnect (never infinite loops!).
    const always401Fetch = vi.fn(async () => response({ error: 'revoked' }, 401)) as typeof fetch
    const refreshOnce = vi.fn(async () => ({ accessToken: FRESH, expiresAt: Date.now() + 3_600_000, scopes }))
    const failExecutor = new GoogleApiExecutor({ fetchImpl: always401Fetch, onUnauthorized: refreshOnce })
    await expect(failExecutor.execute(execution({ action: 'search_mail', query: 'x' }))).rejects.toThrow('reconnect')
    expect(refreshOnce).toHaveBeenCalledTimes(1)
    expect(always401Fetch).toHaveBeenCalledTimes(2)

    // Write hitting 401 NEVER retries the write even when onUnauthorized is supplied!
    const write401Fetch = vi.fn(async () => response({ error: 'revoked' }, 401)) as typeof fetch
    const writeRefresh = vi.fn(async () => ({ accessToken: FRESH, expiresAt: Date.now() + 3_600_000, scopes }))
    const writeExecutor = new GoogleApiExecutor({ fetchImpl: write401Fetch, onUnauthorized: writeRefresh })
    await expect(writeExecutor.execute(execution({
      action: 'create_event', sourceId: calendarSource('primary@example.test'),
      title: 'Sync', start: '2026-10-20T10:00:00Z', end: '2026-10-20T11:00:00Z',
    }))).rejects.toThrow('reconnect')
    expect(write401Fetch).toHaveBeenCalledTimes(1)
    expect(writeRefresh).not.toHaveBeenCalled()
  })

  it('isolates broken secondary calendars in agenda() with partial warning, while failing closed if primary or ALL calendars fail', async () => {
    // 1) Secondary calendar returns 403/404 -> primary events still returned alongside partial: true + calendarErrors!
    const partialFetch = vi.fn(async (url: string | URL | Request) => {
      const target = String(url)
      if (target.includes('/users/me/calendarList')) {
        return response({
          items: [
            { id: 'primary@example.test', summary: 'Primary', primary: true, accessRole: 'owner' },
            { id: 'shared-broken@example.test', summary: 'Shared Broken', primary: false, accessRole: 'reader' },
            { id: 'holiday-gone@example.test', summary: 'Holidays', primary: false, accessRole: 'reader' },
          ],
        })
      }
      if (target.includes('shared-broken')) return response({ error: 'forbidden' }, 403)
      if (target.includes('holiday-gone')) return response({ error: 'missing' }, 404)
      return response({
        items: [{
          id: 'ev-primary', summary: 'Standup',
          start: { dateTime: '2026-10-20T09:00:00+07:00' },
          end: { dateTime: '2026-10-20T09:30:00+07:00' },
        }],
      })
    }) as typeof fetch

    const partialExecutor = new GoogleApiExecutor({ fetchImpl: partialFetch, now: () => new Date('2026-10-20T03:00:00Z'), sleep: async () => {} })
    const partialResult = await partialExecutor.execute(execution({ action: 'agenda', when: 'today' })) as any
    expect(partialResult.partial).toBe(true)
    expect(partialResult.events).toHaveLength(1)
    expect(partialResult.events[0].eventId).toBe('ev-primary')
    expect(partialResult.calendarErrors).toEqual([
      { calendar: 'Shared Broken', sourceId: calendarSource('shared-broken@example.test'), error: 'denied' },
      { calendar: 'Holidays', sourceId: calendarSource('holiday-gone@example.test'), error: 'not_found' },
    ])

    // 2) Primary calendar fails -> MUST fail closed even when secondary succeeds!
    const primaryFailFetch = vi.fn(async (url: string | URL | Request) => {
      const target = String(url)
      if (target.includes('/users/me/calendarList')) {
        return response({
          items: [
            { id: 'primary@example.test', summary: 'Primary', primary: true, accessRole: 'owner' },
            { id: 'secondary@example.test', summary: 'Secondary', primary: false, accessRole: 'reader' },
          ],
        })
      }
      if (target.includes('primary')) return response({ error: 'unavailable' }, 503)
      return response({ items: [] })
    }) as typeof fetch
    const primaryFailExecutor = new GoogleApiExecutor({ fetchImpl: primaryFailFetch, sleep: async () => {} })
    await expect(primaryFailExecutor.execute(execution({ action: 'agenda', when: 'today' }))).rejects.toThrow('unavailable')

    // 3) ALL calendars fail (none marked primary) -> MUST fail closed, NEVER return empty events!
    const allFailFetch = vi.fn(async (url: string | URL | Request) => {
      const target = String(url)
      if (target.includes('/users/me/calendarList')) {
        return response({
          items: [
            { id: 'cal-a@example.test', summary: 'Cal A', primary: false, accessRole: 'reader' },
            { id: 'cal-b@example.test', summary: 'Cal B', primary: false, accessRole: 'reader' },
          ],
        })
      }
      return response({ error: 'forbidden' }, 403)
    }) as typeof fetch
    const allFailExecutor = new GoogleApiExecutor({ fetchImpl: allFailFetch, sleep: async () => {} })
    await expect(allFailExecutor.execute(execution({ action: 'agenda', when: 'today' }))).rejects.toThrow('denied')
  })
})

it.each([true, false])('shares one refresh across staggered fan-out 401s (success=%s)', async success => {
  const fresh = 'ya29.replacement-token-0000000001'
  const refresh = vi.fn(async () => {
    if (!success) throw new Error('refresh_failed')
    return { accessToken: fresh, expiresAt: Date.now() + 60_000, scopes }
  })
  let rejected = 0
  const executor = new GoogleApiExecutor({
    onUnauthorized: refresh,
    fetchImpl: async (url, init) => {
      if (String(url).includes('/threads?')) return response({ threads: Array.from({ length: 5 }, (_, i) => ({ id: String(i) })) })
      if (new Headers(init?.headers).get('authorization') === 'Bearer ' + fresh) return response({ messages: [] })
      await new Promise(resolve => setTimeout(resolve, ++rejected * 4))
      return response({}, 401)
    },
  })
  const result = executor.execute(execution({ action: 'search_mail', query: 'x' }))
  if (success) expect(await result).toHaveProperty('threads.length', 5)
  else await expect(result).rejects.toThrow('refresh_failed')
  expect(rejected).toBe(5)
  expect(refresh).toHaveBeenCalledTimes(1)
})

it('does not turn a secondary reauthorization failure or malformed primary into an empty agenda', async () => {
  for (const malformed of [false, true]) {
    const executor = new GoogleApiExecutor({
      onUnauthorized: async () => { throw new Error('binding_changed') },
      fetchImpl: async url => {
        if (String(url).includes('/calendarList')) return response({ items: [{ id: 'a', primary: true }, { id: 'b' }] })
        if (String(url).includes('/a/events')) return response(malformed ? { error: 'failed' } : { items: [] })
        return response({}, malformed ? 403 : 401)
      },
    })
    await expect(executor.execute(execution({ action: 'agenda', when: 'today' })))
      .rejects.toThrow(malformed ? 'response_invalid' : 'binding_changed')
  }
})

describe('bounded Drive search pagination and coverage proof', () => {
  const driveFile = (id: string) => ({
    id, name: `Doc ${id}`, mimeType: 'text/plain', modifiedTime: '2026-12-31T04:00:00.000Z',
  })

  it('proves coverage across bounded incremental pages without exposing nextPageToken', async () => {
    const urls: URL[] = []
    const longToken = 'drive+' + 'A/B=C?'.repeat(90)
    const pages = [
      { files: Array.from({ length: 20 }, (_, i) => driveFile(`f-${i}`)), nextPageToken: longToken, incompleteSearch: false },
      { files: [], nextPageToken: 'p3', incompleteSearch: false },
      { files: [driveFile('f-20'), driveFile('f-21')], incompleteSearch: false },
    ]
    const executor = new GoogleApiExecutor({ fetchImpl: (async url => {
      urls.push(new URL(String(url)))
      return response(pages[urls.length - 1])
    }) as typeof fetch })

    const result = await executor.execute(execution({
      action: 'search_drive', modifiedAfter: '2026-12-31T03:00:00.000Z',
    })) as any

    expect(urls).toHaveLength(3)
    expect(urls[0]!.searchParams.get('fields')).toBe(
      'nextPageToken,incompleteSearch,files(id,name,mimeType,modifiedTime,viewedByMeTime,size)'
    )
    expect(urls[0]!.searchParams.get('pageToken')).toBeNull()
    expect(urls[1]!.searchParams.get('pageToken')).toBe(longToken)
    expect(urls[2]!.searchParams.get('pageToken')).toBe('p3')
    expect(result.truncated).toBe(false)
    expect(result.files).toHaveLength(22)
    expect(result).not.toHaveProperty('nextPageToken')
    expect(JSON.stringify(result)).not.toContain(longToken)
  })

  it('marks dense, incomplete, omitted-flag, and paged manual searches truncated without extra calls', async () => {
    // 1. Dense incremental stops at 5 pages (100 files) -> truncated: true.
    let calls = 0
    const dense = new GoogleApiExecutor({ now: () => new Date('2026-12-31T03:30:00Z'), fetchImpl: (async () => {
      calls += 1
      return response({
        files: Array.from({ length: 20 }, (_, i) => driveFile(`p${calls}-${i}`)),
        nextPageToken: `tok-${calls + 1}`, incompleteSearch: false,
      })
    }) as typeof fetch })
    const denseResult = await dense.execute(execution({
      action: 'search_drive', modifiedAfter: '2026-12-31T03:00:00.000Z',
    })) as any
    expect(calls).toBe(5)
    expect(denseResult.files).toHaveLength(100)
    expect(denseResult.truncated).toBe(true)
    expect(denseResult).not.toHaveProperty('oldestFiles')

    // 2. incompleteSearch: true or omitted stops immediately with truncated: true.
    for (const incompleteSearch of [true, undefined]) {
      let seen = 0
      const exec = new GoogleApiExecutor({ fetchImpl: (async () => {
        seen += 1
        return response({
          files: [driveFile('f-1')],
          nextPageToken: 'p2',
          ...(incompleteSearch === undefined ? {} : { incompleteSearch }),
        })
      }) as typeof fetch })
      const res = await exec.execute(execution({
        action: 'search_drive', modifiedAfter: '2026-12-31T03:00:00.000Z',
      })) as any
      expect(seen).toBe(1)
      expect(res.truncated).toBe(true)
    }

    // 3. Manual queries (query, sort: viewed, or no modifiedAfter) stay single-page,
    // including when Drive returns an opaque nextPageToken longer than 512 chars.
    const longToken = 'drive+' + 'A/B=C?'.repeat(90)
    for (const req of [
      { action: 'search_drive', query: 'budget', modifiedAfter: '2026-12-31T03:00:00.000Z' } as const,
      { action: 'search_drive', sort: 'viewed', modifiedAfter: '2026-12-31T03:00:00.000Z' } as const,
      { action: 'search_drive' } as const,
    ]) {
      let seen = 0
      const exec = new GoogleApiExecutor({ fetchImpl: (async () => {
        seen += 1
        return response({ files: [driveFile('m-1')], nextPageToken: longToken, incompleteSearch: false })
      }) as typeof fetch })
      const res = await exec.execute(execution(req)) as any
      expect(seen).toBe(1)
      expect(res.truncated).toBe(true)
      expect(JSON.stringify(res)).not.toContain(longToken)
    }
  })

  it('uses a separate first page in ascending order only for stale incremental overflow', async () => {
    for (const sort of [undefined, 'modified'] as const) {
      for (const incompleteSearch of [false, true, undefined]) {
        const urls: URLSearchParams[] = []
        const api = new GoogleApiExecutor({
          now: () => new Date('2027-01-01T03:00:00Z'),
          fetchImpl: async url => {
            urls.push(new URL(String(url)).searchParams)
            return response({
              files: [driveFile(String(urls.length))], nextPageToken: 'page-' + urls.length,
              incompleteSearch: urls.length === 5 ? incompleteSearch : false,
            })
          },
        })
        const result = await api.execute(execution({
          action: 'search_drive', modifiedAfter: '2026-12-31T03:00:00Z', ...(sort ? { sort } : {}),
        })) as any
        expect(urls).toHaveLength(5)
        expect(urls[4]!.get('q')).toBe(urls[0]!.get('q'))
        expect(urls[4]!.get('orderBy')).toBe(sort ? 'modifiedTime desc' : 'modifiedTime')
        expect(urls[4]!.get('pageToken')).toBe(sort ? 'page-4' : null)
        expect(result.truncated).toBe(true)
        expect(result.files).toHaveLength(sort ? 5 : 4)
        if (!sort && incompleteSearch === false) expect(result.oldestFiles[0].fileId).toBe('5')
        else expect(result).not.toHaveProperty('oldestFiles')
        expect(JSON.stringify(result)).not.toContain('page-')
      }
    }
  })

  it('rejects malformed, overfull, repeating-token, dropped-row, and denied Drive responses', async () => {
    const badSingle = [
      { error: 'failed', files: [] },
      {},
      { files: null, incompleteSearch: false },
      { files: Array.from({ length: 21 }, (_, i) => driveFile(`over-${i}`)), incompleteSearch: false },
      { files: [null], incompleteSearch: false },
      { files: [{ name: 'Missing id' }], incompleteSearch: false },
      { files: [{ id: '   ' }], incompleteSearch: false },
      { files: [{ id: 'broken', error: 'failed' }], incompleteSearch: false },
      { files: [{ id: 'no-version' }], incompleteSearch: false },
      { files: [{ id: 'bad-version', modifiedTime: '2026-02-31T00:00:00Z' }], incompleteSearch: false },
      // Clipping these IDs makes the two rows identical to the incremental reader.
      { files: ['a', 'b'].map(suffix => ({ ...driveFile('same'), id: 'x'.repeat(200) + suffix })), incompleteSearch: false },
      { files: [], incompleteSearch: 'false' },
      { files: [], incompleteSearch: false, nextPageToken: '' },
      { files: [], incompleteSearch: false, nextPageToken: 123 },
      { files: [], incompleteSearch: false, nextPageToken: 'bad\ntok' },
      { files: [], incompleteSearch: false, nextPageToken: 'bad\x7ftok' },
    ]
    for (const body of badSingle) {
      const exec = new GoogleApiExecutor({ fetchImpl: (async () => response(body)) as typeof fetch })
      await expect(exec.execute(execution({
        action: 'search_drive', modifiedAfter: '2026-12-31T03:00:00.000Z',
      }))).rejects.toThrow('response_invalid')
    }

    // Repeating nextPageToken loop is rejected on page 2 (including >512 opaque Drive tokens).
    for (const repeated of ['same', 'drive+' + 'A/B=C?'.repeat(90)]) {
      let loopCalls = 0
      const looping = new GoogleApiExecutor({ fetchImpl: (async () => {
        loopCalls += 1
        return response({ files: [driveFile(`l-${loopCalls}`)], nextPageToken: repeated, incompleteSearch: false })
      }) as typeof fetch })
      await expect(looping.execute(execution({
        action: 'search_drive', modifiedAfter: '2026-12-31T03:00:00.000Z',
      }))).rejects.toThrow('response_invalid')
      expect(loopCalls).toBe(2)
    }

    // Mid-pagination 403 denied fails cleanly instead of returning page 1.
    let page = 0
    const denied = new GoogleApiExecutor({ fetchImpl: (async () => {
      page += 1
      if (page === 1) return response({ files: [driveFile('ok-1')], nextPageToken: 'p2', incompleteSearch: false })
      return response({ error: 'forbidden' }, 403)
    }) as typeof fetch })
    await expect(denied.execute(execution({
      action: 'search_drive', modifiedAfter: '2026-12-31T03:00:00.000Z',
    }))).rejects.toThrow('denied')
  })
})

describe('personal Google read permissions', () => {
  const identity = ['openid', 'https://www.googleapis.com/auth/userinfo.email']
  const read = (service: string) => [...identity, 'https://www.googleapis.com/auth/' + service + '.readonly']
  it('Drive-only status and search never probe Gmail or Calendar', async () => {
    const fetchImpl = vi.fn(async () => response({ files: [] }))
    const executor = new GoogleApiExecutor({ fetchImpl })
    expect(await executor.execute(withScopes({ action: 'status' }, read('drive')))).toMatchObject({
      accounts: [{ gmail: false, send: false, calendar: false, drive: true, sources: [{ kind: 'drive' }] }]
    })
    expect(fetchImpl).not.toHaveBeenCalled()
    await executor.execute(withScopes({ action: 'search_drive', query: 'budget' }, read('drive')))
    expect(fetchImpl).toHaveBeenCalledOnce()
  })
  it('Calendar read lists the agenda and suppresses write access even on owner calendars', async () => {
    const fetchImpl = vi.fn(async (url: string | URL | Request) => response({
      items: String(url).includes('calendarList') ? [{ id: 'primary', accessRole: 'owner' }] : []
    }))
    const executor = new GoogleApiExecutor({ fetchImpl })
    expect(await executor.execute(withScopes({ action: 'status' }, read('calendar')))).toMatchObject({
      accounts: [{ gmail: false, calendar: true, drive: false, sources: [{ kind: 'calendar', writable: false }] }]
    })
    await executor.execute(withScopes({ action: 'agenda', when: 'today' }, read('calendar')))
    expect(fetchImpl.mock.calls.every(([url]) => String(url).includes('/calendar/v3/'))).toBe(true)
  })
  it('Gmail-only cannot read Drive, see an agenda or prepare any changes', async () => {
    const fetchImpl = vi.fn()
    const executor = new GoogleApiExecutor({ fetchImpl })
    for (const action of ['search_drive', 'read_file', 'agenda', 'mailbox', 'send_email',
      'create_label', 'create_event', 'update_event', 'create_draft', 'update_draft']) {
      await expect(executor.execute(withScopes({ action } as MatrixGoogleToolRequest, read('gmail'))))
        .rejects.toThrow('scope_missing')
    }
    expect(fetchImpl).not.toHaveBeenCalled()
  })
})
