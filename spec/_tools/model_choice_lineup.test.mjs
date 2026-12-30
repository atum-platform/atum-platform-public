import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const canonical = value => Array.isArray(value) ? `[${value.map(canonical).join(',')}]`
  : value !== null && typeof value === 'object'
    ? `{${Object.entries(value).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0)
      .map(([key, child]) => `${JSON.stringify(key)}:${canonical(child)}`).join(',')}}`
    : JSON.stringify(value)
const decimal = value => {
  const [whole, fraction = ''] = String(value).split('.')
  assert.match(whole, /^(?:0|[1-9][0-9]*)$/u)
  assert.match(fraction, /^[0-9]{0,8}$/u)
  return BigInt(whole) * 100_000_000n + BigInt((fraction + '00000000').slice(0, 8))
}
const ceilDiv = (value, divisor) => (value + divisor - 1n) / divisor
const policy = read('spec/model-choice/v1.2/fixtures/policy-map.json')
const evidence = read('spec/model-choice/v1.2/fixtures/openrouter-catalog-evidence.json')
const contract12 = read('spec/model-choice/v1.2/contract.json')
const contract13 = read('spec/model-choice/v1.3/contract.json')

test('LU-R1 policy rows are fully evidenced and stay under the unchanged turn ceiling', () => {
  assert.equal(createHash('sha256').update(canonical(policy)).digest('hex'), '489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0')
  assert.ok(policy.models.some(model => model.alias === policy.defaultModel))
  assert.equal(new Set(policy.models.map(model => model.alias)).size, policy.models.length)
  for (const model of policy.models) {
    assert.doesNotMatch(model.providerModel, /(?:^~|latest|:batch)/u, `${model.alias}: moving/batch provider id`)
    const captured = evidence.models.find(row => row.id === model.providerModel)
    assert.ok(captured, `${model.alias}: evidence`)
    assert.equal(captured.canonical, model.providerCanonical)
    assert.equal(captured.providerContextBudget, model.providerContextBudget)
    assert.equal(captured.providerOutputLimit, model.providerOutputLimit)
    assert.deepEqual(captured.inputModalities, model.inputModalities)
    assert.ok(model.efforts.every(effort => captured.efforts.includes(effort)))
    assert.ok(model.contextBudget + model.outputBudget <= model.providerContextBudget)
    const raw = BigInt(model.contextBudget) * decimal(model.inputUsdPerMtok)
      + BigInt(model.outputBudget) * decimal(model.outputUsdPerMtok)
    const microUsd = ceilDiv(raw * 12_000n, 100_000_000n * 10_000n)
    const hold = microUsd * 40_500n
    assert.equal(hold, BigInt(model.maxTurnMicroProtons), `${model.alias}: maximum hold`)
    assert.ok(hold <= 20_000_000_000n, `${model.alias}: dispatch ceiling`)
  }
  assert.equal(evidence.fullCatalogSha256, '572b1c16944f5296346e9da58d4c82b0743e8768714d61eaeb6e7238edbcc08d')
})

test('1.3 pins 1.2 and carries every 1.2 fixture byte for byte', () => {
  assert.equal(contract13.base.sha256, readFileSync('spec/model-choice/v1.2/PINNED-SHA256', 'utf8').trim())
  for (const file of contract12.pack_files.filter(name => name.startsWith('fixtures/'))) {
    assert.deepEqual(readFileSync(`spec/model-choice/v1.3/${file}`), readFileSync(`spec/model-choice/v1.2/${file}`), file)
  }
  assert.deepEqual(contract13.parameters, {
    default_daily_protons: 200_000,
    unlimited_daily_protons: 0,
    warning_percent: 80,
    day_boundary_timezone: 'Asia/Ho_Chi_Minh',
    counted_spend: 'atum_billed_only'
  })
})
