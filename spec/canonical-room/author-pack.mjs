#!/usr/bin/env node
// Deterministically author the owner-private atum.canonical-room/1 pack.
//
//   node spec/canonical-room/author-pack.mjs
//   node spec/canonical-room/author-pack.mjs --check
//
// This data-only pack reserves no database or Matrix behavior. It freezes the
// two additive owner-read projections for a later, separately activated route.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const targetDir = join(root, 'v1')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const compare = (left, right) => left < right ? -1 : left > right ? 1 : 0
const ref = name => ({ ref: name })
const object = (required, optional, additional) => ({ type: 'object', required, ...(optional ? { optional } : {}), ...(additional === undefined ? {} : { additional }) })
const nullable = schema => ({ anyOf: [schema, { type: 'null' }] })
const digest = files => {
  const hash = createHash('sha256')
  for (const [name, body] of files) {
    const path = Buffer.from(name, 'utf8')
    const pathLength = Buffer.alloc(4)
    const bodyLength = Buffer.alloc(8)
    pathLength.writeUInt32BE(path.length)
    bodyLength.writeBigUInt64BE(BigInt(body.length))
    hash.update(pathLength).update(path).update(bodyLength).update(body)
  }
  return hash.digest('hex')
}

const moon = '55000000-0000-4000-8000-000000000001'
const sol = '55000000-0000-4000-8000-000000000002'
const retired = '55000000-0000-4000-8000-000000000003'
const room = '!moonCanonicalRoom:atum.example'
const oversizedRoom = `!${'a'.repeat(1022)}:b`
const request = { method: 'GET', query: {}, body: null }
const bot = {
  v: 1, user_id: '@app-moon:atumplatform.com', handle: 'moon_bot', display_name: 'Moon',
  avatar: { url: 'https://api.atumplatform.com/specialists/moon-bot.png', sha256: 'a'.repeat(64) },
  device_generation: 1, device: null, state: 'starting', groups: true, consent: 'required',
  disclosure_version: 2, open_route_id: 'chat', open_shared_memory: true, purchase_route_id: 'chat',
}
const appStatus = roomId => ({
  profile: 'atum.app-bot-status/1',
  bot,
  consent: { state: 'required', disclosure_version: 2, locale: null, accepted_at: null },
  link: { state: 'never_linked', ready: false, available: false },
  room_id: roomId,
})
const agents = rows => rows

