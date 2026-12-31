import { createHash, randomUUID } from 'node:crypto'
import { readFileSync, readdirSync } from 'node:fs'
import { z } from 'zod'
import { seal, sealedLabel, sealedPath, unseal, writeDurably } from './web/sealed-file.ts'

const uuid = z.string().regex(/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/)
const event = z.string().regex(/^\$[!-~]{1,1023}$/)
const user = z.string().regex(/^@[^:\s]+:[^\s]+$/).max(1024)
const device = z.string().regex(/^[!-~]{1,255}$/)
export const assignment = z.strictObject({
  executorId: uuid, ownerUserId: user, agentUserId: user, deviceId: device,
  roomId: z.string().regex(/^![^\s]{1,1023}$/), audienceRevision: z.int().positive(),
  matrixSession: z.string().regex(/^[A-Za-z0-9_-]{43}$/)
}).refine(a => a.ownerUserId !== a.agentUserId)
export type Assignment = z.infer<typeof assignment>

const digest = (bytes: Uint8Array | string) => createHash('sha256').update(bytes).digest('hex')
const hash = z.string().regex(/^[a-f0-9]{64}$/)
const receipt = z.strictObject({
  outboxId: uuid, transactionId: uuid, payloadSha256: hash
})
const document = z.strictObject({ documentId: uuid, recipient: user, agentFingerprint: z.string().min(1) })
const approved = document.omit({ agentFingerprint: true }).extend({ documentSha256: hash, text: z.string().max(40000) })
const prepared = z.strictObject({
  eventType: z.literal('m.room.encrypted'),
  content: z.strictObject({
    algorithm: z.literal('m.megolm.v1.aes-sha2'), session_id: device,
    ciphertext: z.string().regex(/^[A-Za-z0-9+/]+={0,2}$/), sender_key: device.optional(), device_id: device.optional()
  })
})
const record = z.strictObject({
  eventId: event, input: z.string(), requestId: uuid.optional(), originDigest: hash.nullable().optional(),
  reply: z.strictObject({
    receipt, text: z.string(), document: document.optional(), attempted: z.boolean(),
    wire: z.string().min(4).max(174764).optional(), publishedEvent: event.optional()
  }).optional()
})
type Record = z.infer<typeof record>
type Source = Assignment & {
  eventId: string, senderDevice: string, senderFingerprint: string, requestHash: string, inputDigest: string
}
type Publication = Source & z.infer<typeof receipt> & { requestId: string }
type DocumentIntent = Publication & z.infer<typeof document> & { documentSha256: string, filename: string }

/** Trusted, online receiver. An admit is for this call only. A lookup never grants an effect. */
export interface Admission {
  bind(source: Readonly<Source>, origin: unknown): Promise<
    { outcome: 'admit' | 'lookup', requestId: string } | { outcome: 'refused' }>
  publish(intent: Readonly<Publication>): Promise<'admit' | 'lookup' | 'refused'>
  /** Only install with a scoped result reader and a receiving fence for both upload and send. */
  document?: {
    resolve(binding: Readonly<Source & { requestId: string }>): Promise<z.infer<typeof approved> | null>
    prepare(intent: Readonly<DocumentIntent>): Promise<'admit' | 'resume' | 'refused' | { outcome: 'lookup', publishedEvent: string }>
    publish(intent: Readonly<DocumentIntent>, payloadBase64: string): Promise<
      { outcome: 'published', publishedEvent: string } | { outcome: 'pending' | 'refused' }>
  }
  /** Recheck the exact active operation synchronously after waits, including token renewal. */
  current(binding: Readonly<Source & { requestId: string }> | Readonly<DocumentIntent>): boolean
}

type Command = { kind: string, [key: string]: unknown }
export interface Transport {
  ready(): boolean
  acceptsNewWork(): boolean
  command(command: Command, timeout?: number, beforePost?: () => boolean): Promise<unknown>
}

