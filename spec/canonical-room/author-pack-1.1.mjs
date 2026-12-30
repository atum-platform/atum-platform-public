#!/usr/bin/env node
// Deterministically author the additive atum.canonical-room/1.1 pack.
//
//   node spec/canonical-room/author-pack-1.1.mjs
//   node spec/canonical-room/author-pack-1.1.mjs --check
//
// The frozen /1 read projection is copied byte for byte. /1.1 adds only the
// native Start-chat arbitration wire; room creation remains a client action.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const baseDir = join(root, 'v1')
const targetDir = join(root, 'v1.1')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const readJson = path => JSON.parse(readFileSync(path, 'utf8'))
const compare = (left, right) => left < right ? -1 : left > right ? 1 : 0
const ref = name => ({ ref: name })
const object = (required, optional, additional = false) => ({ type: 'object', required, ...(optional ? { optional } : {}), additional })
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

const requestId = '28700000-0000-4000-8000-000000000001'
const roomId = '!acmeCanonicalRoom:atum.example'
const botUserId = '@app-acme:atumplatform.com'

function pack() {
  const base = readJson(join(baseDir, 'contract.json'))
  const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
  const contract = structuredClone(base)
  contract.version = '1.1'
  contract.status = 'frozen'
  contract.row = 'Generic app Start chat: server arbitration, client room creation'
  contract.base = {
    contract: 'atum.canonical-room/1',
    path: 'spec/canonical-room/v1',
    sha256: basePin,
    rule: 'additive: every v1 fixture is carried byte for byte and both v1 read projections are unchanged',
  }
  contract.routes['POST /api/matrix/v1/apps/{slug}/bot/start'] = {
    status: 'implemented', auth: 'owner_mas_native_clients_only', cache_control: 'no-store',
    request: 'app-bot.start.request', response: 'app-bot.start.response',
    path_binding: 'slug_is_resolved_from_the_database_catalog; the_body_names_no_bot_installation_subject_or_owner',
  }
  contract.types.app_version = { type: 'string', min: 1, max: 100, pattern: '[!-~]+' }
  contract.types.matrix_user_id = { type: 'string', min: 4, max: 1024, pattern: '@[!-9;-~]+:[!-~]+' }
  contract.types.start_unavailable_reason = { anyOf: [
    { const: 'app_unavailable' }, { const: 'bot_unavailable' }, { const: 'not_published' },
  ] }
  contract.types.app_bot_start_request = object({ requestId: ref('uuid') }, {
    appVersion: ref('app_version'), roomId: ref('matrix_room_id'),
  })
  contract.types.app_bot_start_response = { anyOf: [
    object({ state: { const: 'ready' }, roomId: ref('matrix_room_id'), botUserId: ref('matrix_user_id') }),
    object({ state: { const: 'create' }, botUserId: ref('matrix_user_id') }),
    object({ state: { const: 'unavailable' }, reason: ref('start_unavailable_reason') }),
  ] }
  contract.types.start_existing_room_proof = { anyOf: [{ const: 'verified' }, { const: 'invalid' }] }
  contract.types.start_candidate_room_proof = { anyOf: [
    { const: 'verified' }, { const: 'invalid' }, { const: 'not_checked' },
  ] }
  contract.types.start_replacement_outcome = { anyOf: [
    { const: 'keep' }, { const: 'replace' }, { const: 'refuse' },
  ] }
  contract.types.app_bot_start_replacement_case = object({
    caseId: { type: 'string', min: 1, max: 80, pattern: '[a-z][a-z0-9_-]*' },
    existingRoomId: ref('matrix_room_id'), candidateRoomId: ref('matrix_room_id'),
    existingProof: ref('start_existing_room_proof'), candidateProof: ref('start_candidate_room_proof'),
    outcome: ref('start_replacement_outcome'), winnerRoomId: ref('matrix_room_id'),
  })
  contract.directions.start_owner_to_platform = { forbidden_fields: [
    'owner', 'ownerId', 'ownerPrincipal', 'principal', 'user', 'userId', 'bot', 'botId', 'botUserId',
    'installation', 'installationId', 'subject', 'subjectId', 'pairwiseSubject', 'appId', 'app_id', 'slug',
    '*secret*', '*credential*', '*password*', '*token*', '*authorization*', 'apiKey', 'api_key', 'endpoint', 'url',
  ] }
  contract.directions.start_platform_to_owner = { forbidden_fields: [
    'owner', 'ownerId', 'ownerPrincipal', 'principal', 'user', 'userId', 'app', 'appId', 'app_id', 'slug',
    'installation', 'installationId', 'subject', 'subjectId', 'pairwiseSubject', 'executor', 'executorId',
    'lease', 'leaseId', 'leaseToken', 'roomAccessToken', 'roomEventId', 'roomHistory', 'roomMembers',
    'mappingOwner', 'mappingPrincipal', 'mappingAppId', 'internalMapping', '*metadata*', '*secret*',
    '*credential*', '*password*', '*token*', '*authorization*', 'apiKey', 'api_key', 'endpoint', 'url',
  ] }
  contract.directions.start_replacement_case = { forbidden_fields: [] }
  contract.messages['app-bot.start.request'] = { direction: 'start_owner_to_platform', schema: ref('app_bot_start_request') }
  contract.messages['app-bot.start.response'] = { direction: 'start_platform_to_owner', schema: ref('app_bot_start_response') }
  contract.messages['app-bot.start.replacement.case'] = { direction: 'start_replacement_case', schema: ref('app_bot_start_replacement_case') }
  contract.amendments = [
    'A1: adds one native owner POST for generic app-bot Start chat',
    'A2: the server arbitrates one canonical room while the client creates an unencrypted direct room',
    'A3: the app, bot, owner, installation and subject remain server-derived',
  ]
  contract.semantics.start_chat = {
    identity: 'the_owner_principal_and_native_transport_are_derived_from_the_MAS_bearer; browser_clients_are_not_admitted',
    app_resolution: 'the_path_slug_is_resolved_against_the_database_catalog_and_never_against_a_compiled_slug_list',
    request: 'requestId_is_the_idempotency_key; appVersion_is_an_optional_non_authoritative_compatibility_hint; roomId_is_the_only_optional_candidate',
    existing: 'a_recorded_canonical_room_returns_ready_with_the_published_bot_user;_without_a_candidate_this_is_an_unproven_lookup_not_a_fresh_room_proof',
    absent: 'without_a_canonical_room_the_platform_returns_create_and_the_client_creates_a_plain_unencrypted_1_to_1_DM_marks_it_is_direct_invites_the_bot_then_repeats_the_same_requestId_with_roomId',
    verification: 'a_room_proof_is_a_point_in_time_GET_of_current_Synapse_state;_the_authenticated_owner_created_and_joined_it;_the_join_rule_is_invite_or_knock;_the_only_joined_or_invited_members_are_owner_and_bot;_the_bot_is_joined_or_invited;_the_room_is_not_encrypted_tombstoned_or_a_space',
    verification_limits: 'the_point_in_time_proof_does_not_interpret_room_v12_additional_creators_or_power_levels_and_does_not_guarantee_state_after_the_GET',
    arbitration: 'recording_is_insert_if_absent;_a_concurrent_existing_winner_is_returned_as_ready_and_the_losing_client_leaves_its_candidate',
    adoption: 'an_existing_verified_plaintext_preferred_DM_may_be_supplied_and_become_canonical;_clients_do_not_create_a_duplicate_when_they_have_one',
    replacement: 'no_candidate_or_the_same_candidate_returns_ready_unproven_without_room_I/O;_a_client_that_knows_the_canonical_room_is_dead_must_propose_a_new_DM_candidate;_a_different_candidate_rechecks_the_existing_canonical_at_most_once;_a_valid_existing_room_wins_without_checking_the_candidate;_an_invalid_existing_room_plus_valid_candidate_compare_and_swap_replaces_the_exact_old_mapping_and_records_old_to_new;_an_invalid_candidate_is_refused',
    second_phase: 'candidate_commit_rechecks_current_app_approved_version_and_bot_availability_before_insert_or_replace',
    retention: 'private_start_request_and_replacement_replay_evidence_is_pruned_after_30_days_by_the_existing_authenticated_maintenance_cron',
    unavailable: 'only_app_unavailable_bot_unavailable_or_not_published_are_success_envelope_reasons',
    authority: 'opening_never_accepts_disclosure_links_an_account_creates_an_installation_or_authorizes_a_turn',
    errors: 'malformed_requests_changed_idempotency_input_and_failed_room_verification_use_the_existing_no_store_Matrix_HTTP_error_envelope_not_an_unavailable_success',
  }

  const additions = {
    'fixtures/start-create.request.json': ['app-bot.start.request', 'accept', { requestId }],
    'fixtures/start-existing-room.request.json': ['app-bot.start.request', 'accept', { requestId, appVersion: '2.4.1', roomId }],
    'fixtures/start-owner-injection.request.json': ['app-bot.start.request', 'reject', { requestId, ownerPrincipal: '28700000-0000-4000-8000-000000000002' }, 'forbidden_field'],
    'fixtures/start-bot-injection.request.json': ['app-bot.start.request', 'reject', { requestId, botUserId }, 'forbidden_field'],
    'fixtures/start-malformed-room.request.json': ['app-bot.start.request', 'reject', { requestId, roomId: 'room:atum.example' }, 'pattern'],
    'fixtures/start-ready.response.json': ['app-bot.start.response', 'accept', { state: 'ready', roomId, botUserId }],
    'fixtures/start-create.response.json': ['app-bot.start.response', 'accept', { state: 'create', botUserId }],
    'fixtures/start-app-unavailable.response.json': ['app-bot.start.response', 'accept', { state: 'unavailable', reason: 'app_unavailable' }],
    'fixtures/start-bot-unavailable.response.json': ['app-bot.start.response', 'accept', { state: 'unavailable', reason: 'bot_unavailable' }],
    'fixtures/start-not-published.response.json': ['app-bot.start.response', 'accept', { state: 'unavailable', reason: 'not_published' }],
    'fixtures/start-unknown-reason.response.json': ['app-bot.start.response', 'reject', { state: 'unavailable', reason: 'try_again' }, 'variant'],
    'fixtures/start-create-with-room.response.json': ['app-bot.start.response', 'reject', { state: 'create', botUserId, roomId }, 'variant'],
    'fixtures/start-ready-installation-leak.response.json': ['app-bot.start.response', 'reject', { state: 'ready', roomId, botUserId, installationId: '28700000-0000-4000-8000-000000000003' }, 'forbidden_field'],
    'fixtures/start-replacement-live.case.json': ['app-bot.start.replacement.case', 'accept', {
      caseId: 'live_canonical_wins', existingRoomId: roomId, candidateRoomId: '!candidate:atum.example',
      existingProof: 'verified', candidateProof: 'not_checked', outcome: 'keep', winnerRoomId: roomId,
    }],
    'fixtures/start-replacement-dead.case.json': ['app-bot.start.replacement.case', 'accept', {
      caseId: 'dead_canonical_replaced', existingRoomId: roomId, candidateRoomId: '!candidate:atum.example',
      existingProof: 'invalid', candidateProof: 'verified', outcome: 'replace', winnerRoomId: '!candidate:atum.example',
    }],
    'fixtures/start-replacement-invalid-candidate.case.json': ['app-bot.start.replacement.case', 'accept', {
      caseId: 'invalid_candidate_refused', existingRoomId: roomId, candidateRoomId: '!candidate:atum.example',
      existingProof: 'invalid', candidateProof: 'invalid', outcome: 'refuse', winnerRoomId: roomId,
    }],
  }
  contract.fixtures = [...base.fixtures, ...Object.entries(additions).map(([file, [message, expect, value, violation]]) => (
    { file, message, expect, ...(violation ? { violation } : {}) }
  ))].sort((left, right) => compare(left.file, right.file))
  contract.pack_files = ['README.md', 'contract.json', ...contract.fixtures.map(entry => entry.file)].sort(compare)

  const readme = [
    '# `atum.canonical-room/1.1`: generic app Start chat', '',
    'This frozen additive pack carries every `atum.canonical-room/1` fixture byte-for-byte. It adds one native owner route: `POST /api/matrix/v1/apps/{slug}/bot/start`. The server arbitrates the canonical room; the native client creates a room only when instructed.', '',
    '## Wire', '',
    'The strict JSON body is `{requestId, appVersion?, roomId?}`. `requestId` is a UUID idempotency key. `appVersion` is an optional bounded compatibility hint and grants no authority. `roomId` is the only candidate the client may name. The authenticated owner and native caller class come from the MAS bearer, while the path slug is resolved from the database catalog. The client never supplies an app id, bot, bot user, installation, subject, disclosure, link, or turn authority.', '',
    'A successful response is exactly one of:', '',
    '- `{state:"ready", roomId, botUserId}` — a canonical room is selected. On a call without a candidate this is an unproven lookup, not a fresh room proof.',
    '- `{state:"create", botUserId}` — none exists. Create a plain, unencrypted 1:1 DM, set `is_direct`, invite `botUserId`, then repeat the same `requestId` with the resulting `roomId`.',
    '- `{state:"unavailable", reason}` — `reason` is one of `app_unavailable`, `bot_unavailable`, or `not_published`.', '',
    'Malformed input, changed idempotency input, and a failed room proof use the existing no-store Matrix HTTP error envelope; they are not `unavailable` success states.', '',
    '## Verification and arbitration', '',
    'A room proof is point-in-time current state from the GET-only Synapse admin state endpoint. The `m.room.create` sender is the MAS owner, who is joined; the join rule is `invite` or `knock`; the only joined or invited users are that owner and the resolved published bot; the bot is joined or invited; and the room is neither encrypted, tombstoned, nor a space. Existing verified plaintext-preferred DMs can therefore be adopted without creating a duplicate. The proof does not interpret room-v12 `additional_creators` or power levels, does not establish exclusive creation or current control, and does not guarantee that state remains valid after the GET.', '',
    'The private database transition is insert-if-absent. Concurrent candidates converge on one winner. Every caller receives the winning room in `ready`; a losing client leaves its candidate and opens the winner. No candidate, or the same room as the winner, returns `ready` unproven without room verification. A client that determines its canonical room is dead must create or choose a new plain DM and propose it as `roomId`; a no-candidate call cannot repair the mapping. For a different candidate, the platform re-verifies the existing canonical room once. A valid canonical room wins without candidate I/O. If the canonical room is invalid and the candidate verifies, SQL compare-and-swaps the exact old mapping and records the old-to-new replacement; an invalid candidate is refused. The candidate commit rechecks app/version/bot availability. Private request and replacement replay evidence is retained for 30 days and pruned by authenticated maintenance. Opening a chat never accepts disclosure, links an account, creates identity authority, or authorizes a turn.', '',
    'Run `pnpm verify:canonical-room-contract` for both independent pack validators, deterministic author checks, behavior tests, and the `@atum/protocol` mirror.', '',
  ].join('\n')

  const files = new Map([['README.md', Buffer.from(readme, 'utf8')], ['contract.json', Buffer.from(json(contract), 'utf8')]])
  for (const entry of base.fixtures) files.set(entry.file, readFileSync(join(baseDir, entry.file)))
  for (const [file, [, , value]] of Object.entries(additions)) files.set(file, Buffer.from(json(value), 'utf8'))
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
else console.log(`${check ? 'checked' : 'wrote'} atum.canonical-room/1.1 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
