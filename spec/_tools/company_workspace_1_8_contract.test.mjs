import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root='spec/company-workspace/v1.8'
const contract=JSON.parse(readFileSync(`${root}/contract.json`,'utf8'))

test('1.8 is additive over the pinned 1.7 pack',()=>{
  assert.equal(contract.base.contract,'atum.company-workspace/1.7')
  assert.equal(contract.selection.value,'1.8')
  assert.equal(contract.selection.response_marker.v1_8,9)
  assert.deepEqual(contract.selection.previous,['1','1.1','1.2','1.3','1.4','1.5','1.6','1.7'])
})

test('limits are explicit and do not advertise 200-member support',()=>{
  assert.equal(contract.limits.company_memberships_current,100)
  assert.equal(contract.limits.company_channels_total,100)
  assert.equal(contract.limits.company_conversations_total,100)
  assert.equal(contract.limits.page_size_max,100)
  assert.match(contract.limits.supported_members_claim,/not supported/u)
  assert.equal(contract.limits.archive_releases_capacity,false)
  assert.equal(contract.limits.hide_releases_capacity,false)
})

test('pagination is opaque, bounded, and reauthorizes every page',()=>{
  assert.equal(contract.pagination.kind,'opaque keyset')
  assert.match(contract.pagination.cursor,/never authority/u)
  assert.match(contract.pagination.authorization,/every page/u)
  assert.match(contract.pagination.complete_read,/nextCursor is null/u)
})

test('channel recovery is exact-attempt, quiet, provider-absent, and never automatic',()=>{
  assert.equal(contract.recovery.quiet_seconds,600)
  assert.equal(contract.recovery.automatic,false)
  assert.match(contract.recovery.proof,/exact abandoned attempt/u)
  assert.match(contract.recovery.late_effect,/neither begin nor bind/u)
  const request=JSON.parse(readFileSync(`${root}/fixtures/channel-create-recovery.request.json`,'utf8'))
  const response=JSON.parse(readFileSync(`${root}/fixtures/channel-create-recovery.response.json`,'utf8'))
  assert.equal(request.providerAbsent,true)
  assert.notEqual(response.abandonedAttemptId,response.attemptId)
})
