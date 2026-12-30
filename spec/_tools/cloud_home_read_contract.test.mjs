import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/cloud-home-read/v1'
const read = file => JSON.parse(readFileSync(`${root}/${file}`, 'utf8'))
const contract = read('contract.json')

test('cloud-home-read freezes the paired owner-only no-store routes', () => {
  const manifest = contract.routes['GET /api/matrix/v1/agents/{agentPrincipal}/cloud-home']
  const file = contract.routes['POST /api/matrix/v1/agents/{agentPrincipal}/cloud-home/file']
  for (const route of [manifest, file]) {
    assert.equal(route.status, 'planned')
    assert.equal(route.auth, 'owner_mas_plus_live_cloud_enrollment_plus_current_owner_mac_v2_lease')
    assert.equal(route.cache_control, 'no-store')
  }
  assert.match(contract.rollout.contract_first, /enabled together/u)
  assert.match(contract.rollout.over_bound_home, /matrix_409\/home_too_large/u)
  assert.match(contract.rollout.activation, /explicit owner go/u)
})

test('cloud-home-read freezes exact hard bounds and immutable binding rules', () => {
  assert.deepEqual(contract.parameters, {
    maximum_files: 4000,
    maximum_path_utf8_bytes: 512,
    maximum_file_bytes: 8388608,
    maximum_total_bytes: 67108864,
    maximum_base64_characters: 11184812,
  })
  assert.deepEqual(contract.types.manifest.required.files, {
    type: 'array', items: { ref: 'file_entry' }, min: 0, max: 4000, unique: true,
  })
  const rules = new Map(contract.semantic_rules.map(rule => [rule.id, rule.rule]))
  assert.match(rules.get('committed_only'), /latest committed generation/u)
  assert.match(rules.get('immutable_binding'), /never substitute/u)
  assert.match(rules.get('plaintext_digest'), /decoded standard-base64 plaintext/u)
  assert.match(rules.get('bounds'), /matrix_409\/home_too_large/u)
  assert.match(rules.get('namespace'), /stripping exactly one leading hermes\//u)
})

test('cloud-home-read fixtures cover path, size, digest, generation, and authorization failures', () => {
  const files = new Set(contract.fixtures.map(fixture => fixture.file))
  for (const file of [
    'fixtures/bounds-too-many.case.json',
    'fixtures/bounds-at-limits.case.json',
    'fixtures/manifest-duplicate.response.json',
    'fixtures/manifest-file-too-large.response.json',
    'fixtures/error-home-too-large.response.json',
    'fixtures/validation-absolute-path.case.json',
    'fixtures/validation-backslash-path.case.json',
    'fixtures/validation-nul-path.case.json',
    'fixtures/validation-empty-segment.case.json',
    'fixtures/validation-dot-segment.case.json',
    'fixtures/validation-dotfile.case.json',
    'fixtures/validation-root.case.json',
    'fixtures/validation-path-too-long.case.json',
    'fixtures/validation-total-overflow.case.json',
    'fixtures/validation-duplicate-path-different-metadata.case.json',
    'fixtures/validation-content-base64.case.json',
    'fixtures/validation-digest-mismatch.case.json',
    'fixtures/validation-stale-generation.case.json',
    'fixtures/validation-path-mismatch.case.json',
    'fixtures/validation-manifest-binding.case.json',
    'fixtures/authorization-foreign-owner.case.json',
    'fixtures/authorization-no-enrollment.case.json',
    'fixtures/authorization-no-mac-lease.case.json',
    'fixtures/path-mapping-memory.case.json',
    'fixtures/path-mapping-soul-excluded.case.json',
  ]) assert.ok(files.has(file), file)
  assert.deepEqual(read('fixtures/bounds-too-many.case.json'), {
    caseId: 'too_many', fileCount: 4001, pathUtf8Bytes: 512,
    fileBytes: 8388608, totalBytes: 67108864, expected: 'home_too_large',
  })
  assert.deepEqual(read('fixtures/path-mapping-memory.case.json'), {
    caseId: 'memory', committedPath: 'hermes/memories/MEMORY.md',
    apiPath: 'memories/MEMORY.md', included: true,
  })
})

test('cloud-home-read keeps storage, lease, identity, and secret fields outside the wire', () => {
  const input = contract.directions.owner_to_platform.forbidden_fields
  for (const field of ['ownerPrincipal', 'agentPrincipal', 'executorId', 'deviceId', 'leaseToken', 'bucketKey', 'objectKey', 'encryptionKey', '*token*']) {
    assert.ok(input.includes(field), field)
  }
  const manifest = contract.directions.platform_to_owner_manifest.forbidden_fields
  for (const field of ['bucketKey', 'objectKey', 'storageKey', 'encryptionKey', 'manifestKey', 'content', '*credential*']) {
    assert.ok(manifest.includes(field), field)
  }
  assert.match(contract.semantic_rules.find(rule => rule.id === 'privacy').rule, /content\/path\/digest logging/u)
})

test('cloud-home-read authoring generator has no drift', () => {
  execFileSync(process.execPath, ['spec/cloud-home-read/author-pack.mjs', '--check'], { stdio: 'pipe' })
})
