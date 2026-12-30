import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-workspace/v1.3'
const contract = JSON.parse(readFileSync(`${root}/contract.json`, 'utf8'))

test('1.3 is pinned to 1.2 and preserves earlier schema families', () => {
  const pin = readFileSync('spec/company-workspace/v1.2/PINNED-SHA256', 'utf8').trim()
  assert.equal(contract.base.sha256, pin)
  const base = JSON.parse(readFileSync('spec/company-workspace/v1.2/contract.json', 'utf8'))
  const digest = createHash('sha256')
  for (const file of base.pack_files) {
    const name = Buffer.from(file)
    const body = readFileSync(`spec/company-workspace/v1.2/${file}`)
    const nl = Buffer.alloc(4); nl.writeUInt32BE(name.length)
    const bl = Buffer.alloc(8); bl.writeBigUInt64BE(BigInt(body.length))
    digest.update(nl).update(name).update(bl).update(body)
  }
  assert.equal(digest.digest('hex'), pin)
  assert.deepEqual(contract.compatibility.unchanged_schema_versions, { '1.1': 2, '1.2': 3 })
})

test('the single-owner invariant and atomic transfer are explicit', () => {
  assert.match(contract.authority.owner, /exactly one active human owner/u)
  assert.match(contract.authority.transfer, /target-person quota then company lock/u)
  assert.match(contract.authority.transfer, /former owner stays admin/u)
  assert.match(contract.authority.admin_boundary, /rank never grants private audience/u)
  assert.equal(contract.invariants.find(rule => rule.id === 'admin_snapshot.exactly_one_active_owner').op, 'count_match')
})

test('invitation attempts have one pending state and five terminal outcomes', () => {
  const machine = contract.state_machines.invitation_attempt
  assert.deepEqual(machine.initial, ['pending'])
  assert.deepEqual(machine.terminal, ['accepted', 'declined', 'cancelled', 'expired', 'superseded'])
  assert.equal(contract.invitations.expiry_seconds, 604800)
  assert.match(contract.invitations.resend, /fresh invitation id and expiry/u)
  assert.match(contract.invitations.enforcement, /sweeper is cleanup only/u)
})

test('replay, capabilities, audiences and audit are bounded', () => {
  assert.equal(contract.replay.scope, '(actor, requestId)')
  assert.match(contract.replay.cross_actor, /no stored receipt disclosure/u)
  assert.match(contract.replay.removal, /never revives/u)
  assert.match(contract.replay.reauthorization, /former owner may replay/u)
  assert.match(contract.policy_update.effect, /future channel creation only/u)
  assert.match(contract.capabilities.mutation_rule, /never downgrade and retry a mutation/u)
  assert.equal(contract.audience.outsider.startsWith('nothing'), true)
  assert.ok(contract.audit.excludes.includes('bearer tokens'))
  assert.ok(contract.audit.excludes.includes('message content'))
})

test('accepted and rejected state-machine traces cover every terminal transition', () => {
  const sequences = contract.fixtures.filter(item => item.machine === 'invitation_attempt')
  assert.equal(sequences.filter(item => item.expect === 'accept').length, 5)
  assert.equal(sequences.filter(item => item.expect === 'reject').length, 1)
  const events = new Set()
  for (const fixture of sequences.filter(item => item.expect === 'accept')) {
    const body = JSON.parse(readFileSync(`${root}/${fixture.file}`, 'utf8'))
    for (const step of body.steps) events.add(step.event)
  }
  assert.deepEqual([...events].sort(), ['accept', 'cancel', 'decline', 'expire', 'resend'])
})
