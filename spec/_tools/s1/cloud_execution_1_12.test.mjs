// atum.cloud-execution/1.12 must be the additive turn-sandbox statement over the frozen 1.11
// daily-cap pack, and must agree with atum.google-connection/2 about the credential it carries.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const pin = dir => readFileSync(`${dir}/PINNED-SHA256`, 'utf8').trim()
const bytes = path => readFileSync(path)

const DIR = 'spec/cloud-execution/v1.12'
const BASE = 'spec/cloud-execution/v1.11'
const GOOGLE = 'spec/google-connection/v2'
const pack = read(`${DIR}/contract.json`)
const base = read(`${BASE}/contract.json`)
const google = read(`${GOOGLE}/contract.json`)

test('1.12 is pinned on 1.11 and carries every 1.11 fixture byte for byte', () => {
  assert.equal(pack.contract_id, 'atum.cloud-execution')
  assert.equal(pack.version, '1.12')
  assert.equal(pack.base.contract, 'atum.cloud-execution/1.11')
  assert.equal(pack.base.sha256, pin(BASE))
  assert.deepEqual(pack.pack_files, [...pack.pack_files].sort())
  for (const entry of base.fixtures) {
    assert.ok(pack.pack_files.includes(entry.file), entry.file)
    assert.deepEqual(bytes(`${DIR}/${entry.file}`), bytes(`${BASE}/${entry.file}`), entry.file)
  }
})

test('the dependency graph keeps 1 and adds the truthful 2', () => {
  assert.equal(pack.dependencies.find(d => d.contract === 'atum.google-connection/1')?.sha256, pin('spec/google-connection/v1'))
  assert.equal(pack.dependencies.find(d => d.contract === 'atum.google-connection/2')?.sha256, pin(GOOGLE))
})

test('A15 states the file facts and A16 states the closed environment', () => {
  const text = pack.amendments.filter(a => ['A15', 'A16'].includes(a.id)).map(a => a.change).join('\n')
  for (const fact of ['google_token.json', 'google_client_secret.json', '0600', '16384',
    'at-most-one-hour', '13 scopes', 'credentials', 'model context', 'redacted'])
    assert.ok(text.includes(fact), fact)
  assert.match(text, /gains no Google or credential name/u)
  for (const name of ['ATUM_GOOGLE_FENCE_ROUTE', 'ATUM_GOOGLE_LATCHED', 'ATUM_GOOGLE_TOOLS_URL', 'ATUM_GOOGLE_TOOLS_TOKEN'])
    assert.ok(text.includes(name), name)
  assert.ok(text.includes('superseded'))
})

test('the sandbox may hold exactly the two derived capabilities', () => {
  const vectors = read(`${DIR}/fixtures/sandbox-capability.vectors.json`).vectors
  assert.deepEqual(vectors.map(vector => vector.capability).sort(), ['google_access_token_file', 'model_grant'])
  assert.deepEqual(vectors.map(vector => vector.channel).sort(), ['closed_environment', 'hydrate_credentials_header'])
  for (const vector of vectors) {
    assert.equal(vector.durable, 'none')
    assert.equal(vector.boundToTurn, true)
    assert.equal(vector.inModelContext, false)
  }
  const refused = pack.fixtures.find(entry => entry.file.endsWith('sandbox-capability-durable.vectors.json'))
  assert.equal(refused.expect, 'reject')
  assert.equal(refused.violation, 'variant')
})

test('the turn file names and scopes match atum.google-connection/2', () => {
  const ours = read(`${DIR}/fixtures/google-turn-file.vectors.json`).credentials.map(item => item.name).sort()
  const theirs = Object.keys(google.types.hydrate_credentials.required).sort()
  assert.deepEqual(ours, theirs)
  assert.equal(google.parameters.turn_credential_max_bytes, 16_384)
  for (const credential of read(`${DIR}/fixtures/google-turn-file.vectors.json`).credentials) {
    assert.equal(credential.mode, 0o600)
    assert.equal(credential.durable, 'none')
    assert.equal(credential.inHomeFiles, false)
    assert.equal(credential.inArchiveFiles, false)
    assert.equal(credential.inExport, false)
    assert.equal(credential.modelContext, 'absent')
  }
  const vector = read(`${DIR}/fixtures/google-turn-file.vectors.json`)
  assert.ok(vector.maxLifetimeMs <= vector.turnMaxMs)
  assert.equal(vector.turnMaxMs, 3_600_000)
})

test('no accepted capability or credential is durable', () => {
  for (const entry of pack.fixtures.filter(item => item.expect === 'accept')) {
    const value = read(`${DIR}/${entry.file}`)
    for (const vector of value.vectors ?? []) {
      if ('durable' in vector) assert.equal(vector.durable, 'none', entry.file)
    }
    for (const credential of value.credentials ?? []) assert.equal(credential.durable, 'none', entry.file)
  }
})

test('the carried 1.8 Google environment vectors remain the frozen base, superseded by A16', () => {
  const vectors = read(`${DIR}/fixtures/google-sandbox-env.vectors.json`).vectors
  assert.equal(vectors.length, 4)
  assert.ok(base.types.google_env_vector)
  assert.equal(pack.types.google_env_vector.required.sandboxPersistence.const, 'none')
})
