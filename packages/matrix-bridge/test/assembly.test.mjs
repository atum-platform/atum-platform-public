import assert from 'node:assert/strict'
import childProcess from 'node:child_process'
import { randomBytes, randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { syncBuiltinESMExports } from 'node:module'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

import * as bridge from '../dist/bridge.mjs'
import * as ownerProof from '../dist/owner-proof.mjs'
import { SdkTokenSink, SessionKeeper, startMatrixEngineHost, executorStorageKey } from '../dist/engine-host.mjs'

test('only initialization and attach exported, real child rejects damaged store before sync', async t => {
  assert.deepEqual(Object.keys(bridge), ['initializeOwnerBridge', 'startOwnerBridge'])
  assert.deepEqual(Object.keys(ownerProof), ['runOwnerRecoveryProof'])
  const directory = mkdtempSync(join(tmpdir(), 'matrix-'))
  t.after(() => rmSync(directory, { recursive: true, force: true }))
  const key = randomBytes(32)
  writeFileSync(join(directory, 'idb-' + randomBytes(20).toString('hex') + '.sealed'), randomBytes(80))
  const engine = startMatrixEngineHost({
    entry: fileURLToPath(new URL('../dist/engine-child.mjs', import.meta.url)), store: { directory, key },
    configuration: { baseUrl: 'invalid', accessToken: randomUUID(), storageKey: executorStorageKey(key),
      userId: randomUUID(), deviceId: randomUUID() },
    refresh: async () => ({ ok: false, reauthenticate: true })
  })
  t.after(() => engine.kill())
  await assert.rejects(engine.environment, /sealed_file_invalid/)
  assert.equal((await engine.exited).code, 1)
})

test('commission once, restore pinned Rust identity and await exit on withdrawal', { timeout: 30000 }, async t => {
  const directory = () => {
    const dir = mkdtempSync(join(tmpdir(), 'matrix-'))
    t.after(() => rmSync(dir, { recursive: true, force: true }))
    return dir
  }
  const user = () => '@' + randomUUID() + ':invalid'
  const executorId = randomUUID(), deviceId = 'ATUM_MAC_' + executorId
  const agentUserId = user(), ownerUserId = user(), ownerDevice = randomUUID()
  const ownerFingerprint = randomBytes(32).toString('base64').slice(0, 43)
  const assignment = { executorId, deviceId, agentUserId, ownerUserId, roomId: '!' + randomUUID(),
    audienceRevision: 1, matrixSession: randomBytes(32).toString('base64url') }
  const store = { directory: directory(), key: randomBytes(32) }
  const abort = new AbortController()
  const claim = { executorId, deviceId, userId: agentUserId, initializer: true }
  const session = { ...claim, matrixSession: assignment.matrixSession, accessToken: randomUUID(), expiresAt: Date.now() + 3600000 }
  let claims = 0, requests = 0, posts = 0, live = true, child, ed, duplicate = false, verified = true, joined = true
  const first = { assignment, store, baseUrl: 'https://example.invalid', signal: abort.signal,
    ownerDevice, ownerFingerprint, isBound: () => live, session: async () => { requests++; return session },
    claimInitializer: async a => { assert.deepEqual(a, assignment); claims++; return claim },
    readAgentFingerprint: async () => ed }
  const rejected = /^Error: bridge_start_failed$/
  const init = patch => bridge.initializeOwnerBridge({ ...first, ...patch })
  const open = patch => bridge.startOwnerBridge({ ...first, admission: {}, agentFingerprint: ed, ...patch })

  // Use the offline Rust child, writer lock, production host queue and token sink.
  // Only the homeserver-facing SDK commands are answered locally.
  const fork = childProcess.fork
  const verifiedIds = new Set()
  let request, responses = 0
  const mock = t.mock.method(childProcess, 'fork', (_, args, options) => {
    const engine = child = fork(new URL('./identity.ts', import.meta.url), args,
      { ...options, execArgv: ['--experimental-transform-types'] })
    const send = engine.send.bind(engine)
    engine.once('message', keys => {
      ed = keys.ed
      engine.emit('message', { t: 'environment', restored: keys.restored, restoreMs: 1 })
      engine.emit('message', { t: 'snapshot', value: { state: 'ready', rooms: [], messages: [],
        identity: { userId: agentUserId, deviceId } } })
    })
    engine.send = ({ t, store, id, value: cmd }) => {
      if (t === 'start') return send({ ...store, userId: agentUserId, deviceId })
      if (t === 'exit') return send('stop')
      posts++
      let value = null
      switch (cmd.kind) {
        case 'stop': break
        case 'peerIdentityRead': value = joined ? null : 'changed'; break
        case 'readAssistantRoom': value = undefined; break
        case 'agentTrustStatus': value = { ownKey: ed, peerKey: ownerFingerprint }; break
        case 'securityStatus': value = { recovery: 'ready', verification: request }; break
        case 'verificationRespond': responses++; break
        case 'verify': verifiedIds.add(cmd.deviceId); break
        case 'devices': {
          const own = cmd.userId === agentUserId
          const target = own ? deviceId : ownerDevice
          value = [{ userId: cmd.userId, deviceId: target, fingerprint: own ? ed : ownerFingerprint,
            verified: verified && verifiedIds.has(target) }]
          if (own && duplicate) value.push({ ...value[0], deviceId: randomUUID() })
          break
        }
        default: throw Error('unexpected_command')
      }
      queueMicrotask(() => engine.emit('message', { t: 'result', id, ok: true, value }))
      return true
    }
    return engine
  })
  syncBuiltinESMExports()
  t.after(() => { child?.kill('SIGKILL'); mock.mock.restore(); syncBuiltinESMExports() })
  await assert.rejects(open({ agentFingerprint: ownerFingerprint }), rejected)
  await assert.rejects(init({ assignment: { ...assignment, deviceId: randomUUID() } }), rejected)
  await assert.rejects(init({ isBound: () => false }), rejected)
  assert.equal(claims, 0)
  const fresh = () => ({ ...store, directory: directory() })
  await assert.rejects(init({ store: { ...fresh(), key: new Uint8Array(32) } }), rejected)
  await assert.rejects(init({ store: fresh(), readAgentFingerprint: undefined }), rejected)
  await assert.rejects(init({ store: fresh(), claimInitializer: async () => ({ ...claim, initializer: false }) }), rejected)
  await assert.rejects(init({ store: fresh(), claimInitializer: async () => ({ ...claim, executorId: randomUUID() }) }), rejected)
  assert.equal(requests, 0)
  await assert.rejects(init({ store: fresh(), session: async () => ({ ...session, matrixSession: randomUUID() }) }), rejected)
  await assert.rejects(init({ store: fresh(), session: async () => ({ ...session, expiresAt: 0 }) }), rejected)
  assert.equal(child, undefined)
  joined = false
  await assert.rejects(init({ store: fresh() }), rejected)
  joined = true
  const interrupted = new AbortController()
  await assert.rejects(init({ store: fresh(), signal: interrupted.signal, readAgentFingerprint: async () => {
    interrupted.abort()
    return new Promise(() => {})
  } }), rejected)
  assert.ok(child.exitCode !== null || child.signalCode)
  const failed = fresh()
  await assert.rejects(init({ store: failed, readAgentFingerprint: async () => ownerFingerprint }), rejected)
  assert.equal(readdirSync(failed.directory).includes('writer.lock'), false)
  await assert.rejects(open({ store: failed }), rejected)
  await assert.rejects(init({ store: failed }), rejected)
  rmSync(join(failed.directory, readdirSync(failed.directory).find(f => f.startsWith('owner-'))))
  await assert.rejects(open({ store: failed }), rejected)
  duplicate = true
  await assert.rejects(init({ store: fresh() }), rejected)
  duplicate = false
  const nullPin = fresh()
  await assert.rejects(init({ store: nullPin, readAgentFingerprint: async () => { joined = false; return ed } }), rejected)
  joined = true
  verifiedIds.clear()
  const initializing = init()
  await assert.rejects(init(), rejected)
  const result = await initializing
  assert.deepEqual(result, { agentFingerprint: ed })
  assert.equal(child.exitCode, 0)
  assert.deepEqual(verifiedIds, new Set([deviceId, ownerDevice]))
  const previous = requests
  await assert.rejects(init(), rejected)
  await assert.rejects(open({ store: { ...store, key: randomBytes(32) } }), rejected)
  await assert.rejects(open({ assignment: { ...assignment, roomId: '!' + randomUUID() } }), rejected)
  await assert.rejects(open({ agentFingerprint: ownerFingerprint }), rejected)
  assert.equal(requests, previous)
  const owner = { userId: ownerUserId, deviceId: ownerDevice, fingerprint: ownerFingerprint }
  const attach = { assignment, store, baseUrl: first.baseUrl, signal: abort.signal,
    isBound: first.isBound, session: first.session, agentFingerprint: ed }
  let ran = 0, leaked
  const proof = (patch = {}, peer = owner, fn = async () => { ran++ }) =>
    ownerProof.runOwnerRecoveryProof({ ...attach, ...patch }, peer, fn)
  for (const [patch, peer] of [
    [{}, { ...owner, userId: user() }], [{}, { ...owner, deviceId: randomUUID() }],
    [{}, { ...owner, fingerprint: ed }], [{ agentFingerprint: ownerFingerprint }, owner],
    [{ store: nullPin }, owner], [{ signal: undefined }, owner]
  ]) await assert.rejects(proof(patch, peer), rejected)
  assert.deepEqual([requests, ran], [previous, 0])
  const ordinary = await open({ owner, exercise: async () => { ran++ } })
  await ordinary.stop()
  assert.equal(ran, 0)
  assert.equal(await proof({}, owner, async agent => {
    ran++
    leaked = agent
    assert.ok(Object.isFrozen(agent) && Object.isFrozen(agent.identity))
    assert.deepEqual(Object.keys(agent).sort(), ['command', 'identity'])
    assert.deepEqual(agent.identity, { userId: agentUserId, deviceId })
    assert.deepEqual(await agent.command({ kind: 'agentTrustStatus', peer: { userId: ownerUserId, deviceId: ownerDevice } }),
      { ownKey: ed, peerKey: ownerFingerprint })
    request = { userId: ownerUserId, deviceId: ownerDevice, incoming: true, id: randomUUID(), state: 'requested' }
    const accept = { kind: 'verificationRespond', id: request.id, action: 'accept' }
    await agent.command({ kind: 'securityStatus' })
    await assert.rejects(agent.command({ ...accept, action: 'confirm' }))
    await agent.command(accept)
    assert.equal(responses, 1)
    request = { ...request, deviceId: randomUUID() }
    await agent.command({ kind: 'securityStatus' })
    const sent = posts
    for (const bad of [
      accept, { kind: 'ownerStatus' }, { kind: 'agentIdentityCreate', key: '', reset: true },
      { kind: 'agentTrustStatus', peer: { userId: ownerUserId, deviceId: randomUUID() } },
      { kind: 'agentTrustStatus', peer: { userId: agentUserId, deviceId: ownerDevice } },
      { kind: 'agentTrustStatus', peer: { userId: ownerUserId, deviceId: ownerDevice }, extra: 1 },
      { kind: 'devices', userId: ownerUserId },
      { kind: 'agentRecoveryKey', userId: agentUserId, ownerKey: ownerFingerprint },
      { kind: 'verificationRespond', id: randomUUID(), action: 'accept' }
    ]) await assert.rejects(agent.command(bad))
    assert.equal(posts, sent)
  }), undefined)
  assert.equal(ran, 1)
  assert.equal(child.exitCode, 0)
  const afterProof = posts
  await assert.rejects(leaked.command({ kind: 'agentTrustStatus', peer: { userId: ownerUserId, deviceId: ownerDevice } }))
  assert.equal(posts, afterProof)
  await assert.rejects(proof({}, owner, async () => { ran++; throw Error('boom') }), rejected)
  assert.deepEqual([ran, child.exitCode], [2, 0])
  const withdrawn = new AbortController()
  await assert.rejects(proof({ signal: withdrawn.signal }, owner, async agent => {
    leaked = agent
    withdrawn.abort()
    await new Promise(() => {})
  }), rejected)
  assert.equal(child.exitCode, 0)
  await assert.rejects(leaked.command({ kind: 'securityStatus' }))

  verified = false
  await assert.rejects(open(), rejected)
  verified = true
  const crashed = await open()
  const killed = once(child, 'exit')
  child.kill('SIGKILL')
  await killed
  await assert.rejects(crashed.stop(), /^Error: bridge_stop_failed$/)
  const active = await open()
  assert.equal(active.ready(), true)
  assert.equal(ed, result.agentFingerprint)
  const exit = once(child, 'exit')
  live = false
  abort.abort()
  assert.equal(active.ready(), false)
  await active.stop()
  assert.equal(child.exitCode, 0)
  await exit
  live = true
  const idb = readdirSync(store.directory).find(file => file.startsWith('idb-'))
  rmSync(join(store.directory, idb))
  await assert.rejects(open({ signal: undefined }), rejected)
})

test('the real session sink denies a stale post or a changed identity before queue dispatch', async () => {
  const assignment = { executorId: randomUUID(), agentUserId: randomUUID(), deviceId: randomUUID() }
  const initial = { ...assignment, userId: assignment.agentUserId, accessToken: randomUUID(), expiresAt: Date.now() + 3600000 }
  let calls = 0
  for (const negative of ['withdrawn', 'identity', 'post']) {
    let bound = true
    const identity = { userId: initial.userId, deviceId: initial.deviceId }
    const sink = new SdkTokenSink({ assignment, isBound: () => bound })
    const keeper = new SessionKeeper({ executorId: assignment.executorId, source: { rotate: async () => initial }, sink })
    sink.configuration(initial, { baseUrl: 'invalid', storageKey: executorStorageKey(randomBytes(32)) })
    sink.bind({
      queue: { command: async () => { calls++ }, stop: async () => {} },
      exited: new Promise(() => {}), snapshot: () => ({ state: 'ready', identity })
    }, keeper, initial)
    assert.equal(sink.ready(), true)
    if (negative === 'identity') identity.deviceId = randomUUID()
    if (negative === 'withdrawn') bound = false
    await assert.rejects(sink.command({ kind: 'publishResult' }, undefined, () => negative !== 'post'),
      /session_engine_unavailable/)
    await sink.stop()
  }
  assert.equal(calls, 0)
})
