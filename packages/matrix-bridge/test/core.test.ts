import assert from 'node:assert/strict'
import { fork } from 'node:child_process'
import { createHash, randomBytes, randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test, type TestContext } from 'node:test'
import { assignment, ownerTurns, type Admission, type Transport } from '../src/turn.ts'
import { readSealedFiles, seal, sealedPath, unseal } from '../src/web/sealed-file.ts'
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
    related: false, contentDigest: randomBytes(32).toString('base64url'), content: { msgtype: 'm.text', body: 'input ' + randomUUID() }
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
  return { open, state, message, eventId, requestId, answer, dir, a, port, key, transport }
}

test('seal before bind, one disclosure, immutable digest, replay and damaged storage', async t => {
  const { open, state, message, eventId, dir, port, a, key, requestId } = fixture(t)
  message.content.body = '  Tiếng Việt 🐦\r\n'
  const bind = port.bind
  port.bind = async (...args) => {
    await bind(...args)
    throw Error(message.content.body)
  }
  await assert.rejects(open().receive(eventId), /^Error: bridge_unavailable$/)
  assert.deepEqual(await open().pending(), [eventId])
  const original = readSealedFiles(dir, 'turn')[0]!
  const row = JSON.parse(unseal(key, 'turn', original.label, original.sealed).toString('utf8'))
  const ciphertext = Buffer.from(row.input, 'base64')
  port.bind = bind
  const pair = await Promise.all([open().receive(eventId), open().receive(eventId)])
  assert.deepEqual(pair.map(r => r.outcome).sort(), ['bound', 'lookup'])
  const bound = pair.find(r => r.outcome === 'bound')!
  assert.ok(pair.every(r => !('text' in r) && !('body' in r)))
  assert.equal(pair.filter(r => 'unseal' in r).length, 1)
  assert.equal(bound.binding.inputDigest, createHash('sha256').update(ciphertext).digest('hex'))
  const [opened] = await Promise.all([
    bound.unseal(requestId), assert.rejects(bound.unseal(requestId), /^Error: bridge_unavailable$/)
  ])
  assert.deepEqual(opened.sealed, new Uint8Array(ciphertext))
  assert.deepEqual(opened.body, new TextEncoder().encode(message.content.body))
  assert.equal(opened.sealed.buffer.byteLength, ciphertext.length)
  assert.equal(readdirSync(dir).length, 1)
  await assert.rejects(bound.unseal(requestId))
  assert.ok(!('unseal' in await open().receive(eventId)))
  await assert.rejects(open({ ...a, audienceRevision: 2 }).receive(eventId))
  message.content.body = randomUUID()
  await assert.rejects(open().receive(eventId))
  const path = join(dir, readdirSync(dir)[0]!)
  writeFileSync(path, readFileSync(path).subarray(1))
  await assert.rejects(open().pending())
  await assert.rejects(open().receive(eventId))
  assert.equal(state.binds, 4)
})

test('an initial online lookup never creates a capability, even after restart', async t => {
  const { open, port, eventId, requestId } = fixture(t)
  const bind = port.bind
  port.bind = async () => ({ outcome: 'lookup', requestId })
  const lookup = await open().receive(eventId)
  assert.equal(lookup.outcome, 'lookup')
  assert.ok(!('unseal' in lookup))
  port.bind = bind
  assert.deepEqual(await open().receive(eventId), lookup)
})

test('a different valid seal of the same input cannot replace the original during binding or disclosure', async t => {
  for (const duringBind of [true, false]) {
    const { open, port, eventId, requestId, key, dir } = fixture(t)
    function replace() {
      const { label, sealed } = readSealedFiles(dir, 'turn')[0]!
      const row = JSON.parse(unseal(key, 'turn', label, sealed).toString('utf8'))
      const input = unseal(key, 'input', label, Buffer.from(row.input, 'base64'))
      row.input = seal(key, 'input', label, input).toString('base64')
      writeFileSync(sealedPath(dir, 'turn', label), seal(key, 'turn', label, Buffer.from(JSON.stringify(row))))
    }
    if (duringBind) {
      port.bind = async () => { replace(); return { outcome: 'admit', requestId } }
      await assert.rejects(open().receive(eventId), /^Error: bridge_unavailable$/)
    } else {
      const bound = await open().receive(eventId)
      assert.equal(bound.outcome, 'bound')
      replace()
      await assert.rejects(bound.unseal(requestId), /^Error: bridge_unavailable$/)
    }
  }
})

