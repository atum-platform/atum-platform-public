// Contract 5: owner-private canonical Matrix room read projections.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/canonical-room/v1'
const read = file => JSON.parse(readFileSync(`${root}/${file}`, 'utf8'))
const contract = read('contract.json')

test('canonical-room freezes both owner-only no-store read projections', () => {
  const app = contract.routes['GET /api/matrix/v1/apps/{slug}/bot']
  const agents = contract.routes['GET /api/matrix/v1/agents']
  const webAgents = contract.routes['GET /api/matrix/web/v1/agents']
  for (const route of [app, agents]) {
    assert.equal(route.status, 'contract_first')
    assert.equal(route.auth, 'owner_mas')
    assert.equal(route.cache_control, 'no-store')
  }
  assert.equal(app.request, 'app-bot.status.request')
  assert.equal(app.response, 'app-bot.status.response')
  assert.equal(agents.request, 'agents.list.request')
  assert.equal(agents.response, 'agents.list.response')
  assert.equal(webAgents.auth, 'owner_browser')
  assert.equal(webAgents.request, agents.request)
  assert.equal(webAgents.response, agents.response)
  assert.match(webAgents.mirror, /exact_same_projection/u)
  assert.match(app.path_binding, /server_side/u)
})

test('canonical-room requires explicit mapped-or-null fields and preserves agent order', () => {
  const room = contract.types.matrix_room_id
  assert.deepEqual(room, { type: 'string', min: 4, max: 1024, pattern: '![!-9;-~]+:[!-~]+' })
  assert.deepEqual(contract.types.app_bot_status.required.profile, { const: 'atum.app-bot-status/1' })
  assert.deepEqual(contract.types.app_bot_status.required.room_id, { anyOf: [{ ref: 'matrix_room_id' }, { type: 'null' }] })
  assert.deepEqual(contract.types.agent_row.required.agentPrincipal, { ref: 'uuid' })
  assert.deepEqual(contract.types.agent_row.required.roomId, { anyOf: [{ ref: 'matrix_room_id' }, { type: 'null' }] })
  assert.equal(contract.types.agents_list.max, undefined)
  const rows = read('fixtures/agents-list-mixed.response.json')
  assert.deepEqual(rows.map(row => row.agentPrincipal), [
    '55000000-0000-4000-8000-000000000001',
    '55000000-0000-4000-8000-000000000002',
  ])
  assert.ok(rows.every(row => row.principal === row.agentPrincipal))
  assert.equal(rows[0].roomId, '!moonCanonicalRoom:atum.example')
  assert.equal(rows[1].roomId, null)
  const withRetired = read('fixtures/agents-list-default-with-retired.response.json')
  assert.equal(withRetired[0].roomId, '!moonCanonicalRoom:atum.example')
  assert.ok(withRetired[0].retired_agents.every(row => !Object.hasOwn(row, 'roomId')))
  assert.match(contract.semantics.room_id.missing, /incompatible/u)
  assert.match(contract.semantics.room_id.null, /never_triggers/u)
})

test('canonical-room fixtures cover malformed fields, identity injection, and privacy fences', () => {
  const rejects = new Set(contract.fixtures.filter(fixture => fixture.expect === 'reject').map(fixture => fixture.file))
  for (const file of [
    'fixtures/app-bot-status-missing-room.response.json',
    'fixtures/app-bot-status-malformed-room.response.json',
    'fixtures/app-bot-status-short-room.response.json',
    'fixtures/app-bot-status-oversized-room.response.json',
    'fixtures/app-bot-status-metadata-secret.response.json',
    'fixtures/app-bot-status-internal-mapping.response.json',
    'fixtures/app-bot-status-room-token.response.json',
    'fixtures/app-bot-status-query-identity.request.json',
    'fixtures/app-bot-status-body-identity.request.json',
    'fixtures/agents-list-missing-room.response.json',
    'fixtures/agents-list-malformed-room.response.json',
    'fixtures/agents-list-oversized-room.response.json',
    'fixtures/agents-list-executor-leak.response.json',
    'fixtures/agents-list-device-lease-leak.response.json',
    'fixtures/agents-list-event-history-leak.response.json',
    'fixtures/agents-list-member-leak.response.json',
  ]) assert.ok(rejects.has(file), file)
  const accepts = new Set(contract.fixtures.filter(fixture => fixture.expect === 'accept').map(fixture => fixture.file))
  assert.ok(accepts.has('fixtures/agents-list-query-identity.request.json'))
  assert.ok(accepts.has('fixtures/agents-list-body-controller.request.json'))
  const inputFence = contract.directions.owner_to_platform.forbidden_fields
  for (const key of ['ownerPrincipal', 'agentPrincipal', 'controllerId', 'appSlug', 'slug', 'roomId', 'room_id', '*token*']) assert.ok(inputFence.includes(key), key)
  const appFence = contract.directions.platform_to_app_owner.forbidden_fields
  for (const key of ['executorId', 'leaseToken', 'roomAccessToken', 'roomEventId', 'roomHistory', 'roomMembers', 'roomContent', 'internalMapping', '*metadata*']) assert.ok(appFence.includes(key), key)
  const agentsFence = contract.directions.platform_to_agents_owner.forbidden_fields
  for (const key of ['executorId', 'deviceId', 'device_id', 'leaseToken', 'eventId', 'members', 'content', 'roomHistory', 'roomMembers', 'roomContent', 'roomAccountData', 'catalog', 'public', 'internalMapping', '*metadata*']) assert.ok(agentsFence.includes(key), key)
  assert.ok(!appFence.includes('device'), 'the additive overlay must not reject established bot.device metadata')
  assert.ok(!agentsFence.includes('agentPrincipal'), 'the agent identity key is part of the existing owner projection')
})

test('canonical-room remains a contract-first, owner-private projection only', () => {
  const semantics = JSON.stringify(contract.semantics)
  assert.match(semantics, /not_room_membership_or_authorization_evidence/u)
  for (const deferred of ['LA10', 'migration', 'write authority', 'repair', 'backfill', 'cleanup', 'room creation', 'race', 'retirement', 'move behavior']) {
    assert.ok(contract.semantics.deferred.includes(deferred), deferred)
  }
  assert.match(semantics, /controller backfill remains outside/u)
  assert.match(semantics, /before_consent_or_link_readiness/u)
  assert.match(semantics, /existing_app_bot_v1_published_metadata_is_not_respecified/u)
  assert.match(semantics, /mapping_key_is_authenticated_owner_plus_resolved_app_id/u)
  assert.match(semantics, /roomId_maps_to_agentPrincipal/u)
  assert.match(semantics, /nested_retired_agents_are_legacy_tombstones/u)
  assert.match(semantics, /agents_routes_ignore_query_and_body_bytes/u)
  assert.match(semantics, /web\/v1\/agents_returns_the_exact_same_owner_projection/u)
  assert.doesNotMatch(semantics, /schedule/u)
})

test('canonical-room authoring generator has no drift', () => {
  execFileSync(process.execPath, ['spec/canonical-room/author-pack.mjs', '--check'], { stdio: 'pipe' })
})
