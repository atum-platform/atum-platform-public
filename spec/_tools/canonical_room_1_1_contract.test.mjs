// Additive Start-chat checks for atum.canonical-room/1.1.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const root = 'spec/canonical-room/v1.1'
const read = file => JSON.parse(readFileSync(`${root}/${file}`, 'utf8'))
const contract = read('contract.json')

test('canonical-room/1.1 adds one native database-catalog Start route', () => {
  const route = contract.routes['POST /api/matrix/v1/apps/{slug}/bot/start']
  assert.equal(route.status, 'implemented')
  assert.equal(route.auth, 'owner_mas_native_clients_only')
  assert.equal(route.cache_control, 'no-store')
  assert.equal(route.request, 'app-bot.start.request')
  assert.equal(route.response, 'app-bot.start.response')
  assert.match(route.path_binding, /database_catalog/u)
  assert.equal(contract.base.contract, 'atum.canonical-room/1')
  assert.equal(contract.base.sha256, readFileSync('spec/canonical-room/v1/PINNED-SHA256', 'utf8').trim())
})

test('canonical-room/1.1 freezes the three success states and reasons', () => {
  assert.deepEqual(contract.types.start_unavailable_reason.anyOf.map(value => value.const), [
    'app_unavailable', 'bot_unavailable', 'not_published',
  ])
  const accepted = new Set(contract.fixtures.filter(fixture => fixture.expect === 'accept').map(fixture => fixture.file))
  for (const file of [
    'fixtures/start-ready.response.json',
    'fixtures/start-create.response.json',
    'fixtures/start-app-unavailable.response.json',
    'fixtures/start-bot-unavailable.response.json',
    'fixtures/start-not-published.response.json',
    'fixtures/start-replacement-live.case.json',
    'fixtures/start-replacement-dead.case.json',
    'fixtures/start-replacement-invalid-candidate.case.json',
  ]) assert.ok(accepted.has(file), file)
  const rejected = new Set(contract.fixtures.filter(fixture => fixture.expect === 'reject').map(fixture => fixture.file))
  for (const file of [
    'fixtures/start-owner-injection.request.json',
    'fixtures/start-bot-injection.request.json',
    'fixtures/start-malformed-room.request.json',
    'fixtures/start-unknown-reason.response.json',
    'fixtures/start-create-with-room.response.json',
    'fixtures/start-ready-installation-leak.response.json',
  ]) assert.ok(rejected.has(file), file)
})

test('canonical-room/1.1 pins verification, convergence and non-authority', () => {
  const semantics = JSON.stringify(contract.semantics.start_chat)
  assert.match(semantics, /MAS_bearer/u)
  assert.match(semantics, /database_catalog/u)
  assert.match(semantics, /plain_unencrypted_1_to_1_DM/u)
  assert.match(semantics, /point_in_time_GET/u)
  assert.match(semantics, /join_rule_is_invite_or_knock/u)
  assert.match(semantics, /only_joined_or_invited_members_are_owner_and_bot/u)
  assert.match(semantics, /insert_if_absent/u)
  assert.match(semantics, /losing_client_leaves_its_candidate/u)
  assert.match(semantics, /compare_and_swap/u)
  assert.match(semantics, /rechecks_current_app_approved_version_and_bot_availability/u)
  assert.match(semantics, /30_days/u)
  assert.match(semantics, /never_accepts_disclosure/u)
})

test('canonical-room/1.1 authoring generator has no drift', () => {
  execFileSync(process.execPath, ['spec/canonical-room/author-pack-1.1.mjs', '--check'], { stdio: 'pipe' })
})
