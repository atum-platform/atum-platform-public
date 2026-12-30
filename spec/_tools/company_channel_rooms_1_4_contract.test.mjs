import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root='spec/company-channel-rooms/v1.4'
const contract=JSON.parse(readFileSync(`${root}/contract.json`,'utf8'))

test('1.4 adds an exact role-gated room mention set',()=>{
  const plan=JSON.parse(readFileSync(`${root}/fixtures/channel-plan.response.json`,'utf8'))
  const receipt=JSON.parse(readFileSync(`${root}/fixtures/channel-reconciled.request.json`,'utf8'))
  assert.equal(contract.base.contract,'atum.company-channel-rooms/1.3')
  assert.equal(contract.plan.schemaVersion,5)
  assert.deepEqual(receipt.roomMentionUserIds,plan.roomMentionUserIds)
  assert.equal(contract.power_levels.room_mention,50)
})

test('company conversations never gain a room-wide mention audience',()=>{
  const plan=JSON.parse(readFileSync(`${root}/fixtures/conversation-plan.response.json`,'utf8'))
  assert.deepEqual(plan.roomMentionUserIds,[])
})
