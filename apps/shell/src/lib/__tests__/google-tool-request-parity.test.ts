// @vitest-environment node
// Fixtures copied from atum-app@c7f21c3c268f75f4fd62bb80c12cce530594c9f5
// apps/desktop/electron/matrix/google-tools.test.ts and apps/desktop/shared/gmail-compose.test.ts
import { describe, expect, it } from 'vitest'
import { parseMatrixGoogleToolRequest } from '../google/matrix-google-tool-request.ts'

describe('the assistant request grammar', () => {
  it('accepts each action with its own arguments and refuses anything else', () => {
    expect(parseMatrixGoogleToolRequest({ action: 'agenda' })).toEqual({ action: 'agenda', when: 'today_and_tomorrow' })
    expect(parseMatrixGoogleToolRequest({ action: 'agenda', when: 'next_7d' })).toEqual({ action: 'agenda', when: 'next_7d' })
    expect(parseMatrixGoogleToolRequest({ action: 'agenda', when: 'past_30d' })).toEqual({ action: 'agenda', when: 'past_30d' })
    expect(parseMatrixGoogleToolRequest({ action: 'agenda', when: 'past_365d' })).toEqual({ action: 'agenda', when: 'past_365d' })
    expect(parseMatrixGoogleToolRequest({ action: 'search_drive', query: 'budget', sort: 'viewed', modifiedAfter: '2026-01-01' }))
      .toEqual({ action: 'search_drive', query: 'budget', sort: 'viewed', modifiedAfter: '2026-01-01' })
    expect(parseMatrixGoogleToolRequest({ action: 'search_drive', sort: 'recent' })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'search_drive', modifiedAfter: '2026-02-31T99:00:00Z' })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'search_drive', modifiedAfter: '2026-02-31' })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'search_drive', modifiedAfter: '2026-02-29' })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'read_thread', sourceId: 's:mail', threadId: 't1' })).toEqual({
      action: 'read_thread',
      sourceId: 's:mail',
      threadId: 't1'
    })
    expect(parseMatrixGoogleToolRequest({ action: 'delete_email', id: 'x' })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'search_mail', query: 'x', url: 'https://evil.test' })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'agenda', when: 'next_year' })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'create_event', sourceId: 's', title: 't', start: 'a', end: 'b', eventId: 'e' })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'update_event', sourceId: 's', title: 't', start: 'a', end: 'b' })).toBeNull()
    expect(parseMatrixGoogleToolRequest(['status'])).toBeNull()
  })

})
describe('ported mailbox fixtures', () => {
  const MAILBOX = { action: 'mailbox', sourceId: 's:mail', operation: 'archive', threadId: 't1' }
  it('accepts each new action with its own arguments and refuses everything else', () => {
    const ok = [
      { action: 'read_message', sourceId: 's', messageId: 'm1', offset: 20_000 },
      { action: 'download_attachment', sourceId: 's', messageId: 'm1', attachmentId: 'A'.repeat(900) },
      { action: 'list_labels', sourceId: 's' },
      { action: 'list_drafts', sourceId: 's', pageToken: 'next' },
      MAILBOX,
      { action: 'mailbox', sourceId: 's', operation: 'remove_labels', messageId: 'm1', labels: ['Receipts'] },
      { action: 'create_label', sourceId: 's', name: 'Clients' },
      { action: 'create_draft', sourceId: 's', to: [], subject: 'Hi', body: '' },
      { action: 'update_draft', sourceId: 's', draftId: 'r-123', to: ['a@example.com'], subject: 'Hi', body: 'x' }
    ]

    for (const request of ok) {
      expect(parseMatrixGoogleToolRequest(request)).toEqual(request)
    }

    const bad = [
      { action: 'read_message', sourceId: 's', messageId: 'a/b' },
      { action: 'read_message', sourceId: 's', messageId: 'm1', offset: -1 },
      { action: 'download_attachment', sourceId: 's', messageId: 'm1' },
      // exactly one target, labels only on the label operations, no unknown operation
      { action: 'mailbox', sourceId: 's', operation: 'archive' },
      { action: 'mailbox', sourceId: 's', operation: 'archive', threadId: 't', messageId: 'm' },
      { action: 'mailbox', sourceId: 's', operation: 'archive', threadId: 't', labels: ['x'] },
      { action: 'mailbox', sourceId: 's', operation: 'add_labels', threadId: 't' },
      { action: 'mailbox', sourceId: 's', operation: 'delete_forever', threadId: 't' },
      { action: 'create_draft', sourceId: 's', to: [], subject: 'x', body: 'y', draftId: 'd' },
      { action: 'create_draft', sourceId: 's', to: [], subject: 'x', body: 'y', threadId: 't1' },
      { action: 'update_draft', sourceId: 's', to: [], subject: 'x', body: 'y' },
      { action: 'create_draft', sourceId: 's', to: [], subject: 'x', body: 'y', carbon: ['c@example.com'] }
    ]

    for (const request of bad) {
      expect(parseMatrixGoogleToolRequest(request)).toBeNull()
    }
  })

})
describe('the closed request grammar for outgoing mail', () => {
  const base = { sourceId: 's', subject: 'x', body: 'y' }
  const file = { filename: 'a.txt', data: Buffer.from('hi').toString('base64') }

  it('accepts cc, bcc, reply, forward and attachments exactly, and nothing else', () => {
    for (const request of [
      { action: 'send_email', ...base, to: ['a@example.com'], cc: ['b@example.com'], bcc: ['c@example.com'] },
      { action: 'send_email', sourceId: 's', to: [], subject: '', body: 'y', reply: { messageId: 'm1', all: true }, cc: ['b@example.com'] },
      { action: 'send_email', sourceId: 's', to: ['a@example.com'], subject: '', body: 'y', forward: { messageId: 'm1', attachments: false } },
      { action: 'send_email', ...base, to: ['a@example.com'], attachments: [{ ...file, mimeType: 'text/plain' }] },
      { action: 'create_draft', ...base, to: [], cc: ['b@example.com'], attachments: [file] },
      { action: 'update_draft', sourceId: 's', subject: '', body: 'y', draftId: 'd1', to: [], reply: { messageId: 'm1' } }
    ]) {
      expect(parseMatrixGoogleToolRequest(request)).toEqual(request)
    }

    for (const bad of [
      { action: 'send_email', ...base, to: [] },
      { action: 'send_email', ...base, to: ['a@example.com'], reply: { messageId: 'm1' } },
      { action: 'send_email', sourceId: 's', to: [], body: 'y', reply: { messageId: 'm1' }, threadId: 't1', inReplyTo: '<a@b.c>' },
      { action: 'send_email', sourceId: 's', to: [], body: 'y', reply: { messageId: 'm1' }, forward: { messageId: 'm2' } },
      { action: 'send_email', sourceId: 's', to: [], body: 'y', reply: { messageId: 'a/b' } },
      { action: 'send_email', sourceId: 's', to: [], body: 'y', reply: { messageId: 'm1', cc: 'x' } },
      { action: 'send_email', ...base, to: ['a@example.com'], cc: Array.from({ length: 21 }, () => 'b@example.com') },
      { action: 'send_email', ...base, to: ['a@example.com'], attachments: [] },
      { action: 'send_email', ...base, to: ['a@example.com'], attachments: [{ filename: '../x', data: 'aGk=' }] },
      { action: 'send_email', ...base, to: ['a@example.com'], attachments: [{ filename: 'a\nb', data: 'aGk=' }] },
      { action: 'send_email', ...base, to: ['a@example.com'], attachments: [{ filename: 'a.txt', data: 'not base64!' }] },
      { action: 'send_email', ...base, to: ['a@example.com'], attachments: [{ filename: 'a.txt', data: 'aGk=', path: '/etc/passwd' }] },
      { action: 'send_email', ...base, to: ['a@example.com'], attachments: [{ filename: 'a.txt', mimeType: 'text/plain\r\nX: y', data: 'aGk=' }] },
      { action: 'send_email', ...base, to: ['a@example.com'], attachments: Array.from({ length: 11 }, () => file) },
      { action: 'create_draft', ...base, to: [], bcc: 'b@example.com' },
      { action: 'download_attachment', sourceId: 's', messageId: 'm1', attachmentId: 'A', attachments: [file] }
    ]) {
      expect(parseMatrixGoogleToolRequest(bad), JSON.stringify(bad).slice(0, 120)).toBeNull()
    }
  })
})

