import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
const contract = JSON.parse(readFileSync('spec/company-workspace/v1.4/contract.json', 'utf8'))

test('C2 authority is admission-scoped and visibility is immutable', () => {
  assert.equal(contract.authority.key, '(company, channel, member, membershipAdmissionEpoch)')
  assert.match(contract.authority.visibility, /^immutable/u)
  assert.ok(contract.authority.non_grants.includes('admin rank'))
  assert.match(contract.audience.effective, /active channel admission/u)
  assert.match(contract.audience.private, /no metadata/u)
})

test('the protected default and migration rules are shared with legacy routes', () => {
  assert.equal(contract.default_channel.systemKey, 'default')
  assert.equal(contract.default_channel.legacy_enforcement, true)
  assert.ok(contract.default_channel.rules.includes('cannot leave'))
  assert.ok(contract.default_channel.rules.includes('cannot archive except company retirement'))
  assert.match(contract.migration.existing, /public forever/u)
  assert.equal(contract.migration.new_members, 'default channel only')
})

test('old clients see only admitted public channels and never widen privacy', () => {
  assert.match(contract.compatibility.old_directory, /admitted public channels only/u)
  assert.match(contract.compatibility.old_private, /omitted even when admitted/u)
  assert.match(contract.compatibility.security, /current server audience/u)
  assert.match(contract.compatibility.legacy_mutations, /1\.1 create\/archive\/restore/u)
  assert.match(contract.concurrency.legacy_routes, /under the channel lock/u)
})

test('visibility changes reach the immutable conflict and members expose pending cleanup', () => {
  const change = JSON.parse(readFileSync('spec/company-workspace/v1.4/fixtures/channel-visibility-change.request.json', 'utf8'))
  const refusal = JSON.parse(readFileSync('spec/company-workspace/v1.4/fixtures/error-visibility-immutable.response.json', 'utf8'))
  const members = JSON.parse(readFileSync('spec/company-workspace/v1.4/fixtures/channel-members.response.json', 'utf8'))
  assert.equal(change.operation, 'update_metadata')
  assert.equal(change.visibility, 'private')
  assert.equal(refusal.details.reason, 'channel_visibility_immutable')
  assert.ok(members.members.some(member => member.state === 'revoking'))
})

test('admission traces cover join, witnessed invitation withdrawal, leave, removal and re-entry', () => {
  const fixtures = contract.fixtures.filter(item => item.machine === 'channel_admission')
  assert.equal(fixtures.filter(item => item.expect === 'accept').length, 10)
  assert.equal(fixtures.filter(item => item.expect === 'reject').length, 2)
  const events = new Set()
  for (const fixture of fixtures.filter(item => item.expect === 'accept')) {
    const body = JSON.parse(readFileSync(`spec/company-workspace/v1.4/${fixture.file}`, 'utf8'))
    for (const step of body.steps) events.add(step.event)
  }
  for (const event of ['new_admission', 'public_join', 'private_invite', 'accept', 'decline', 'cancel', 'expire', 'witness_withdrawal', 'leave', 'remove', 'witness_left', 'witness_removed'])
    assert.ok(events.has(event), event)
  assert.match(contract.admissions.public_removal, /may self-join again/u)
})

test('legacy non-create mutations are fenced under the lock or refused closed', () => {
  const fixtures = contract.fixtures.filter(item => item.machine === 'legacy_channel_mutation')
  assert.equal(fixtures.filter(item => item.expect === 'accept').length, 2)
  assert.equal(fixtures.filter(item => item.expect === 'reject').length, 1)
})
