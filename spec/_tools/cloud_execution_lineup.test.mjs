// atum.cloud-execution/1.10 must describe exactly the policy rows model-choice/1.2 publishes.
// Relationships only: no model-name or count snapshots.
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const pin = dir => readFileSync(`${dir}/PINNED-SHA256`, 'utf8').trim()
const canonical = value => Array.isArray(value) ? `[${value.map(canonical).join(',')}]`
  : value !== null && typeof value === 'object'
    ? `{${Object.entries(value).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0)
      .map(([key, child]) => `${JSON.stringify(key)}:${canonical(child)}`).join(',')}}`
    : JSON.stringify(value)

const policy = read('spec/model-choice/v1.2/fixtures/policy-map.json')
const policyDigest = createHash('sha256').update(canonical(policy)).digest('hex')
const pack = read('spec/cloud-execution/v1.10/contract.json')
const variants = pack.types.managed_lineup_grant.anyOf.map(v => v.required)
const byAlias = new Map(variants.map(v => [v.alias.const, v]))
const rowFor = alias => policy.models.find(m => m.alias === (alias === 'default' ? policy.defaultModel : alias))

test('every grant variant carries its policy row, and every policy row has a variant', () => {
  for (const [alias, grant] of byAlias) {
    const row = rowFor(alias)
    assert.ok(row, `${alias}: policy row`)
    assert.equal(grant.model.const, row.alias)
    assert.equal(grant.policyDigest.const, policyDigest)
    assert.equal(grant.contextBudget.const, row.contextBudget)
    assert.equal(grant.outputBudget.const, row.outputBudget)
    assert.equal(grant.maxTurnMicroProtons.max, row.maxTurnMicroProtons)
    assert.deepEqual(grant.effort.enum, row.efforts)
    assert.deepEqual(grant.aliases.items.const, alias)
  }
  for (const row of policy.models) assert.ok(byAlias.has(row.alias), `${row.alias}: grant variant`)
  assert.ok(byAlias.has('default'), 'the unsaved-agent alias is dispatchable')
})

test('no variant can exceed the dispatch ceiling, and the previous policy digest is refused', () => {
  const ceiling = pack.types.managed_lineup_grant.anyOf[0].required.ceilingMicroProtons.max
  for (const grant of variants) assert.ok(grant.maxTurnMicroProtons.max <= ceiling)
  const stale = pack.fixtures.find(f => f.file.endsWith('managed-lineup-previous-digest.response.json'))
  assert.equal(stale.expect, 'reject')
  assert.notEqual(JSON.parse(readFileSync(`spec/cloud-execution/v1.10/${stale.file}`, 'utf8')).grants.model.policyDigest, policyDigest)
})

test('1.10 is pinned on 1.9 and depends on the policy pack it quotes', () => {
  assert.equal(pack.base.sha256, pin('spec/cloud-execution/v1.9'))
  const dep = pack.dependencies.find(d => d.contract === 'atum.model-choice/1.2')
  assert.equal(dep.sha256, pin('spec/model-choice/v1.2'))
})