// The source digest prevents the Shell port drifting from the parser that produced the fixtures.
// Re-pinning requires copying and rechecking the upstream grammar and fixtures together.
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { MATRIX_GOOGLE_TOOL_ACTIONS, MATRIX_GOOGLE_COMPOSE_REQUEST_MAX_BYTES } from '../google/matrix-google-tools.ts'

describe('canonical source parity', () => {
  for (const name of ['matrix-google-tools', 'matrix-google-tool-request']) {
    it(`retains the pinned app source for ${name}`, () => {
      const port = readFileSync(new URL(`../google/${name}.ts`, import.meta.url), 'utf8')
      const digest = /Source SHA-256 ([a-f0-9]{64})/.exec(port)![1]
      const original = port.split('\n').slice(3).join('\n')
        .replace("from './matrix-google-tools.ts'", "from './matrix-google-tools'")
        .replace('// Desktop-only attachment route export omitted at the Shell custody boundary.',
          "export { MATRIX_GOOGLE_ATTACHMENT_PATH } from '../../../packages/model-client/src/google-path'")
      expect(createHash('sha256').update(original).digest('hex')).toBe(digest)
    })
  }

  it('covers all eighteen actions', () => {
    const requests = [
      { action: 'status' }, { action: 'waiting' }, { action: 'agenda' },
      { action: 'search_mail', query: 'q' }, { action: 'read_thread', sourceId: 's', threadId: 't' },
      { action: 'read_message', sourceId: 's', messageId: 'm' },
      { action: 'download_attachment', sourceId: 's', messageId: 'm', attachmentId: 'a' },
      { action: 'list_labels', sourceId: 's' }, { action: 'list_drafts', sourceId: 's' },
      { action: 'search_drive' }, { action: 'read_file', sourceId: 's', fileId: 'f' },
      { action: 'mailbox', sourceId: 's', operation: 'archive', threadId: 't' },
      { action: 'create_label', sourceId: 's', name: 'Label' },
      { action: 'create_draft', sourceId: 's', subject: 'Hi', body: '' },
      { action: 'update_draft', sourceId: 's', draftId: 'd', subject: 'Hi', body: '' },
      { action: 'send_email', sourceId: 's', to: ['a@example.com'], subject: 'Hi', body: '' },
      { action: 'create_event', sourceId: 's', title: 'Meeting', start: '2026-11-16T10:00:00Z', end: '2026-11-16T11:00:00Z' },
      { action: 'update_event', sourceId: 's', eventId: 'e', title: 'Meeting', start: '2026-11-16T10:00:00Z', end: '2026-11-16T11:00:00Z' }
    ]
    expect(requests.map(value => value.action).sort()).toEqual([...MATRIX_GOOGLE_TOOL_ACTIONS].sort())
    for (const request of requests) expect(parseMatrixGoogleToolRequest(request)).not.toBeNull()
  })

  it('rejects boolean integers, caller authority, and oversized attachments', () => {
    expect(parseMatrixGoogleToolRequest({ action: 'read_message', sourceId: 's', messageId: 'm', offset: true })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'status', ownerTurn: { room: '!r', event: '$e' } })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'send_email', sourceId: 's', to: ['a@example.com'], subject: 'Hi', body: '', confirmed: true })).toBeNull()
    expect(parseMatrixGoogleToolRequest({ action: 'create_draft', sourceId: 's', subject: 'Hi', body: '',
      attachments: [{ filename: 'a', data: 'AAAA'.repeat(MATRIX_GOOGLE_COMPOSE_REQUEST_MAX_BYTES / 4 + 1) }] })).toBeNull()
  })
})
