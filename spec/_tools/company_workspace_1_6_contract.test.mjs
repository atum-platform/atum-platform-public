import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-workspace/v1.6'
const contract = JSON.parse(readFileSync(`${root}/contract.json`, 'utf8'))

test('1.6 is an additive successor with only schema-version-7 A1/A2 reads', () => {
  assert.equal(contract.base.contract, 'atum.company-workspace/1.5')
  assert.equal(contract.selection.value, '1.6')
  assert.deepEqual(contract.selection.unchanged_schema_versions,
    { '1.1': 2, '1.2': 3, '1.3': 4, '1.4': 5, '1.5': 6 })
  assert.equal(contract.selection.response_marker.v1_6, 7)
})
test('browse carries the join fence and old browse wires remain exact', () => {
  const browse = JSON.parse(readFileSync(`${root}/fixtures/channel-browse.response.json`, 'utf8'))
  assert.equal(browse.channels[0].channelGeneration, 4)
  assert.match(contract.browse.join, /expectedChannelGeneration/u)
  assert.match(contract.browse.old_wires, /exact old public summary/u)
})

test('invitee directory exposes exactly the self-service fields', () => {
  assert.deepEqual(contract.invitation_directory.fields,
    ['id', 'companyId', 'companyDisplayName', 'role', 'expiresAt'])
  const response = JSON.parse(readFileSync(`${root}/fixtures/invitation-self-directory.response.json`, 'utf8'))
  assert.deepEqual(Object.keys(response.invitations[0]).sort(),
    ['companyDisplayName', 'companyId', 'expiresAt', 'id', 'role'])
  assert.match(contract.invitation_directory.scope, /caller pending unexpired/u)
})

test('reject vectors cover generation, browse leakage and other-invitee data', () => {
  const rejects = contract.fixtures.filter(item => item.expect === 'reject').map(item => item.file)
  for (const name of ['missing-generation', 'zero-generation', 'private', 'room-leak',
    'target-leak', 'inviter-leak', 'terminal-state', 'duplicate'])
    assert.ok(rejects.some(file => file.includes(name)), name)
})
