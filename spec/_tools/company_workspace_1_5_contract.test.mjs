import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
const root='spec/company-workspace/v1.5',contract=JSON.parse(readFileSync(`${root}/contract.json`,'utf8'))

test('conversation identity includes company and participant admission epochs',()=>{
  assert.match(contract.identity.key,/company plus canonical sorted/u)
  assert.match(contract.identity.key,/admissionEpoch/u)
  assert.match(contract.identity.cross_scope,/Personal are always distinct/u)
  assert.match(contract.identity.expand,/no copied history or files/u)
})
test('open is atomic and rank grants no access',()=>{
  assert.match(contract.replay.open,/atomic get-or-create/u)
  assert.match(contract.authority.effective,/current conversation participation/u)
  assert.equal(contract.authority.admin,'rank grants nothing')
  assert.match(contract.authority.classification,/never Personal/u)
})
test('canonical open traces converge exact sets and split expanded/readmitted sets',()=>{
  const trace=JSON.parse(readFileSync(`${root}/fixtures/conversation-open.trace.json`,'utf8')).opens
  assert.equal(trace[0].conversationId,trace[1].conversationId)
  assert.notEqual(trace[0].conversationId,trace[2].conversationId)
  assert.notEqual(trace[0].conversationId,trace[3].conversationId)
  assert.notDeepEqual(trace[0].participants,trace[3].participants)
})
test('removal and hidden state never broaden authority',()=>{
  assert.match(contract.removal.matrix,/joined, invited and uncertain/u)
  assert.match(contract.removal.readmission,/restores no old conversation/u)
  assert.equal(contract.hidden.scope,'per user presentation only')
  assert.equal(contract.hidden.authority,'unchanged')
})
test('participant digests and terminal read-only are language-neutral',()=>{
  assert.equal(contract.identity.digest.prefix,'atum.company-conversation-participant-set/1')
  assert.match(contract.identity.digest.encoding,/final LF/u)
  assert.ok(contract.invariants.some(rule=>rule.id==='conversation_open.dm_size'))
  assert.ok(contract.invariants.some(rule=>rule.id==='conversation_open.canonical_order'))
  assert.ok(contract.invariants.some(rule=>rule.id==='conversation_open.digest'))
  assert.equal(contract.state_machines.conversation_lifecycle.transitions.some(([,to,event])=>to==='active'&&event==='restore_participant_set'),false)
})
