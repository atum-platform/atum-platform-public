import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-workspace/v1.10'
const contract = JSON.parse(readFileSync(`${root}/contract.json`, 'utf8'))
const fixture = name => JSON.parse(readFileSync(`${root}/fixtures/${name}`, 'utf8'))

test('1.10 is additive on 1.9 and marks only the invitation family', () => {
  assert.equal(contract.base.contract, 'atum.company-workspace/1.9')
  assert.equal(contract.selection.value, '1.10')
  assert.equal(contract.selection.response_marker.v1_10, 11)
  assert.deepEqual(contract.selection.previous, ['1', '1.1', '1.2', '1.3', '1.4', '1.5', '1.6', '1.7', '1.8', '1.9'])
})

test('the server resolves the person; the client names no principal', () => {
  assert.match(contract.resolution.resolver, /0177/u)
  assert.match(contract.resolution.order, /authority before any identity lookup/u)
  assert.equal(contract.resolution.client_principal, 'never')
  const request = fixture('invitation-create.request.json')
  assert.deepEqual(Object.keys(request).sort(), ['memberMatrixUser', 'requestId', 'role'])
})

test('outward invitations name no Matrix ID and always carry targetHandle', () => {
  for (const name of ['invitation-create.response.json', 'invitation-create-handled.response.json']) {
    const { invitation } = fixture(name)
    assert.ok('targetHandle' in invitation)
    assert.doesNotMatch(JSON.stringify(invitation), /@user-|matrixUser/u)
  }
  assert.equal(fixture('invitation-create.response.json').invitation.targetHandle, null)
})

test('frozen predecessors are protected, not widened', () => {
  assert.match(contract.predecessors['admin.snapshot.v1_3'], /omits handle-less/u)
  assert.match(contract.predecessors['invitation-page.v1_8'], /omits handle-less/u)
  assert.match(contract.predecessors['mutations.v1_3'], /before any change/u)
  assert.equal(contract.predecessors['memberHandle.v1_3'], 'unchanged')
})
