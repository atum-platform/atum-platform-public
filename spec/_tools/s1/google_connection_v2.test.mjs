// atum.google-connection/2 must agree with the frozen /1 pack it builds on, with the 0290 grant
// and with the hydrate helper it describes. Relationships only: no copied fixture body.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const pin = dir => readFileSync(`${dir}/PINNED-SHA256`, 'utf8').trim()
const bytes = path => readFileSync(path)

const DIR = 'spec/google-connection/v2'
const BASE = 'spec/google-connection/v1'
const pack = read(`${DIR}/contract.json`)
const base = read(`${BASE}/contract.json`)

const isRecord = value => value !== null && typeof value === 'object' && !Array.isArray(value)
function walk(value, visit, path = '$') {
  visit(value, path)
  if (Array.isArray(value)) value.forEach((item, index) => walk(item, visit, `${path}[${index}]`))
  else if (isRecord(value)) for (const [key, item] of Object.entries(value)) walk(item, visit, `${path}.${key}`)
}
const fixtureValue = entry => read(`${DIR}/${entry.file}`)

test('2 is pinned on the frozen 1 and leaves every 1 byte alone', () => {
  assert.equal(pack.contract_id, 'atum.google-connection')
  assert.equal(pack.version, 2)
  assert.equal(pack.base.contract, 'atum.google-connection/1')
  assert.equal(pack.base.sha256, pin(BASE))
  assert.deepEqual(pack.pack_files, [...pack.pack_files].sort())
})

test('every 1 route, message name, direction and state machine is kept', () => {
  assert.deepEqual(pack.routes, base.routes)
  assert.deepEqual(Object.keys(pack.directions).filter(name => name !== 'controller_to_turn_sandbox'),
    Object.keys(base.directions))
  for (const name of Object.keys(base.messages)) assert.ok(name in pack.messages, name)
  assert.deepEqual(pack.state_machines, base.state_machines)
})

test('the 13 scopes of 0290 are the whole grant, in the production order', () => {
  const scopes = pack.types.google_scope.enum
  assert.equal(scopes.length, 13)
  const before = read(`${BASE}/fixtures/status-ready.response.json`).scopes
  assert.equal(before.length, 7)
  assert.deepEqual(scopes.slice(0, 7), before)
  assert.equal(new Set(scopes).size, scopes.length)
  assert.deepEqual(pack.messages['google.token.response'].schema.required.scopes, pack.types.scope_set)
  assert.deepEqual(pack.types.scope_set, { type: 'array', items: { ref: 'google_scope' }, min: 13, max: 13, unique: true })
  const ready = fixtureValue(pack.fixtures.find(entry => entry.file.endsWith('status-ready.response.json')))
  assert.deepEqual(ready.scopes, scopes)
  const scoped = fixtureValue(pack.fixtures.find(entry => entry.file.endsWith('token.response.json')))
  assert.deepEqual(scoped.scopes, scopes)
  assert.equal(read(`${DIR}/fixtures/ready-scopes.vectors.json`).count, scopes.length)
})

test('the hydrate credentials are exactly the two names the helper writes', () => {
  const names = Object.keys(pack.types.hydrate_credentials.required).sort()
  assert.deepEqual(names, ['google_client_secret.json', 'google_token.json'])
  assert.deepEqual(pack.types.turn_credential_name.enum.sort(), names)
  assert.equal(pack.parameters.turn_credential_names, names.length)
  assert.equal(pack.types.turn_credential.required.maxBytes.const, pack.parameters.turn_credential_max_bytes)
  for (const entry of pack.fixtures.filter(item => item.message === 'google.hydrate.credentials')) {
    const body = fixtureValue(entry)
    if (entry.expect === 'accept') assert.deepEqual(Object.keys(body).sort(), names)
  }
})

