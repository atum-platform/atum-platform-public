// Contract 4: deterministic additive agent-profile list projection.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const baseRoot = 'spec/agent-presentation/v1'
const packRoot = 'spec/agent-presentation/v1.1'
const base = read(`${baseRoot}/contract.json`)
const contract = read(`${packRoot}/contract.json`)
const native = read(`${packRoot}/fixtures/profiles-list-native.response.json`)
const controller = read(`${packRoot}/fixtures/profiles-list-controller.response.json`)
const duplicateNames = read(`${packRoot}/fixtures/profiles-list-native-duplicate-mac-names.response.json`)
const cloudOnly = read(`${packRoot}/fixtures/profiles-list-native-cloud-only-holder.response.json`)

function hasAtMostOneLeaseHolder(response) {
  return response.agents.every(agent => agent.placement.failoverOrder.filter(entry => entry.leaseHolder).length <= 1)
}

function hasExactlyOneCloud(response) {
  return response.agents.every(agent => agent.placement.failoverOrder.filter(entry => entry.kind === 'cloud').length === 1)
}

test('agent-presentation 1.1 pins the exact base and carries every v1 fixture byte-for-byte', () => {
  assert.equal(contract.base.contract, 'atum.agent-presentation/1')
  assert.equal(contract.base.path, baseRoot)
  assert.equal(contract.base.sha256, readFileSync(`${baseRoot}/PINNED-SHA256`, 'utf8').trim())
  for (const file of base.pack_files.filter(file => file.startsWith('fixtures/'))) {
    assert.deepEqual(readFileSync(`${packRoot}/${file}`), readFileSync(`${baseRoot}/${file}`), file)
  }
  assert.equal(contract.messages['presentation.snapshot'].schema.required.profile.const, 'atum.agent-presentation/1')
  assert.equal('placement' in contract.messages['presentation.snapshot'].schema.required, false)
})

test('agent-presentation 1.1 closes the request, native, and controller list forms', () => {
  assert.deepEqual(contract.routes.operations['POST /agent-profiles list'], ['profiles.list.native.request', 'profiles.list.native'])
  assert.deepEqual(contract.routes.operations['POST /cloud/controller/executors/{executorId}/profiles list'], ['profiles.list.request', 'profiles.list.controller'])
  assert.deepEqual(contract.messages['profiles.list.request'].schema, { ref: 'profiles_list_request' })
  assert.deepEqual(contract.types.profiles_list_request, { type: 'object', required: { operation: { const: 'list' } } })
  assert.deepEqual(contract.messages['profiles.list.native.request'].schema, { ref: 'native_profiles_list_request' })
  assert.deepEqual(contract.types.native_profiles_list_request, {
    type: 'object', required: { originPrincipal: { ref: 'uuid' }, request: { ref: 'profiles_list_request' } },
  })
  assert.deepEqual(Object.keys(contract.messages['profiles.list.native'].schema.required).sort(), ['agents', 'originIsMain', 'originPrincipal'])
  assert.deepEqual(Object.keys(contract.messages['profiles.list.controller'].schema.required).sort(), ['agents', 'executorId', 'originIsMain', 'originPrincipal'])
  assert.equal(contract.types.native_agent_profile.optional, undefined)
  assert.deepEqual(contract.types.controller_agent_profile.optional, { matrixUser: { ref: 'matrix_user' } })
  assert.deepEqual(contract.types.matrix_user, { type: 'string', min: 4, max: 1024, pattern: String.raw`@[^:\s]+:[^\s]+` })
  assert.equal(contract.messages['profiles.list.native'].schema.required.agents.max, 100)
  assert.equal(contract.messages['profiles.list.controller'].schema.required.agents.max, 100)
  assert.equal(contract.messages['profiles.list.native'].schema.required.agents.min, 1)
  assert.equal(contract.messages['profiles.list.controller'].schema.required.agents.min, 1)
  assert.deepEqual(contract.types.placement, {
    type: 'object', required: { failoverOrder: { type: 'array', min: 1, max: 65, items: { ref: 'failover_entry' } } },
  })
  assert.equal(contract.types.placement.required.failoverOrder.unique, undefined, 'duplicate Mac display names are valid')
  assert.deepEqual(contract.types.failover_entry.anyOf, [
    { type: 'object', required: { kind: { const: 'cloud' }, online: { type: 'boolean' }, leaseHolder: { type: 'boolean' } } },
    { type: 'object', required: { kind: { const: 'mac' }, name: { type: 'string', min: 1, max: 64 }, online: { type: 'boolean' }, leaseHolder: { type: 'boolean' } } },
  ])
  for (const profile of ['native_agent_profile', 'controller_agent_profile']) {
    assert.deepEqual(Object.keys(contract.types[profile].required).sort(), [
      'avatarUrl', 'definitionRevision', 'displayName', 'identityRevision', 'isMain', 'placement', 'principal', 'title',
    ])
    assert.equal(contract.types[profile].required.title.ref, 'title')
    assert.equal(contract.types[profile].required.avatarUrl.ref, 'https_url')
  }
})

