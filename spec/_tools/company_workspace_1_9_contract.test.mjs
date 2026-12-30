import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-workspace/v1.9'
const contract = JSON.parse(readFileSync(`${root}/contract.json`, 'utf8'))

test('1.9 is additive and capability-gated', () => {
  assert.equal(contract.base.contract, 'atum.company-workspace/1.8')
  assert.equal(contract.selection.value, '1.9')
  assert.equal(contract.selection.response_marker.v1_9, 10)
  assert.equal(contract.capability.name, 'company.email-invitations')
  assert.equal(contract.capability.fail_closed_default, 'verification_required')
})

test('directory privacy cannot be interpreted as account absence', () => {
  assert.match(contract.privacy.directory_hidden, /verified_match/u)
  assert.match(contract.privacy.absent, /authoritative MAS lookup/u)
  const hidden = JSON.parse(readFileSync(`${root}/fixtures/mas-email-hidden.match.json`, 'utf8'))
  const absent = JSON.parse(readFileSync(`${root}/fixtures/mas-email-absent.result.json`, 'utf8'))
  assert.equal(hidden.state, 'verified_match')
  assert.equal(hidden.directoryVisibility, 'hidden')
  assert.equal(absent.state, 'absent')
})

test('the MAS list resource is not itself ownership proof', () => {
  assert.equal(contract.verification.list_resource_is_proof, false)
  assert.match(contract.verification.unproven_behavior, /fail closed/u)
  assert.deepEqual(contract.verification.accepted_proofs,
    ['password_registration', 'upstream_verified_claim', 'privileged_verified_assertion'])
})

test('email-bound links refuse the legacy bearer path', () => {
  assert.equal(contract.legacy.preview, 'email_invite_claim_required')
  assert.equal(contract.legacy.redeem, 'email_invite_claim_required')
  assert.match(contract.legacy.rule, /never use bearer redemption/u)
})

test('outward create fixtures leak no identity or bearer data', () => {
  const response = JSON.parse(readFileSync(`${root}/fixtures/email-invitation.create.response.json`, 'utf8'))
  assert.deepEqual(Object.keys(response).sort(), ['expiresAt', 'invitationId', 'mailStatus', 'replayed', 'schemaVersion', 'state'])
  for (const field of ['email', 'fingerprint', 'matrixUser', 'profile', 'token']) assert.ok(!(field in response))
})
