import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/company-workspace/v1.11'
const contract = JSON.parse(readFileSync(`${root}/contract.json`, 'utf8'))
const fixture = name => JSON.parse(readFileSync(`${root}/fixtures/${name}`, 'utf8'))

test('1.11 reselects only the leave error family', () => {
  assert.equal(contract.base.contract, 'atum.company-workspace/1.10')
  assert.equal(contract.selection.value, '1.11')
  assert.match(contract.selection.route, /\/leave$/u)
  assert.match(contract.selection.success, /schemaVersion 2/u)
  assert.equal(contract.compatibility.non_leave_routes, '1.11 refused before RPC')
})

test('the funded-wallet refusal is closed and carries no wallet data', () => {
  assert.deepEqual(contract.types.leave_refusal_reason.enum, ['last_admin', 'company_wallet_not_empty'])
  assert.deepEqual(fixture('error-wallet-not-empty.response.json'), {
    error: 'matrix_409', details: { reason: 'company_wallet_not_empty' },
  })
  assert.doesNotMatch(JSON.stringify(fixture('error-wallet-not-empty.response.json')), /balance|hold|amount/u)
})