test('failed uses consume the handoff and cannot be restored by a fresh receiver', async t => {
  for (const mode of ['wrong id', 'stopped', 'revoked', 'untrusted', 'origin', 'sender', 'room', 'body', 'commit']) {
    const { open, message, eventId, requestId, answer, port, state, transport } = fixture(t)
    const origin = { proof: randomUUID() }
    Object.assign(message.content, { origin })
    const bound = await open().receive(eventId)
    assert.equal(bound.outcome, 'bound')
    let reads = 0
    const command = transport.command
    transport.command = async c => { reads++; return command(c) }
    if (mode === 'stopped') state.live = false
    if (mode === 'revoked') port.current = () => false
    if (mode === 'untrusted') message.senderVerified = false
    if (mode === 'origin') origin.proof = randomUUID()
    if (mode === 'sender') message.senderFingerprint = randomUUID()
    if (mode === 'room') state.room = false
    if (mode === 'body') message.content.body += '!'
    if (mode === 'commit') await open().commitReply(eventId, requestId, answer)
    await assert.rejects(bound.unseal(mode === 'wrong id' ? randomUUID() : requestId), /^Error: bridge_unavailable$/, mode)
    if (['wrong id', 'stopped', 'revoked'].includes(mode)) assert.equal(reads, 0)
    state.live = state.room = true
    port.current = () => true
    await assert.rejects(bound.unseal(requestId), /^Error: bridge_unavailable$/)
    if (mode === 'wrong id') {
      const replay = await open().receive(eventId)
      assert.equal(replay.outcome, 'lookup')
      assert.ok(!('unseal' in replay))
    }
  }
})

