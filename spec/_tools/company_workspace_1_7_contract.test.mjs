import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-workspace/v1.7'
const contract = JSON.parse(readFileSync(`${root}/contract.json`, 'utf8'))

test('1.7 adds only the versioned set_avatar mutation', () => {
  assert.equal(contract.base.contract, 'atum.company-workspace/1.6')
  assert.equal(contract.selection.value, '1.7')
  assert.equal(contract.selection.response_marker.v1_7, 8)
  assert.equal(contract.mutation.operation, 'set_avatar')
  assert.deepEqual(contract.mutation.authorization, ['owner', 'admin'])
})

test('the avatar request carries only idempotency, operation, and an MXC URI', () => {
  const request = JSON.parse(readFileSync(`${root}/fixtures/set-avatar.request.json`, 'utf8'))
  assert.deepEqual(Object.keys(request).sort(), ['avatarUri', 'operation', 'requestId'])
  assert.match(request.avatarUri, /^mxc:\/\//u)
  assert.match(contract.mutation.replay, /actor\/request\/input/u)
})

test('manager projection names the real default channel and does not invent an m.space', () => {
  assert.match(contract.manager.minimum, /#chung/u)
  assert.match(contract.manager.target, /m\.room\.avatar/u)
  assert.match(contract.manager.matrix_space, /not present/u)
})

test('reject vectors cover non-MXC data, authority fields, bytes, revisions, and room leakage', () => {
  const rejects = contract.fixtures.filter(item => item.expect === 'reject').map(item => item.file)
  for (const name of ['http', 'actor', 'bytes', 'zero-revision', 'room-leak'])
    assert.ok(rejects.some(file => file.includes(name)), name)
})