test('agent-presentation 1.1 fixtures cover safe title and placement projections', () => {
  for (const response of [native, controller, duplicateNames, cloudOnly]) {
    const originAgent = response.agents.find(agent => agent.principal === response.originPrincipal)
    assert.ok(originAgent)
    assert.equal(response.originIsMain, originAgent.isMain)
    assert.equal(hasAtMostOneLeaseHolder(response), true)
    assert.equal(hasExactlyOneCloud(response), true)
    assert.ok(response.agents.some(agent => agent.title === null))
  }
  assert.ok(native.agents.some(agent => typeof agent.title === 'string'))
  assert.ok(native.agents.some(agent => agent.placement.failoverOrder[0].kind === 'cloud' && agent.placement.failoverOrder[1].kind === 'mac'))
  assert.ok(native.agents.some(agent => agent.placement.failoverOrder[0].leaseHolder === false && agent.placement.failoverOrder[1].leaseHolder === true))
  assert.ok(native.agents.some(agent => agent.placement.failoverOrder.every(entry => entry.leaseHolder === false)))
  assert.equal(controller.agents[0].matrixUser, '@moon:atum.example')
  assert.equal('matrixUser' in native.agents[0], false)
  assert.equal(duplicateNames.agents[0].placement.failoverOrder.filter(entry => entry.kind === 'mac' && entry.name === 'Studio Mac').length, 2)
  assert.deepEqual(cloudOnly.agents[0].placement.failoverOrder, [{ kind: 'cloud', online: true, leaseHolder: true }])
  const doubleHolder = structuredClone(native)
  doubleHolder.agents[0].placement.failoverOrder[0].leaseHolder = true
  assert.equal(hasAtMostOneLeaseHolder(doubleHolder), false, 'the generic pack grammar cannot express this cross-array cardinality')
  const doubleCloud = structuredClone(cloudOnly)
  doubleCloud.agents[0].placement.failoverOrder.push({ kind: 'cloud', online: false, leaseHolder: false })
  assert.equal(hasExactlyOneCloud(doubleCloud), false, 'the generic pack grammar cannot express per-variant cardinality')
  assert.match(contract.semantics.profile_list.lease_holder, /at_most_one_true/u)
  assert.equal(contract.semantics.placement.cloud_cardinality, 'exactly_one_cloud_entry_per_failoverOrder')
  assert.match(contract.semantics.profile_list.online_scope, /not_dispatch_authority/u)
})

test('agent-presentation 1.1 keeps input and output hidden-field fences explicit', () => {
  const requestFence = contract.directions.profiles_list_request.forbidden_fields
  for (const key of ['title', 'placement', 'online', 'leaseHolder', 'failoverOrder', 'owner', 'role', 'isMain', 'executorId', 'deviceId', '*secret*', '*api_key*', 'endpoint']) {
    assert.ok(requestFence.includes(key), key)
  }
  assert.equal(requestFence.includes('originPrincipal'), false, 'native origin is caller-named then re-authorized')
  assert.match(contract.semantics.profile_list.native_request_envelope, /SQL_reauthorizes/u)
  const nativeFence = contract.directions.provider_to_native.forbidden_fields
  for (const key of ['executorId', 'deviceId', 'deviceServiceId', 'destinationId', 'matrixUser', 'matrixDeviceId', 'policyRevision', 'leaseToken', 'leaseExpiry', 'leaseExpiresAt', 'reason', 'diagnostic', 'eligible', 'stable', 'activity', '*token*', 'endpoint']) {
    assert.ok(nativeFence.includes(key), key)
  }
  const controllerFence = contract.directions.provider_to_controller.forbidden_fields
  for (const key of ['deviceServiceId', 'destinationId', 'policyRevision', 'leaseToken', 'eligible', 'stable', 'activity', '*token*']) {
    assert.ok(controllerFence.includes(key), key)
  }
  const rejects = new Set(contract.fixtures.filter(fixture => fixture.expect === 'reject').map(fixture => fixture.file))
  for (const file of [
    'fixtures/profiles-list-title-injection.request.json',
    'fixtures/profiles-list-native-owner-injection.request.json',
    'fixtures/profiles-list-placement-injection.request.json',
    'fixtures/profiles-list-owner-role-injection.request.json',
    'fixtures/profiles-list-executor-device-injection.request.json',
    'fixtures/profiles-list-secret-injection.request.json',
    'fixtures/profiles-list-placement-unknown-kind.response.json',
    'fixtures/profiles-list-placement-cloud-name.response.json',
    'fixtures/profiles-list-placement-mac-no-name.response.json',
    'fixtures/profiles-list-placement-nonboolean.response.json',
    'fixtures/profiles-list-placement-unknown-field.response.json',
    'fixtures/profiles-list-native-matrix-user.response.json',
    'fixtures/profiles-list-native-executor-leak.response.json',
    'fixtures/profiles-list-native-device-leak.response.json',
    'fixtures/profiles-list-native-lease-token-leak.response.json',
    'fixtures/profiles-list-native-reason-leak.response.json',
    'fixtures/profiles-list-controller-lease-leak.response.json',
  ]) assert.ok(rejects.has(file), file)
})

test('agent-presentation 1.1 authoring generator has no drift', () => {
  execFileSync(process.execPath, ['spec/agent-presentation/author-pack.mjs', '--check'], { stdio: 'pipe' })
})