test('loss of authority or a concurrent commit during source inspection prevents disclosure', async t => {
  for (const mode of ['admission', 'session', 'commit']) {
    const { open, eventId, requestId, answer, port, state, transport } = fixture(t)
    const api = open()
    const bound = await api.receive(eventId)
    assert.equal(bound.outcome, 'bound')
    const command = transport.command
    let rooms = 0
    transport.command = async c => {
      const result = await command(c)
      if (c.kind === 'readAssistantRoom' && ++rooms === 2) {
        if (mode === 'commit') await api.commitReply(eventId, requestId, answer)
        if (mode === 'session') state.live = false
        if (mode === 'admission') port.current = () => false
      }
      return result
    }
    await assert.rejects(bound.unseal(requestId), /^Error: bridge_unavailable$/, mode)
    assert.equal(rooms, 2)
    assert.equal(state.binds, 1)
    assert.equal(state.sends, 0)
  }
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

async function documentFixture(t: TestContext) {
  const f = fixture(t)
  const { a, answer, dir, eventId, key, message, port, state, transport } = f
  a.deviceId = 'ATUM_MAC_' + a.executorId
  const fingerprint = randomUUID()
  const connect = (pin = fingerprint) => ownerTurns(a, dir, key, transport, port, pin)
  const bridge = connect()
  Object.assign(message.content, { origin: { claim: randomUUID() } })
  const { binding } = await bridge.receive(eventId)
  const file = { documentId: randomUUID(), recipient: a.ownerUserId, text: answer + '\r\n',
    documentSha256: createHash('sha256').update(answer + '\r\n').digest('hex') }
  const name = file.documentId + '.txt'
  const bytes = new TextEncoder().encode(file.text)
  const published = { ...message, eventId: state.published, sender: a.agentUserId, senderDevice: a.deviceId,
    senderFingerprint: fingerprint, content: { msgtype: 'm.file', body: name,
      attachment: { name, fingerprint: randomBytes(32).toString('hex') } }, attachmentBytes: bytes }
  const content = { algorithm: 'm.megolm.v1.aes-sha2', session_id: randomUUID(), ciphertext: randomBytes(48).toString('base64') }
  const checks = { uploads: 0, reads: 0, peer: null as unknown, intent: {} as object, wire: { eventType: 'm.room.encrypted', content } }
  state.read = published
  const command = transport.command
  transport.command = async (cmd, timeout, current) => {
    if (cmd.kind === 'peerIdentityRead') {
      assert.deepEqual(cmd, { kind: 'peerIdentityRead', roomId: a.roomId, userId: a.ownerUserId })
      return checks.peer
    }
    if (cmd.kind === 'prepareDocument') {
      checks.uploads++
      assert.deepEqual(cmd, { kind: 'prepareDocument', roomId: a.roomId, name, bytes })
      state.live = state.post
      if (!current?.()) throw Error()
      return checks.wire
    }
    if (cmd.kind === 'readInvocation' && cmd.includeAttachment) {
      assert.deepEqual(cmd, { kind: 'readInvocation', roomId: a.roomId, eventId: state.published, includeAttachment: true })
      checks.reads++
      return state.read
    }
    return command(cmd, timeout, current)
  }
  port.document = {
    async resolve(actual) { assert.deepEqual(actual, binding); return file },
    async prepare(intent) {
      checks.intent = intent
      state.transaction = intent.transactionId
      return state.decision === 'lookup' ? { outcome: 'lookup', publishedEvent: state.published } : state.decision
    },
    async publish(intent, payloadBase64) {
      assert.deepEqual(intent, checks.intent)
      assert.equal(payloadBase64, Buffer.from(JSON.stringify(content)).toString('base64'))
      state.sends++
      if (!state.ack) throw Error(file.text)
      return { outcome: 'published', publishedEvent: state.published }
    }
  }
  return { ...f, connect, bridge, binding, file, name, fingerprint, published, checks }
}

test('one exact encrypted document, sealed receipt and verified recovery without reupload', async t => {
  const { bridge, connect, eventId, requestId, state, file, name, binding, port, fingerprint, checks, dir, published } =
    await documentFixture(t)
  const receipt = await bridge.commitDocument(eventId, requestId)
  assert.deepEqual(Object.keys(receipt).sort(), ['outboxId', 'payloadSha256', 'transactionId'])
  assert.equal(receipt.payloadSha256, file.documentSha256)
  assert.deepEqual(await connect().commitDocument(eventId, requestId), receipt)
  assert.deepEqual((await connect().receive(eventId)).receipt, receipt)
  for (const s of [name, file.text, file.documentId, requestId, receipt.transactionId]) {
    assert.ok(!readFileSync(join(dir, readdirSync(dir)[0]!)).includes(s))
  }
  await assert.rejects(bridge.commitReply(eventId, requestId, file.text))
  await assert.rejects(bridge.deliver(eventId))
  await assert.rejects(connect(randomUUID()).deliverDocument(eventId))
  state.ack = false
  await assert.rejects(bridge.deliverDocument(eventId), /^Error: bridge_unavailable$/)
  assert.deepEqual(checks.intent, { ...binding, ...receipt, filename: name, documentId: file.documentId,
    documentSha256: file.documentSha256, recipient: file.recipient, agentFingerprint: fingerprint })
  assert.equal(state.sends, 1)
  await assert.rejects(connect().deliverDocument(eventId)) // An erroneous second admit cannot resend.
  state.decision = 'lookup'
  const recover = connect()
  for (const patch of [{}, { eventId: id() }, { roomId: '!' + randomUUID() }, { sender: user() },
    { senderVerified: false }, { senderDevice: randomUUID() }, { senderFingerprint: randomUUID() },
    { wireType: 'm.room.message' }, { roomPlain: true }, { related: true },
    { content: { ...published.content, body: 'changed' } }, { attachmentBytes: randomBytes(8) }]) {
    state.read = Object.keys(patch).length ? { ...published, ...patch } : undefined
    await assert.rejects(recover.deliverDocument(eventId), /^Error: bridge_unavailable$/)
  }
  assert.deepEqual(await recover.pending(), [eventId])
  state.read = published
  assert.equal(await recover.deliverDocument(eventId), state.published)
  assert.deepEqual(await recover.pending(), [])
  const reads = checks.reads
  assert.equal(await connect().deliverDocument(eventId), state.published)
  assert.equal(checks.reads, reads)
  port.document!.prepare = async () => ({ outcome: 'lookup', publishedEvent: id() })
  await assert.rejects(recover.deliverDocument(eventId))
  assert.equal(checks.uploads, 1)
})

test('resume submits the original encrypted bytes only on a fresh receiver decision', async t => {
  const { bridge, eventId, requestId, port, connect, state, checks, dir } = await documentFixture(t)
  await bridge.commitDocument(eventId, requestId)
  const receiver = port.document!
  const publish = receiver.publish
  receiver.prepare = async () => 'resume'
  await assert.rejects(bridge.deliverDocument(eventId))
  assert.equal(checks.uploads, 0)
  receiver.prepare = async intent => { checks.intent = intent; return 'admit' }
  let wire = ''
  receiver.publish = async (_, payload) => { wire = payload; return { outcome: 'pending' } }
  await assert.rejects(bridge.deliverDocument(eventId))
  assert.ok(wire && !readFileSync(join(dir, readdirSync(dir)[0]!)).includes(wire))
  await assert.rejects(connect().deliverDocument(eventId))
  receiver.prepare = async () => 'resume'
  receiver.publish = async (intent, payload) => { assert.equal(payload, wire); return publish(intent, payload) }
  assert.equal(await connect().deliverDocument(eventId), state.published)
  assert.deepEqual([checks.uploads, state.sends, checks.reads], [1, 1, 1])
  await assert.rejects(connect().deliverDocument(eventId))
})

test('an unreserved device cannot claim a document even with a valid binding', async t => {
  const { a, eventId, requestId, port, key, dir, transport, fingerprint, state, checks } = await documentFixture(t)
  for (const deviceId of [randomUUID(), 'ATUM_MAC_' + randomUUID()]) {
    const wrong = ownerTurns({ ...a, deviceId }, dir, key, transport, port, fingerprint)
    await assert.rejects(wrong.commitDocument(eventId, requestId))
    await assert.rejects(wrong.deliverDocument(eventId))
  }
  assert.deepEqual([checks.uploads, state.sends], [0, 0])
})

test('room changes during upload stop handoff and a second admission cannot repeat the upload', async t => {
  const { bridge, eventId, requestId, state, checks, transport, connect } = await documentFixture(t)
  await bridge.commitDocument(eventId, requestId)
  const command = transport.command
  transport.command = async (cmd, timeout, current) => {
    const result = await command(cmd, timeout, current)
    if (cmd.kind === 'prepareDocument') state.room = false
    return result
  }
  await assert.rejects(bridge.deliverDocument(eventId))
  state.room = true
  await assert.rejects(connect().deliverDocument(eventId))
  assert.deepEqual([checks.uploads, state.sends], [1, 0])
})

test('an acknowledged send needs verified bytes before delivery is complete', async t => {
  const { bridge, eventId, requestId, state, checks, published, connect } = await documentFixture(t)
  await bridge.commitDocument(eventId, requestId)
  state.read = { ...published, attachmentBytes: new Uint8Array([0]) }
  await assert.rejects(bridge.deliverDocument(eventId))
  assert.deepEqual(await connect().pending(), [eventId])
  state.read = published
  state.decision = 'lookup'
  assert.equal(await connect().deliverDocument(eventId), state.published)
  assert.deepEqual([checks.uploads, state.sends, checks.reads], [1, 1, 2])
})

test('plain, malformed or mixed event content never leaves through publication', async t => {
  for (const patch of [{ eventType: 'm.room.message' }, { content: {} }, { content: { body: 'plain' } }]) {
    const { bridge, eventId, requestId, state, checks } = await documentFixture(t)
    await bridge.commitDocument(eventId, requestId)
    if (patch.content && 'body' in patch.content) Object.assign(checks.wire.content, patch.content)
    else Object.assign(checks.wire, patch)
    await assert.rejects(bridge.deliverDocument(eventId))
    assert.deepEqual([checks.uploads, state.sends], [1, 0])
  }
})

test('document admission is opt-in and binds the exact scoped result to one recipient', async t => {
  const { bridge, port, eventId, requestId, file, checks } = await documentFixture(t)
  const original = port.document!
  delete port.document
  await assert.rejects(bridge.commitDocument(eventId, requestId))
  port.document = original
  await assert.rejects(bridge.commitDocument(eventId, randomUUID()))
  const resolve = original.resolve
  for (const patch of [{ path: 'other' }, { text: file.text.trim() }, { recipient: user() },
    { documentId: '../other' }, { text: '\ud800', documentSha256: createHash('sha256').update('\ud800').digest('hex') }]) {
    original.resolve = async () => ({ ...file, ...patch })
    await assert.rejects(bridge.commitDocument(eventId, requestId))
  }
  original.resolve = resolve
  await bridge.commitReply(eventId, requestId, file.text)
  await assert.rejects(bridge.commitDocument(eventId, requestId))
  await assert.rejects(bridge.deliverDocument(eventId))
  assert.equal(checks.uploads, 0)
})

test('a changed origin, room, peer or session after online claim vetoes document dispatch', async t => {
  for (const mode of ['origin', 'room', 'peer', 'session', 'post', 'refused', 'removed', 'race']) {
    const { bridge, port, eventId, requestId, state, checks, message } = await documentFixture(t)
    await bridge.commitDocument(eventId, requestId)
    const prepare = port.document!.prepare
    port.document!.prepare = async intent => {
      const decision = await prepare(intent)
      if (mode === 'origin') Object.assign(message.content, { origin: {} })
      if (mode === 'room') state.room = false
      if (mode === 'peer') checks.peer = 'changed'
      if (mode === 'session') state.live = false
      if (mode === 'post') state.post = false
      if (mode === 'removed') delete port.document
      return mode === 'refused' ? 'refused' : decision
    }
    if (mode === 'race') {
      const pair = await Promise.allSettled([bridge.deliverDocument(eventId), bridge.deliverDocument(eventId)])
      assert.equal(pair.filter(r => r.status === 'fulfilled').length, 1)
    } else await assert.rejects(bridge.deliverDocument(eventId), /^Error: bridge_unavailable$/, mode)
    assert.equal(checks.uploads, Number(mode === 'post' || mode === 'race'))
    assert.equal(state.sends, Number(mode === 'race'))
  }
})

test('a receiver lookup predating the local attempt is read-only even after failed verification', async t => {
  const { bridge, connect, eventId, requestId, state, checks, published } = await documentFixture(t)
  await bridge.commitDocument(eventId, requestId)
  state.decision = 'lookup'
  state.read = undefined
  await assert.rejects(bridge.deliverDocument(eventId))
  state.decision = 'admit'
  await assert.rejects(connect().deliverDocument(eventId))
  assert.deepEqual(await connect().pending(), [eventId])
  state.decision = 'lookup'
  state.read = published
  assert.equal(await connect().deliverDocument(eventId), state.published)
  assert.equal(checks.uploads, 0)
})

test('a racing text commit or revocation while resolving bytes cannot turn into a file send', async t => {
  for (const revoke of [false, true]) {
    const { bridge, port, eventId, requestId, file, state, checks } = await documentFixture(t)
    port.document!.resolve = async () => {
      if (revoke) state.live = false
      else await bridge.commitReply(eventId, requestId, file.text)
      return file
    }
    await assert.rejects(bridge.commitDocument(eventId, requestId))
    state.live = true
    await assert.rejects(bridge.deliverDocument(eventId))
    assert.equal(checks.uploads, 0)
  }
})
