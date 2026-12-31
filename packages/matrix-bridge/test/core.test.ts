import assert from 'node:assert/strict'
import { fork } from 'node:child_process'
import { createHash, randomBytes, randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test, type TestContext } from 'node:test'
import { assignment, ownerTurns, type Admission, type Transport } from '../src/turn.ts'
import { acquireWriterLock } from '../src/web/writer-lock.ts'

function temp(t: TestContext) {
  const dir = mkdtempSync(join(tmpdir(), 'matrix-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  return dir
}
const user = () => '@' + randomUUID() + ':invalid'
const id = () => '$' + randomUUID()

test('Rust device keys survive a killed writer, concurrent writer and wrong key fail closed', { timeout: 20000 }, async t => {
  const directory = temp(t)
  const start = { directory, key: randomBytes(32), userId: user(), deviceId: randomUUID() }
  async function open(key = start.key) {
    const child = fork(new URL('./identity.ts', import.meta.url), [], {
      serialization: 'advanced', env: {}, stdio: 'ignore', execArgv: ['--experimental-transform-types']
    })
    t.after(() => { if (child.exitCode === null && !child.signalCode) child.kill('SIGKILL') })
    const exit = once(child, 'exit')
    const message = once(child, 'message')
    child.send({ ...start, key })
    const [result] = await Promise.race([message, exit.then(() => { throw Error('identity_start_failed') })])
    return { child, result, exit }
  }
  const first = await open()
  assert.ok(first.result.ed && first.result.curve)
  assert.throws(() => acquireWriterLock(directory), /store_writer_active/)
  first.child.kill('SIGKILL')
  await first.exit
  const wrong = await open(randomBytes(32))
  assert.equal(wrong.result.failed, true)
  await wrong.exit
  const next = await open()
  assert.ok(next.result.restored >= 2 && next.result.ed === first.result.ed && next.result.curve === first.result.curve)
  next.child.send('stop')
  assert.equal((await next.exit)[0], 0)
})

function fixture(t: TestContext) {
  const dir = temp(t)
  const key = randomBytes(32)
  const a = assignment.parse({
    executorId: randomUUID(), deviceId: randomUUID(), ownerUserId: user(), agentUserId: user(),
    roomId: '!' + randomUUID(), audienceRevision: 1, matrixSession: randomBytes(32).toString('base64url')
  })
  const eventId = id(), requestId = randomUUID(), answer = 'Tiếng Việt 🐦 ' + randomUUID()
  const message = {
    roomId: a.roomId, eventId, sender: a.ownerUserId, wireType: 'm.room.encrypted',
    timestamp: Date.now(), senderDevice: randomUUID(), senderVerified: true, senderFingerprint: randomUUID(),
    related: false, contentDigest: randomBytes(32).toString('base64url'), content: { msgtype: 'm.text', body: randomUUID() }
  }
  const state = {
    live: true, room: true, post: true, ack: true, binds: 0, sends: 0, read: {} as unknown,
    input: '', transaction: '', published: id(), decision: 'admit' as 'admit' | 'lookup' | 'refused'
  }
  const transport: Transport = {
    ready: () => state.live, acceptsNewWork: () => state.live,
    async command(c, _, check) {
      switch (c.kind) {
        case 'scanInvocations': return { complete: false, undecryptable: true, hints: [] }
        case 'readAssistantRoom': if (!state.room) throw Error(answer)
          return
        case 'readInvocation': return message
        case 'readResult': return state.read
        case 'publishResult':
          state.live = state.post
          if (!check?.()) throw Error()
          state.sends++
          state.transaction = String(c.transactionId)
          if (!state.ack) throw Error(answer)
          return state.published
        default: throw Error()
      }
    }
  }
  const port: Admission = {
    current: () => state.live,
    async bind(source) {
      state.binds++
      if (state.input && state.input !== source.inputDigest) throw Error()
      state.input = source.inputDigest
      return { outcome: 'admit', requestId }
    },
    async publish() { return state.decision }
  }
  const open = (scope = a) => ownerTurns(scope, dir, key, transport, port)
  return { open, state, message, eventId, requestId, answer, dir, a, port }
}

test('seal before bind, one disclosure, immutable digest, replay and damaged storage', async t => {
  const { open, state, message, eventId, dir, port, a } = fixture(t)
  const bind = port.bind
  port.bind = async (...args) => {
    await bind(...args)
    throw Error(message.content.body)
  }
  await assert.rejects(open().receive(eventId), /^Error: bridge_unavailable$/)
  assert.deepEqual(await open().pending(), [eventId])
  port.bind = bind
  const pair = await Promise.all([open().receive(eventId), open().receive(eventId)])
  assert.deepEqual(pair.map(r => r.outcome).sort(), ['bound', 'lookup'])
  assert.equal(pair.filter(r => r.text === message.content.body).length, 1)
  await assert.rejects(open({ ...a, audienceRevision: 2 }).receive(eventId))
  message.content.body = randomUUID()
  await assert.rejects(open().receive(eventId))
  const path = join(dir, readdirSync(dir)[0]!)
  writeFileSync(path, readFileSync(path).subarray(1))
  await assert.rejects(open().pending())
  await assert.rejects(open().receive(eventId))
  assert.equal(state.binds, 3)
})

test('preserve partial scans and refuse foreign senders or unsupported inputs before bind', async t => {
  const { open, state, eventId, message } = fixture(t)
  assert.equal((await open().scan(0)).complete, false)
  const original = structuredClone(message)
  for (const patch of [{ sender: user() }, { related: true }, { senderVerified: false },
    { wireType: 'm.room.message' }, { roomId: '!' + randomUUID() }, { content: { ...message.content, turn: randomUUID() } }]) {
    Object.assign(message, original, patch)
    await assert.rejects(open().receive(eventId))
  }
  Object.assign(message, original)
  state.room = false
  await assert.rejects(open().receive(eventId), /^Error: bridge_unavailable$/)
  assert.equal(state.binds, 0)
})

test('committed answer survives restart, unknown send only reconciles with exact positive evidence', async t => {
  const { open, state, eventId, requestId, answer, dir, message, a } = fixture(t)
  await open().receive(eventId)
  state.room = false
  const receipt = await open().commitReply(eventId, requestId, answer)
  await assert.rejects(open().deliver(eventId))
  state.room = true
  assert.deepEqual((await open().receive(eventId)).receipt, receipt)
  assert.deepEqual(await open().commitReply(eventId, requestId, answer), receipt)
  assert.equal(receipt.payloadSha256, createHash('sha256').update(answer).digest('hex'))
  await assert.rejects(open().commitReply(eventId, requestId, answer + '!'))
  await assert.rejects(open({ ...a, matrixSession: randomBytes(32).toString('base64url') }).deliver(eventId))
  state.decision = 'refused'
  await assert.rejects(open().deliver(eventId))
  assert.equal(state.sends, 0)
  state.decision = 'admit'
  state.ack = false
  await assert.rejects(open().deliver(eventId), /^Error: bridge_unavailable$/)
  assert.equal(state.transaction, receipt.transactionId)
  await assert.rejects(open().deliver(eventId))
  state.read = { state: 'published', eventId: state.published, body: 'different' }
  await assert.rejects(open().deliver(eventId))
  state.read = { state: 'published', eventId: state.published, body: answer }
  state.decision = 'lookup'
  assert.equal(await open().deliver(eventId), state.published)
  assert.equal(state.sends, 1)
  assert.deepEqual(await open().pending(), [])
  const file = readFileSync(join(dir, readdirSync(dir)[0]!))
  for (const s of [message.content.body, answer, requestId, eventId, a.ownerUserId]) assert.ok(!file.includes(s))
})

test('withdrawal while awaiting post prevents send and duplicate calls never double-post', async t => {
  for (const allowed of [false, true]) {
    const { open, state, eventId, requestId, answer } = fixture(t)
    await open().receive(eventId)
    await open().commitReply(eventId, requestId, answer)
    state.post = allowed
    const results = await Promise.allSettled([open().deliver(eventId), open().deliver(eventId)])
    assert.equal(state.sends, Number(allowed))
    assert.equal(results.some(r => r.status === 'fulfilled'), allowed)
  }
})
