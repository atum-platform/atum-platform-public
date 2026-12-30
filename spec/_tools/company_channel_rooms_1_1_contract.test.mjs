import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
const contract = JSON.parse(readFileSync('spec/company-channel-rooms/v1.1/contract.json', 'utf8'))

test('room plans carry exact admission, exclusion, unresolved and possible-grant sets', () => {
  assert.match(contract.plan.sets, /complete exact sets/u)
  assert.deepEqual(contract.plan.generations, ['companyGeneration', 'channelGeneration', 'planGeneration'])
  assert.match(contract.plan.uncertain, /possible grants until witnessed banned/u)
})

test('unresolved admissions cannot block exclusions', () => {
  assert.match(contract.plan.exclusions, /processed even when another desired admission is unresolved/u)
  const plan = JSON.parse(readFileSync('spec/company-channel-rooms/v1.1/fixtures/room-plan.response.json', 'utf8'))
  assert.equal(plan.exclusions.length, 1)
  assert.equal(plan.unresolvedAdmissions.length, 1)
  assert.equal(plan.possibleGrants[0].source, 'uncertain')
})

test('R1 overlap pins possible grants and witnessed completion', () => {
  assert.ok(contract.r1_compatibility.includes('pending and uncertain invitations count as possible live grants'))
  assert.ok(contract.r1_compatibility.includes('unmapped admission does not block exclusions'))
  assert.match(contract.completion.rule, /possible-grant witness/u)
  assert.match(contract.completion.retention, /at most 100 exclusions/u)
  assert.ok(contract.fixtures.some(item => item.file.includes('a1-multi-room-final-witness') && item.expect === 'accept'))
  assert.ok(contract.fixtures.some(item => item.file.includes('a3-mapped-exclusion-pending-unmapped') && item.expect === 'accept'))
})

test('reconciliation cannot skip readback witnesses', () => {
  const machine = contract.state_machines.reconciliation
  assert.deepEqual(machine.initial, ['planned'])
  assert.deepEqual(machine.terminal, ['complete'])
  assert.equal(machine.transitions.some(([from, to]) => from === 'effects_started' && to === 'complete'), false)
  assert.ok(contract.fixtures.some(item => item.file.endsWith('room-reconciled-missing-witness.request.json') && item.expect === 'reject' && item.violation === 'invariant'))
  assert.ok(contract.fixture_relations.some(relation => relation.id === 'room_reconcile_missing.possible_grants_witnessed'))
})
