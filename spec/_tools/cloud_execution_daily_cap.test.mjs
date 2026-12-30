// atum.cloud-execution/1.11's daily-cap refusal must agree with the settings it quotes and with
// the pack it amends. Relationships only: no frozen cap default beyond the product parameter.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const pin = dir => readFileSync(`${dir}/PINNED-SHA256`, 'utf8').trim()

const pack = read('spec/cloud-execution/v1.11/contract.json')
const base = read('spec/cloud-execution/v1.10/contract.json')
const settings = read('spec/model-choice/v1.3/contract.json')
const refusal = pack.types.model_daily_cap
const refusalSpend = pack.types.model_daily_spend
const settingsCap = settings.types.daily_cap

test('1.11 is additively pinned on 1.10 and quotes model-choice/1.3', () => {
  assert.equal(pack.base.contract, 'atum.cloud-execution/1.10')
  assert.equal(pack.base.sha256, pin('spec/cloud-execution/v1.10'))
  const dep = pack.dependencies.find(d => d.contract === 'atum.model-choice/1.3')
  assert.ok(dep, 'model-choice/1.3 dependency')
  assert.equal(dep.sha256, pin('spec/model-choice/v1.3'))
  assert.equal(base.types.model_daily_cap, undefined, '1.10 stays unchanged')
})

test('the refusal quotes the same warning, zone and counted spend as the settings', () => {
  assert.equal(refusal.required.timeZone.const, settingsCap.required.timeZone.const)
  assert.equal(refusal.required.warningPercent.const, settingsCap.required.warningPercent.const)
  assert.equal(refusal.required.counts.const, settingsCap.required.counts.const)
  assert.equal(refusal.required.dailyProtons.min, 1)
  assert.equal(settingsCap.required.dailyProtons.min, 0)
})

test('the refusal can name only an enforceable cap, never the uncapped 0', () => {
  const message = pack.messages['managed.admission.refusal']
  assert.deepEqual(Object.keys(message.schema.required).sort(), ['cap', 'reason', 'spend', 'state'])
  assert.equal(message.schema.additional, undefined)
  assert.equal(refusalSpend.required.usedProtons.min, 0)
  assert.deepEqual(refusalSpend.required.day, { type: 'string', min: 10, max: 10, pattern: '[0-9]{4}-[0-9]{2}-[0-9]{2}' })
  const inv = pack.invariants.find(rule => rule.id === 'daily_cap_refusal.at_or_over_cap')
  assert.ok(inv, 'refusal at or over cap')
  assert.deepEqual([inv.op, inv.left, inv.right], ['le', 'cap.dailyProtons', ['spend.usedProtons']])
})

test('every accepted refusal spends at least its cap; the cap-0 vector is admitted', () => {
  const fixtures = pack.fixtures.filter(entry => entry.message === 'managed.admission.refusal' && entry.expect === 'accept')
  assert.ok(fixtures.length >= 2)
  for (const entry of fixtures) {
    const body = read(`spec/cloud-execution/v1.11/${entry.file}`)
    assert.ok(body.spend.usedProtons >= body.cap.dailyProtons, entry.file)
    assert.equal(body.cap.timeZone, 'Asia/Ho_Chi_Minh')
    assert.ok(body.cap.dailyProtons >= 1)
  }
  const vectors = read('spec/cloud-execution/v1.11/fixtures/managed-admission-vectors-daily-cap.json').vectors
  const zero = vectors.find(vector => vector.capProtons === 0)
  assert.equal(zero.outcome, 'admitted')
  const rejected = pack.fixtures.find(entry => entry.file.endsWith('managed-admission-vectors-cap-zero-refusal.json'))
  assert.equal(rejected.expect, 'reject')
  assert.equal(rejected.violation, 'variant')
})

test('every 1.10 fixture is carried and the 1.11 pin covers the new refusal', () => {
  for (const entry of base.fixtures) assert.ok(pack.pack_files.includes(entry.file), entry.file)
  assert.ok(pack.pack_files.includes('fixtures/managed-admission-refusal-daily-cap.response.json'))
  assert.deepEqual(pack.pack_files, [...pack.pack_files].sort())
})