function pack() {
  const contract = {
    contract_id: 'atum.canonical-room',
    version: 1,
    status: 'frozen',
    row: 'LA Contract 5: owner-private canonical Matrix room read projections',
    routes: {
      'GET /api/matrix/v1/apps/{slug}/bot': {
        status: 'contract_first', auth: 'owner_mas', cache_control: 'no-store',
        request: 'app-bot.status.request', response: 'app-bot.status.response',
        path_binding: 'slug_is_resolved_server_side_to_an_active_app; the request schema intentionally names_no_slug_or_identity',
      },
      'GET /api/matrix/v1/agents': {
        status: 'contract_first', auth: 'owner_mas', cache_control: 'no-store',
        request: 'agents.list.request', response: 'agents.list.response',
      },
      'GET /api/matrix/web/v1/agents': {
        status: 'contract_first', auth: 'owner_browser', cache_control: 'no-store',
        request: 'agents.list.request', response: 'agents.list.response',
        mirror: 'exact_same_projection_as_GET_/api/matrix/v1/agents',
      },
    },
    types: {
      uuid: { type: 'string', pattern: '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' },
      matrix_room_id: { type: 'string', min: 4, max: 1024, pattern: '![!-9;-~]+:[!-~]+' },
      json_value: { anyOf: [
        { type: 'object', additional: ref('json_value') }, { type: 'array', items: ref('json_value') },
        { type: 'string' }, { type: 'integer' }, { type: 'boolean' }, { type: 'null' },
      ] },
      empty_query: object({}),
      owner_get_request: object({ method: { const: 'GET' }, query: ref('empty_query'), body: { type: 'null' } }),
      agents_get_request: object({ method: { const: 'GET' }, query: { type: 'object', required: {}, additional: ref('json_value') }, body: ref('json_value') }),
      app_bot_status: object({ profile: { const: 'atum.app-bot-status/1' }, room_id: nullable(ref('matrix_room_id')) }, undefined, true),
      agent_row: object({ agentPrincipal: ref('uuid'), roomId: nullable(ref('matrix_room_id')) }, undefined, true),
      agents_list: { type: 'array', min: 0, items: ref('agent_row') },
    },
    directions: {
      owner_to_platform: { forbidden_fields: [
        'owner', 'ownerId', 'ownerPrincipal', 'principal', 'user', 'userId', 'agent', 'agentId', 'agentPrincipal',
        'executor', 'executorId', 'controller', 'controllerId', 'app', 'appId', 'appSlug', 'slug', 'roomId', 'room_id',
        '*secret*', '*credential*', '*password*', '*token*', '*authorization*', 'apiKey', 'api_key', 'endpoint', 'url',
      ] },
      agents_ignored_transport: { forbidden_fields: [] },
      platform_to_app_owner: { forbidden_fields: [
        'owner', 'ownerId', 'ownerPrincipal', 'principal', 'agent', 'agentId', 'agentPrincipal', 'executor', 'executorId',
        'controller', 'controllerId', 'lease', 'leaseId', 'leaseToken', 'roomAccessToken', 'roomEventId', 'roomHistory',
        'roomMembers', 'roomContent', 'roomAccountData', 'mappingOwner', 'mappingPrincipal', 'mappingAppId', 'internalMapping',
        '*metadata*', '*secret*', '*credential*', '*password*', '*token*', '*authorization*', 'apiKey', 'api_key', 'endpoint',
      ] },
      platform_to_agents_owner: { forbidden_fields: [
        'owner', 'ownerId', 'ownerPrincipal', 'executor', 'executorId', 'controller', 'controllerId', 'device', 'deviceId',
        'device_id', 'deviceService', 'deviceServiceId', 'lease', 'leaseId', 'leaseToken', 'event', 'eventId', 'history',
        'member', 'members', 'content', 'roomHistory', 'roomMembers', 'roomContent', 'roomAccountData',
        'catalog', 'public', 'appHost', 'internalMapping', '*metadata*', '*secret*',
        '*credential*', '*password*', '*token*', '*authorization*', 'apiKey', 'api_key', 'endpoint',
      ] },
    },
    messages: {
      'app-bot.status.request': { direction: 'owner_to_platform', schema: ref('owner_get_request') },
      'app-bot.status.response': { direction: 'platform_to_app_owner', schema: ref('app_bot_status') },
      'agents.list.request': { direction: 'agents_ignored_transport', schema: ref('agents_get_request') },
      'agents.list.response': { direction: 'platform_to_agents_owner', schema: ref('agents_list') },
    },
    semantics: {
      room_id: {
        exact_format: '^![!-9;-~]+:[!-~]+$', utf8_bytes: { min: 4, max: 1024 },
        legacy_sibling: 'the_existing_app-bot_outcome_input_only_checks_min_3_and_leading_!; canonical_room_output_intentionally_requires_a_full_room_id_with_server_name',
        null: 'no_server_recorded_canonical_mapping; null_never_triggers_discovery_creation_or_fallback',
        missing: 'incompatible_response_not_equivalent_to_null',
        meaning: 'owner_private_routing_metadata_only_not_room_membership_or_authorization_evidence',
      },
      reads: {
        identity: 'MAS_or_browser_authenticated_owner_principal_is_server_derived; app_bot_rejects_query_or_body_identity; agents_routes_ignore_query_and_body_bytes_so_they_never_select_owner_agent_or_controller',
        app_bot: 'path_slug_resolves_server_side_to_an_active_app; mapping_key_is_authenticated_owner_plus_resolved_app_id',
        agents: 'returns_only_the_owners_active_top_level_agents_in_existing_server_order; roomId_maps_to_agentPrincipal_and_is_required_on_every_top_level_row; when_legacy_principal_is_present_it_equals_agentPrincipal; nested_retired_agents_are_legacy_tombstones_and_must_not_acquire_roomId_or_be_used_as_active_mappings',
        web_agents: 'GET_/api/matrix/web/v1/agents_returns_the_exact_same_owner_projection_and_roomId_field_as_the_native_agents_route',
        privacy: 'no_store; canonical_mapping_addition_exposes_only_room_id_or_null_and_no_controller_app_host_or_public_catalog_surface; existing_app_bot_v1_published_metadata_is_not_respecified',
        consent: 'a_mapping_may_be_returned_before_consent_or_link_readiness_but_never_implies_activation_or_authorization',
        compatibility: 'strict_consumers_must_accept_required_additive_room_id_and_roomId_fields_before_server_emission; older_consumers_are_not_activation_safe',
      },
      deferred: 'LA10 implementation, database migration, and all mapping write authority, repair, backfill, cleanup, room creation, race, retirement, and move behavior; controller backfill remains outside this owner-only contract',
    },
  }
  const fixtures = {
    'fixtures/app-bot-status.request.json': ['app-bot.status.request', 'accept', request],
    'fixtures/app-bot-status-mapped.response.json': ['app-bot.status.response', 'accept', appStatus(room)],
    'fixtures/app-bot-status-null.response.json': ['app-bot.status.response', 'accept', appStatus(null)],
    'fixtures/app-bot-status-missing-room.response.json': ['app-bot.status.response', 'reject', { ...appStatus(null), room_id: undefined }, 'missing'],
    'fixtures/app-bot-status-malformed-room.response.json': ['app-bot.status.response', 'reject', appStatus('room:atum.example'), 'variant'],
    'fixtures/app-bot-status-short-room.response.json': ['app-bot.status.response', 'reject', appStatus('!ab'), 'variant'],
    'fixtures/app-bot-status-oversized-room.response.json': ['app-bot.status.response', 'reject', appStatus(oversizedRoom), 'variant'],
    'fixtures/app-bot-status-metadata-secret.response.json': ['app-bot.status.response', 'reject', { ...appStatus(room), mappingMetadata: { secret: 'synthetic-only' } }, 'forbidden_field'],
    'fixtures/app-bot-status-internal-mapping.response.json': ['app-bot.status.response', 'reject', { ...appStatus(room), internalMapping: { owner: moon, appId: 'moon' } }, 'forbidden_field'],
    'fixtures/app-bot-status-room-token.response.json': ['app-bot.status.response', 'reject', { ...appStatus(room), roomAccessToken: 'synthetic-only' }, 'forbidden_field'],
    'fixtures/app-bot-status-query-identity.request.json': ['app-bot.status.request', 'reject', { method: 'GET', query: { ownerPrincipal: moon }, body: null }, 'forbidden_field'],
    'fixtures/app-bot-status-body-identity.request.json': ['app-bot.status.request', 'reject', { method: 'GET', query: {}, body: { appSlug: 'moon' } }, 'forbidden_field'],
    'fixtures/agents-list.request.json': ['agents.list.request', 'accept', request],
    'fixtures/agents-list-mixed.response.json': ['agents.list.response', 'accept', agents([
      { principal: moon, agentPrincipal: moon, display_name: 'Moon', answering: 'local', roomId: room },
      { principal: sol, agentPrincipal: sol, display_name: 'Sol', answering: 'cloud', roomId: null },
    ])],
    'fixtures/agents-list-default-with-retired.response.json': ['agents.list.response', 'accept', agents([{
      principal: moon, agentPrincipal: moon, display_name: 'Moon', answering: 'local', roomId: room,
      retired_agents: [{ principal: retired, matrixUser: '@retired:atum.example' }],
    }])],
    'fixtures/agents-list-empty.response.json': ['agents.list.response', 'accept', agents([])],
    'fixtures/agents-list-missing-room.response.json': ['agents.list.response', 'reject', agents([{ agentPrincipal: moon, display_name: 'Moon' }]), 'missing'],
    'fixtures/agents-list-malformed-room.response.json': ['agents.list.response', 'reject', agents([{ agentPrincipal: moon, roomId: 'not-a-room' }]), 'variant'],
    'fixtures/agents-list-oversized-room.response.json': ['agents.list.response', 'reject', agents([{ agentPrincipal: moon, roomId: oversizedRoom }]), 'variant'],
    'fixtures/agents-list-executor-leak.response.json': ['agents.list.response', 'reject', agents([{ agentPrincipal: moon, roomId: room, executorId: moon }]), 'forbidden_field'],
    'fixtures/agents-list-device-lease-leak.response.json': ['agents.list.response', 'reject', agents([{ agentPrincipal: moon, roomId: room, deviceId: 'synthetic-device', leaseToken: 'synthetic-only' }]), 'forbidden_field'],
    'fixtures/agents-list-event-history-leak.response.json': ['agents.list.response', 'reject', agents([{ agentPrincipal: moon, roomId: room, eventId: '$synthetic', history: [] }]), 'forbidden_field'],
    'fixtures/agents-list-member-leak.response.json': ['agents.list.response', 'reject', agents([{ agentPrincipal: moon, roomId: room, members: ['@synthetic:atum.example'] }]), 'forbidden_field'],
    'fixtures/agents-list-query-identity.request.json': ['agents.list.request', 'accept', { method: 'GET', query: { agentPrincipal: moon }, body: null }],
    'fixtures/agents-list-body-controller.request.json': ['agents.list.request', 'accept', { method: 'GET', query: {}, body: { controllerId: moon } }],
  }
  contract.fixtures = Object.entries(fixtures).map(([file, [message, expect, value, violation]]) => ({ file, message, expect, ...(violation ? { violation } : {}) })).sort((left, right) => compare(left.file, right.file))
  contract.pack_files = ['README.md', 'contract.json', ...contract.fixtures.map(entry => entry.file)].sort(compare)
  const readme = [
    '# `atum.canonical-room/1`: owner-private canonical Matrix room reads', '',
    'This frozen data-only pack reserves two additive owner-read projections. It does not create, discover, migrate, write, repair, backfill, clean up, retire, or move a Matrix room or mapping.', '',
    '## Routes and identity', '',
    '`GET /api/matrix/v1/apps/{slug}/bot` adds required `room_id`; both `GET /api/matrix/v1/agents` and its mirrored `GET /api/matrix/web/v1/agents` owner route add required camel-case `roomId` to every active top-level agent row. All are owner reads with `Cache-Control: no-store`. The authenticated principal is server-derived. The app slug comes only from the server-resolved path and must resolve to an active app.', '',
    'The app-bot route already rejects query/body identity injection. The established native and web agent-list reads instead ignore query and body bytes; those bytes never select an owner, agent, or controller, and this data-only pack does not introduce a new 400. The fixtures intentionally lock that asymmetry.', '',
    'The fixtures model the existing response envelopes as open compatibility carriers while freezing the existing profile/agent binding and required mapping field. `roomId` is required only on active top-level rows; nested `retired_agents` tombstones remain legacy metadata, never gain a room mapping, and are never active targets. A missing required field is incompatible, never null. Existing strict consumers must accept these additive fields before server emission.', '',
    '## Room value and privacy', '',
    'A canonical room is either null or a full Matrix room ID matching `^![!-9;-~]+:[!-~]+$`, with 4 through 1024 UTF-8 bytes. The permitted characters are ASCII, so the pack checker’s character bounds are byte-equivalent. The legacy app-bot outcome input only checks length/leading `!`; Contract 5 intentionally requires a server-qualified ID for the new canonical output and LA10 must use the canonical validator there. Null means the server has no recorded mapping; it never authorizes discovery, creation, or fallback.', '',
    'This is owner-private routing metadata only. Its presence does not prove room membership, consent/link readiness, app activation, or any other authorization. A mapping may be returned before consent or link readiness. The canonical-room addition exposes only the room ID or null: no controller/app-host/public-catalog projection, access token, credential, executor, lease, event, history, member/content, or internal mapping metadata. The established `atum.app-bot-status/1` envelope remains an open compatibility carrier, including the already-published `bot` metadata; this overlay does not redefine or expand it.', '',
    '## Scope boundary', '',
    'There is no controller directory or controller backfill in this pack. Database migration, mapping writes, repair/backfill/cleanup, room creation, races, retirement, move behavior, and LA10 runtime implementation are explicitly deferred. Older native, web, and mobile consumers are not activation-safe until they accept the required additive fields and explicit null.', '',
    'Run `pnpm verify:canonical-room-contract` to execute both independent validators, deterministic generation check, and behavior tests.', '',
  ].join('\n')
  const files = new Map([['README.md', Buffer.from(readme, 'utf8')], ['contract.json', Buffer.from(json(contract), 'utf8')]])
  for (const [file, [, , value]] of Object.entries(fixtures)) files.set(file, Buffer.from(json(value), 'utf8'))
  return files
}

function walk(dir) {
  if (!existsSync(dir)) return []
  return readdirSync(dir, { withFileTypes: true }).flatMap(entry => {
    const path = join(dir, entry.name)
    return entry.isDirectory() ? walk(path) : [relative(targetDir, path).replaceAll('\\\\', '/')]
  })
}

const files = pack()
const ordered = [...files.entries()].sort(([left], [right]) => compare(left, right))
const expected = new Map([...ordered, ['PINNED-SHA256', Buffer.from(`${digest(ordered)}\n`, 'utf8')]])
let failed = false
for (const [file, body] of expected) {
  const path = join(targetDir, file)
  if (check) {
    if (!existsSync(path) || !readFileSync(path).equals(body)) { console.error(`drift: ${file}`); failed = true }
  } else { mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, body) }
}
for (const file of walk(targetDir)) if (!expected.has(file)) { console.error(`unexpected file: ${file}`); failed = true }
if (failed) process.exitCode = 1
else console.log(`${check ? 'checked' : 'wrote'} atum.canonical-room/1 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