// Restrict the SDK's verified invocation projection to one unrelated owner text.
const message = z.object({
  roomId: z.string(), eventId: event, sender: user, wireType: z.literal('m.room.encrypted'),
  roomPlain: z.undefined().optional(), thread: z.undefined().optional(), related: z.literal(false), timestamp: z.int(),
  senderDevice: device, senderVerified: z.literal(true), senderFingerprint: z.string().min(1),
  contentDigest: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
  content: z.strictObject({
    msgtype: z.literal('m.text'), body: z.string().max(65536).refine(s => !!s.trim()),
    workAnswer: z.undefined().optional(), mentionedUserIds: z.array(user).optional(), origin: z.unknown().optional()
  })
})

function requireTrue(value: unknown): asserts value {
  if (value !== true) throw Error('bridge_refused')
}

// Project neither SDK/OS exceptions nor schema diagnostics across this boundary.
async function checked<T>(run: () => Promise<T>): Promise<T> {
  try { return await run() }
  catch { throw Error('bridge_unavailable') }
}

/** A sealed turn doubles as the single-message outbox. Keep its immutable input ciphertext
 * across rewrites so a replay presents the original bytes to the admission ledger. */
export function ownerTurns(a: Assignment, directory: string, key: Buffer, sdk: Transport, port: Admission, agentFingerprint?: string) {
  const { roomId, ownerUserId: ownerId, agentUserId: agentId } = a
  const label = (id: string) => sealedLabel('turn', JSON.stringify([roomId, event.parse(id)]))
  function open(name: string): Record {
    const bytes = readFileSync(sealedPath(directory, 'turn', name))
    requireTrue(bytes.length <= 2 * 1024 * 1024)
    const row = record.parse(JSON.parse(unseal(key, 'turn', name, bytes).toString('utf8')))
    requireTrue(label(row.eventId) === name)
    const { source } = inputOf(row)
    requireTrue(source.eventId === row.eventId && Object.entries(a).every(([k, v]) => source[k as keyof Assignment] === v))
    return row
  }
  function inputOf(row: Record) {
    const bytes = Buffer.from(row.input, 'base64')
    const plain = unseal(key, 'input', label(row.eventId), bytes)
    const source: Omit<Source, 'inputDigest'> = JSON.parse(plain.toString('utf8')).source
    return { source: { ...source, inputDigest: digest(bytes) }, plain }
  }
  function save(row: Record) {
    const name = label(row.eventId)
    const bytes = Buffer.from(JSON.stringify(record.parse(row)))
    writeDurably(sealedPath(directory, 'turn', name), seal(key, 'turn', name, bytes))
  }
  const room = () => sdk.command({ kind: 'readAssistantRoom', roomId, ownerId, agentId, forTurn: true })
  async function inspect(eventId: string, create = false, current?: () => boolean) {
    const name = label(eventId)
    await room()
    if (current) requireTrue(current())
    const m = message.parse(await sdk.command({ kind: 'readInvocation', roomId, eventId }))
    if (current) requireTrue(current())
    requireTrue(m.roomId === roomId && m.eventId === eventId && m.sender === ownerId &&
      m.senderDevice !== 'unencrypted' && (m.content.mentionedUserIds ?? []).every(id => id === agentId))
    const source = { ...a, eventId, senderDevice: m.senderDevice, senderFingerprint: m.senderFingerprint,
      requestHash: Buffer.from(m.contentDigest, 'base64url').toString('hex') }
    // Local SDK timestamps can change on a re-fetch. The authenticated content digest cannot.
    const bytes = Buffer.from(JSON.stringify({ source, text: m.content.body }))
    await room()
    requireTrue(sdk.ready())
    if (current) requireTrue(current())
    let row: Record
    try { row = open(name) } catch (error) {
      if (!create || (error as NodeJS.ErrnoException).code !== 'ENOENT') throw error
      row = { eventId, input: seal(key, 'input', name, bytes).toString('base64') }
      save(row)
    }
    const input = inputOf(row)
    requireTrue(input.plain.equals(bytes))
    // The SDK content digest deliberately excludes the caller's origin assertion.
    const originDigest = m.content.origin === undefined ? undefined : digest(JSON.stringify(m.content.origin))
    if (row.originDigest !== undefined) requireTrue(row.originDigest === (originDigest ?? null))
    return { row, source: Object.freeze(input.source), originDigest, content: m.content }
  }

  // Capture only the frozen binding and origin digest. A rejected first use also
  // consumes the capability. The durable request ID already prevents reissue.
  function handoff(binding: Readonly<Source & { requestId: string }>, originDigest: string | undefined) {
    let spent = false
    return (requestId: string): Promise<{ sealed: Uint8Array, body: Uint8Array }> => checked(async () => {
      requireTrue(!spent)
      spent = true
      const current = () => sdk.acceptsNewWork() && port.current(binding) === true
      requireTrue(requestId === binding.requestId && current())
      const fresh = await inspect(binding.eventId, false, current)
      requireTrue(fresh.originDigest === originDigest && fresh.source.inputDigest === binding.inputDigest)
      // A commit can race even the continuation of inspect. Read again after the last await.
      const row = open(label(binding.eventId))
      requireTrue(row.requestId === requestId && !row.reply && row.input === fresh.row.input)
      // Return isolated byte arrays, never a view into a shared Buffer pool.
      const sealed = new Uint8Array(Buffer.from(row.input, 'base64'))
      const body = new TextEncoder().encode(fresh.content.body)
      requireTrue(Buffer.from(body.buffer).toString('utf8') === fresh.content.body && current())
      return { sealed, body }
    })
  }

  function commit(eventId: string, requestId: string, text: string, file?: z.infer<typeof document>, input?: string) {
    requireTrue(typeof text === 'string' && !!text.trim() && Buffer.byteLength(JSON.stringify(text)) <= 40000)
    const row = open(label(eventId))
    requireTrue(row.requestId === uuid.parse(requestId) && sdk.ready() && (!file || row.input === input) &&
      port.current({ ...inputOf(row).source, requestId }) === true)
    if (row.reply) {
      requireTrue(row.reply.text === text && row.reply.document?.documentId === file?.documentId &&
        row.reply.document?.agentFingerprint === file?.agentFingerprint && row.reply.document?.recipient === file?.recipient)
      return row.reply.receipt
    }
    const receipt = { outboxId: randomUUID(), transactionId: randomUUID(), payloadSha256: digest(text) }
    save({ ...row, reply: { receipt, text, document: file, attempted: false } })
    return receipt
  }

  return {
    scan: (since: number) => checked(async () => {
      requireTrue(sdk.acceptsNewWork() && Number.isSafeInteger(since) && since >= 0 && since <= Date.now())
      await room()
      const watch = { id: 'scan-' + digest(roomId).slice(0, 16), roomId, since, until: Date.now() + 60_000,
        sender: { userId: ownerId, deviceId: '*' }, automatic: { windowStart: since } }
      const scan = z.object({ complete: z.boolean(), undecryptable: z.boolean(),
        hints: z.array(z.object({ roomId: z.literal(roomId), eventId: event })) })
        .parse(await sdk.command({ kind: 'scanInvocations', watch }))
      return { eventIds: scan.hints.map(h => h.eventId), complete: scan.complete && !scan.undecryptable }
    }),
    receive: (eventId: string) => checked(async () => {
      requireTrue(sdk.acceptsNewWork())
      const { row: inspected, source, content, originDigest } = await inspect(eventId, true)
      const decision = await port.bind(source, content.origin)
      requireTrue(decision.outcome === 'admit' || decision.outcome === 'lookup')
      const requestId = uuid.parse(decision.requestId)
      const binding = Object.freeze({ ...source, requestId })
      requireTrue(sdk.acceptsNewWork() && port.current(binding) === true)
      const row = open(label(eventId))
      requireTrue(row.input === inspected.input && (!row.requestId || row.requestId === requestId))
      if (row.requestId || decision.outcome === 'lookup') {
        if (!row.requestId) save({ ...row, requestId })
        return { outcome: 'lookup' as const, binding, receipt: row.reply?.receipt, publishedEvent: row.reply?.publishedEvent }
      }
      save({ ...row, requestId, originDigest: originDigest ?? null })
      return { outcome: 'bound' as const, binding, unseal: handoff(binding, originDigest) }
    }),
    commitReply: (eventId: string, requestId: string, text: string) => checked(async () => commit(eventId, requestId, text)),
    commitDocument: (eventId: string, requestId: string) => checked(async () => {
      const receiver = port.document
      requireTrue(receiver && agentFingerprint && a.deviceId === 'ATUM_MAC_' + a.executorId && sdk.ready())
      const { row, source } = await inspect(eventId)
      const binding = Object.freeze({ ...source, requestId: uuid.parse(requestId) })
      requireTrue(row.originDigest !== undefined && row.requestId === requestId && (!row.reply || row.reply.document) &&
        port.document === receiver && sdk.ready() && port.current(binding) === true)
      const { documentId, documentSha256, recipient, text } = approved.parse(await receiver.resolve(binding))
      requireTrue(port.document === receiver && recipient === ownerId && digest(text) === documentSha256 &&
        Buffer.from(text).toString('utf8') === text)
      return commit(eventId, requestId, text, { documentId, recipient, agentFingerprint }, row.input)
    }),
    pending: () => checked(async () => {
      requireTrue(sdk.ready())
      const ids: string[] = []
      for (const file of readdirSync(directory)) {
        const name = /^turn-([0-9a-f]{40})\.sealed$/.exec(file)?.[1]
        if (!name) continue
        const row = open(name)
        if (!row.reply?.publishedEvent) ids.push(row.eventId)
      }
      return ids
    }),
    deliverDocument: (eventId: string) => checked(async () => {
      const receiver = port.document
      requireTrue(receiver && agentFingerprint && a.deviceId === 'ATUM_MAC_' + a.executorId && sdk.ready())
      const { row, source } = await inspect(eventId)
      const file = row.reply?.document
      requireTrue(port.document === receiver && sdk.ready() && row.originDigest !== undefined && row.requestId && row.reply && file &&
        file.recipient === ownerId && file.agentFingerprint === agentFingerprint &&
        digest(row.reply.text) === row.reply.receipt.payloadSha256)
      const intent = Object.freeze({ ...source, requestId: row.requestId, ...row.reply.receipt, ...file,
        filename: file.documentId + '.txt', documentSha256: row.reply.receipt.payloadSha256 })
      const current = () => port.document === receiver && sdk.ready() && port.current(intent) === true
      const decision = await receiver.prepare(intent)
      requireTrue(current() && (decision === 'admit' || decision === 'resume' ||
        (decision !== 'refused' && decision.outcome === 'lookup')))
      // The online claim can outlive membership, the original message or a concurrent delivery.
      const fresh = await inspect(eventId, false, current)
      requireTrue(fresh.source.inputDigest === intent.inputDigest && fresh.originDigest === (row.originDigest ?? undefined))
      // Native peer review requires a synced encrypted room and a joined owner.
      requireTrue(await sdk.command({ kind: 'peerIdentityRead', roomId, userId: ownerId }) === null && current())
      const reload = () => {
        const saved = open(label(eventId))
        const reply = saved.reply
        requireTrue(saved.input === row.input && saved.originDigest === row.originDigest && saved.requestId === intent.requestId &&
          reply?.document?.documentId === intent.documentId && reply.document.recipient === ownerId &&
          reply.document.agentFingerprint === agentFingerprint && reply.receipt.transactionId === intent.transactionId &&
          reply.receipt.outboxId === intent.outboxId && reply.receipt.payloadSha256 === intent.payloadSha256 &&
          reply.text === row.reply!.text)
        return { saved, reply }
      }
      const { saved, reply } = reload()
      if (decision === 'admit') requireTrue(!reply.attempted && !reply.wire && !reply.publishedEvent)
      if (decision === 'resume') requireTrue(reply.attempted && !!reply.wire && !reply.publishedEvent)
      // A receiver lookup also consumes the right to send, even if the local journal predates its attempt.
      if (!reply.attempted) {
        reply.attempted = true
        save(saved)
      }
      if (decision === 'admit') {
        const result = prepared.parse(await sdk.command({ kind: 'prepareDocument', roomId, name: intent.filename,
          bytes: new TextEncoder().encode(reply.text) }, undefined, current))
        const latest = reload()
        requireTrue(current() && latest.reply.attempted && !latest.reply.wire && !latest.reply.publishedEvent)
        latest.reply.wire = Buffer.from(JSON.stringify(result.content)).toString('base64')
        save(latest.saved)
        // Media upload and key sharing may have outlived the original audience.
        await inspect(eventId, false, current)
      }
      let published: string
      if (decision === 'admit' || decision === 'resume') {
        const { wire, publishedEvent } = reload().reply
        requireTrue(current() && !!wire && !publishedEvent)
        const sent = await receiver.publish(intent, wire)
        requireTrue(sent.outcome === 'published' && current())
        published = event.parse(sent.publishedEvent)
      } else {
        published = event.parse(decision.publishedEvent)
        if (reply.publishedEvent) {
          requireTrue(reply.publishedEvent === published)
          return published
        }
      }
      // An acknowledgement identifies the event. Verify who encrypted it and the file it contains.
      const found = message.extend({
        roomId: z.literal(roomId), eventId: z.literal(published), sender: z.literal(agentId),
        senderDevice: z.literal(a.deviceId), senderFingerprint: z.literal(agentFingerprint),
        content: z.strictObject({ msgtype: z.literal('m.file'), body: z.literal(intent.filename),
          workAnswer: z.undefined().optional(), attachment: z.strictObject({ name: z.literal(intent.filename), fingerprint: hash }) }),
        attachmentBytes: z.instanceof(Uint8Array)
      }).parse(await sdk.command({ kind: 'readInvocation', roomId, eventId: published, includeAttachment: true }, undefined, current))
      requireTrue(Buffer.from(found.attachmentBytes).equals(Buffer.from(reply.text)) && current())
      await room()
      requireTrue(current())
      const latest = reload()
      requireTrue(latest.reply.attempted && (!latest.reply.publishedEvent || latest.reply.publishedEvent === published))
      latest.reply.publishedEvent = published
      delete latest.reply.wire
      save(latest.saved)
      return published
    }),
    deliver: (eventId: string) => checked(async () => {
      const { row, source } = await inspect(eventId)
      requireTrue(row.requestId && row.reply && !row.reply.document && row.reply.receipt.payloadSha256 === digest(row.reply.text))
      const intent = Object.freeze({ ...source, requestId: row.requestId, ...row.reply.receipt })
      const decision = await port.publish(intent)
      const current = () => sdk.ready() && port.current(intent) === true
      requireTrue((decision === 'admit' || decision === 'lookup') && current())
      // A concurrent call may have consumed the same intent during the online check.
      const saved = open(label(eventId))
      const reply = saved.reply
      requireTrue(reply && !reply.document && reply.receipt.transactionId === intent.transactionId)
      const target = { roomId, eventId, invocationId: intent.requestId, transactionId: intent.transactionId }
      if (reply.publishedEvent) return reply.publishedEvent
      let published: string
      if (reply.attempted || decision === 'lookup') {
        const found = z.object({ state: z.literal('published'), body: z.literal(reply.text), eventId: event })
          .parse(await sdk.command({ kind: 'readResult', ...target, agentUserId: agentId, agentDevice: a.deviceId }))
        published = found.eventId
      } else {
        reply.attempted = true
        save(saved)
        published = event.parse(await sdk.command({ kind: 'publishResult', ...target, body: reply.text }, undefined, current))
      }
      requireTrue(current())
      reply.publishedEvent = published
      save(saved)
      return published
    })
  }
}
