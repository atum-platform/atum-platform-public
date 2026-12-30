import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-channel-rooms/v1.3'
const contract = JSON.parse(readFileSync(`${root}/contract.json`, 'utf8'))

test('1.3 is an additive manager avatar successor', () => {
  assert.equal(contract.base.contract, 'atum.company-channel-rooms/1.2')
  assert.equal(contract.plan.schemaVersion, 4)
  assert.equal(contract.plan.old_managers, 'continue on exact 1.2')
})

test('channel plans carry MXC identity while conversations do not inherit it', () => {
  const channel = JSON.parse(readFileSync(`${root}/fixtures/channel-plan.response.json`, 'utf8'))
  const conversation = JSON.parse(readFileSync(`${root}/fixtures/conversation-plan.response.json`, 'utf8'))
  assert.match(channel.metadata.avatarUri, /^mxc:\/\//u)
  assert.equal(channel.metadata.avatarRevision, 3)
  assert.equal(conversation.metadata.avatarUri, null)
  assert.equal(conversation.metadata.avatarRevision, 0)
})

test('the manager acknowledges the exact avatar revision after its Matrix state write', () => {
  const plan = JSON.parse(readFileSync(`${root}/fixtures/channel-plan.response.json`, 'utf8'))
  const receipt = JSON.parse(readFileSync(`${root}/fixtures/channel-reconciled.request.json`, 'utf8'))
  assert.equal(receipt.avatarRevision, plan.metadata.avatarRevision)
  assert.match(contract.reconciliation.write, /m\.room\.avatar/u)
  assert.match(contract.reconciliation.order, /read back/u)
})
