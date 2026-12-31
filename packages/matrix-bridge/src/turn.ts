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
const receipt = z.strictObject({
  outboxId: uuid, transactionId: uuid, payloadSha256: z.string().regex(/^[a-f0-9]{64}$/)
})
const record = z.strictObject({
  eventId: event, input: z.string(), requestId: uuid.optional(),
  reply: z.strictObject({
    receipt, text: z.string(), attempted: z.boolean(), publishedEvent: event.optional()
  }).optional()
})
type Record = z.infer<typeof record>
type Source = Assignment & {
  eventId: string, senderDevice: string, senderFingerprint: string, requestHash: string, inputDigest: string
}
type Publication = Source & z.infer<typeof receipt> & { requestId: string }

/** Trusted, online receiver. An admit is for this call only. A lookup never grants an effect. */
export interface Admission {
  bind(source: Readonly<Source>, origin: unknown): Promise<
    { outcome: 'admit' | 'lookup', requestId: string } | { outcome: 'refused' }>
  publish(intent: Readonly<Publication>): Promise<'admit' | 'lookup' | 'refused'>
  /** Recheck the exact active operation synchronously after waits, including token renewal. */
  current(binding: Readonly<Source & { requestId: string }>): boolean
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
export function ownerTurns(a: Assignment, directory: string, key: Buffer, sdk: Transport, port: Admission) {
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
  async function inspect(eventId: string, create = false) {
    const name = label(eventId)
    await room()
    const m = message.parse(await sdk.command({ kind: 'readInvocation', roomId, eventId }))
    requireTrue(m.roomId === roomId && m.eventId === eventId && m.sender === ownerId &&
      m.senderDevice !== 'unencrypted' && (m.content.mentionedUserIds ?? []).every(id => id === agentId))
    const source = { ...a, eventId, senderDevice: m.senderDevice, senderFingerprint: m.senderFingerprint,
      requestHash: Buffer.from(m.contentDigest, 'base64url').toString('hex') }
    // Local SDK timestamps can change on a re-fetch. The authenticated content digest cannot.
    const bytes = Buffer.from(JSON.stringify({ source, text: m.content.body }))
    await room()
    requireTrue(sdk.ready())
    let row: Record
    try { row = open(name) } catch (error) {
      if (!create || (error as NodeJS.ErrnoException).code !== 'ENOENT') throw error
      row = { eventId, input: seal(key, 'input', name, bytes).toString('base64') }
      save(row)
    }
    const input = inputOf(row)
    requireTrue(input.plain.equals(bytes))
    return { row, source: Object.freeze(input.source), content: m.content }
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
      const { source, content } = await inspect(eventId, true)
      const decision = await port.bind(source, content.origin)
      requireTrue(decision.outcome === 'admit' || decision.outcome === 'lookup')
      const requestId = uuid.parse(decision.requestId)
      const binding = Object.freeze({ ...source, requestId })
      requireTrue(sdk.acceptsNewWork() && port.current(binding) === true)
      const row = open(label(eventId))
      requireTrue(!row.requestId || row.requestId === requestId)
      if (row.requestId || decision.outcome === 'lookup') {
        if (!row.requestId) save({ ...row, requestId })
        return { outcome: 'lookup' as const, binding, receipt: row.reply?.receipt, publishedEvent: row.reply?.publishedEvent }
      }
      save({ ...row, requestId })
      return { outcome: 'bound' as const, binding, text: content.body }
    }),
    commitReply: (eventId: string, requestId: string, text: string) => checked(async () => {
      requireTrue(typeof text === 'string' && !!text.trim() && Buffer.byteLength(JSON.stringify(text)) <= 40000)
      // No Matrix round trip between obtaining the result and journaling it. Delivery
      // independently re-reads the room, encrypted source and receiving authority.
      const row = open(label(eventId))
      requireTrue(row.requestId === uuid.parse(requestId) && sdk.ready() &&
        port.current({ ...inputOf(row).source, requestId }) === true)
      if (row.reply) {
        requireTrue(row.reply.text === text)
        return row.reply.receipt
      }
      const receipt = { outboxId: randomUUID(), transactionId: randomUUID(), payloadSha256: digest(text) }
      save({ ...row, reply: { receipt, text, attempted: false } })
      return receipt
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
    deliver: (eventId: string) => checked(async () => {
      const { row, source } = await inspect(eventId)
      requireTrue(row.requestId && row.reply && row.reply.receipt.payloadSha256 === digest(row.reply.text))
      const intent = Object.freeze({ ...source, requestId: row.requestId, ...row.reply.receipt })
      const decision = await port.publish(intent)
      const current = () => sdk.ready() && port.current(intent) === true
      requireTrue((decision === 'admit' || decision === 'lookup') && current())
      // A concurrent call may have consumed the same intent during the online check.
      const saved = open(label(eventId))
      const reply = saved.reply
      requireTrue(reply && reply.receipt.transactionId === intent.transactionId)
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