test('the turn token file is 0600, at most one hour, and carries only the non-secret placeholder', () => {
  const file = pack.types.google_token_file
  assert.equal(file.required.type.const, 'authorized_user')
  assert.equal(file.required.refresh_token.const, 'atum-cloud-managed')
  assert.equal(file.required.client_id.const, 'atum-cloud-managed')
  assert.equal(file.required.client_secret.const, 'atum-cloud-managed')
  assert.equal(file.required.token_uri.const, 'https://oauth2.googleapis.com/token')
  const credentials = read(`${DIR}/fixtures/turn-credential.vectors.json`)
  assert.equal(credentials.maxLifetimeMs, 3_600_000)
  assert.equal(credentials.turnMaxMs, 3_600_000)
  for (const credential of credentials.credentials) {
    assert.equal(credential.path, 'hermes_home_root')
    assert.equal(credential.mode, 0o600)
    assert.equal(credential.durable, 'none')
    assert.equal(credential.inHomeFiles, false)
    assert.equal(credential.inArchiveFiles, false)
    assert.equal(credential.inExport, false)
    assert.equal(credential.modelContext, 'absent')
    assert.equal(credential.fileToolRead, 'denied')
    assert.equal(credential.toolOutput, 'redacted')
    assert.equal(credential.answer, 'redacted')
    assert.ok(credential.lifetimeMs <= credentials.turnMaxMs)
  }
})

test('no accepted fixture carries a refresh token or a non-placeholder secret', () => {
  for (const entry of pack.fixtures.filter(item => item.expect === 'accept' && item.message !== 'google.wire-negative.vectors')) {
    walk(fixtureValue(entry), (value, path) => {
      if (isRecord(value) && 'refreshToken' in value) assert.fail(`${entry.file}${path} names refreshToken`)
      if (isRecord(value) && 'refresh_token' in value) assert.equal(value.refresh_token, 'atum-cloud-managed', `${entry.file}${path}`)
    })
  }
  const negative = read(`${DIR}/fixtures/wire-negative.vectors.json`).vectors
  for (const vector of negative) assert.equal(vector.refreshToken, 'absent', vector.wire)
  const leaked = pack.fixtures.find(entry => entry.file.endsWith('wire-negative-refresh-leak.json'))
  assert.equal(leaked.expect, 'reject')
  assert.equal(leaked.violation, 'variant')
})

test('the custody rows keep the refresh credential only as database ciphertext', () => {
  const rows = read(`${DIR}/fixtures/custody.vectors.json`).vectors
  assert.equal(rows.length, 4)
  assert.deepEqual(rows.map(row => row.location), ['database', 'shell_memory', 'controller_memory', 'turn_sandbox'])
  assert.equal(rows.filter(row => row.refreshCredential === 'sealed_ciphertext').length, 1)
  assert.equal(rows.find(row => row.location === 'database').maxTtlMs, 0)
  const sandbox = rows.find(row => row.location === 'turn_sandbox')
  assert.equal(sandbox.refreshCredential, 'absent')
  assert.equal(sandbox.accessCredential, 'turn_file_0600')
  assert.equal(sandbox.durable, 'none')
  assert.ok(sandbox.maxTtlMs <= 3_600_000)
  assert.notEqual(base.types.custody_vector, undefined)
  assert.deepEqual(base.state_machines, pack.state_machines)
})

test('the /1 sandbox custody row is still the /1 statement, unchanged', () => {
  const old = read(`${BASE}/fixtures/custody.vectors.json`).vectors.find(row => row.location === 'sandbox')
  assert.equal(old.accessCredential, 'absent')
  assert.equal(old.refreshCredential, 'absent')
  const replacement = pack.fixtures.find(entry => entry.file === 'fixtures/custody.vectors.json')
  assert.equal(replacement.expect, 'accept')
  assert.equal(replacement.message, 'google.custody.vectors')
})

test('every reject fixture names the violation category the pack records', () => {
  for (const entry of pack.fixtures.filter(item => item.expect === 'reject')) {
    assert.ok(entry.violation, entry.file)
    assert.ok(bytes(`${DIR}/${entry.file}`).length > 0)
  }
})
