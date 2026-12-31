import assert from 'node:assert/strict'
import { randomBytes, randomUUID } from 'node:crypto'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

import * as bridge from '../dist/bridge.mjs'
import { SdkTokenSink, SessionKeeper, startMatrixEngineHost, executorStorageKey } from '../dist/engine-host.mjs'

test('only owner attach exported, real child rejects damaged store before sync', async t => {
  assert.deepEqual(Object.keys(bridge), ['startOwnerBridge'])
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
