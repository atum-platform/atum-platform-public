#!/usr/bin/env node
// Deterministically author the additive atum.agent-routines/1.1 pack.
//
//   node spec/agent-routines/author-pack.mjs
//   node spec/agent-routines/author-pack.mjs --check
//
// This data-only authoring tool copies every v1 fixture byte-for-byte.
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
const id = '22800000-0000-4000-8000-000000000003'
const request = suffix => `22800000-0000-4000-8000-0000000000${suffix}`
const ref = name => ({ ref: name })
const object = required => ({ type: 'object', required })
const command = (operation, fields = {}) => ({ profile: 'atum.agent-routine-command/1', operation, ...fields })
const result = (operation, fields = {}) => ({ profile: 'atum.agent-routine-command-result/1', operation, ...fields })
const compareText = (left, right) => left < right ? -1 : left > right ? 1 : 0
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
const routine = ({ revision = 3, ...fields } = {}) => ({
  id, title: 'Every six hours', instruction: 'Check the queue.',
  schedule: { kind: 'interval', everyHours: 6 }, timezone: 'Asia/Ho_Chi_Minh',
  enabled: true, notifications: true, revision, nextRunAt: 1800021600000, lastRun: null, ...fields,
})

function pack() {
  const base = readJson(join(baseDir, 'contract.json'))
  const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
  const contract = structuredClone(base)
  contract.version = '1.1'
  contract.row = 'Contract 3: agent routines interval and executor commands'
  contract.base = {
    contract: 'atum.agent-routines/1', path: 'spec/agent-routines/v1', sha256: basePin,
    rule: 'additive: every v1 fixture is carried byte for byte; 1.1 adds interval schedules and authenticated executor routine commands',
  }
  contract.routes.operations['POST /cloud/controller/executors/{executorId}/routines/commands'] = ['agent-routine.command', 'agent-routine.command-result']
  contract.amendments = [
    'A1: interval schedules use elapsed UTC hours and retain phase from scheduled instants',
    'A2: authenticated executor commands are closed, identity-free request and result forms',
    'A3: the legacy gate is authoritative; the cron-spawn guard remains sandbox-side consumer behavior, not an authority fence',
  ]
  contract.types.interval_hours = { type: 'integer', min: 1, max: 8760 }
  contract.types.schedule.anyOf.push(object({ kind: { const: 'interval' }, everyHours: ref('interval_hours') }))
  contract.types.agent_routine_command = { anyOf: [
    object({ profile: { const: 'atum.agent-routine-command/1' }, operation: { const: 'list' } }),
    object({ profile: { const: 'atum.agent-routine-command/1' }, operation: { const: 'create' }, requestId: ref('uuid'), title: ref('title'), instruction: ref('instruction'), schedule: ref('schedule'), timezone: ref('timezone'), enabled: { type: 'boolean' }, notifications: { type: 'boolean' } }),
    object({ profile: { const: 'atum.agent-routine-command/1' }, operation: { const: 'update' }, requestId: ref('uuid'), routineId: ref('uuid'), expectedRevision: ref('revision'), title: ref('title'), instruction: ref('instruction'), schedule: ref('schedule'), timezone: ref('timezone'), enabled: { type: 'boolean' }, notifications: { type: 'boolean' } }),
    object({ profile: { const: 'atum.agent-routine-command/1' }, operation: { const: 'run' }, requestId: ref('uuid'), routineId: ref('uuid'), expectedRevision: ref('revision') }),
    object({ profile: { const: 'atum.agent-routine-command/1' }, operation: { const: 'delete' }, requestId: ref('uuid'), routineId: ref('uuid'), expectedRevision: ref('revision') }),
  ] }
  contract.types.agent_routine_command_result = { anyOf: [
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { const: 'list' }, serverTime: ref('millis'), legacyState: { enum: ['unknown', 'clear', 'present'] }, routines: { type: 'array', min: 0, max: 64, unique: true, items: ref('routine') } }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { const: 'create' }, routine: ref('routine') }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { const: 'update' }, routine: ref('routine') }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { const: 'run' }, routine: ref('routine') }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { const: 'delete' }, outcome: { const: 'deleted' }, routineId: ref('uuid'), revision: ref('revision') }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { enum: ['list', 'create', 'update', 'run', 'delete'] }, outcome: { const: 'refused' }, reason: { enum: ['request_conflict', 'legacy_schedules_present', 'quota', 'not_found', 'denied'] } }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { enum: ['update', 'run', 'delete'] }, outcome: { const: 'refused' }, reason: { const: 'revision_conflict' }, revision: ref('revision') }),
    object({ profile: { const: 'atum.agent-routine-command-result/1' }, operation: { enum: ['list', 'create', 'update', 'run', 'delete'] }, outcome: { const: 'error' }, reason: { enum: ['invalid', 'unavailable'] } }),
  ] }
  const identityAndSecrets = [
    'owner', 'ownerPrincipal', 'assistant', 'assistantId', 'assistantPrincipal', 'agent', 'agentPrincipal', 'executor', 'executorId', 'provider', 'cron',
    '*secret*', '*credential*', '*password*', 'auth', '*authorization*', '*token*', 'apiKey', 'api_key', '*api_key*',
    'baseUrl', 'endpoint', 'url',
    'billing', 'funding', 'grant', 'reservation',
  ]
  contract.directions.agent_to_provider = { forbidden_fields: [...identityAndSecrets, 'occurrence', 'occurrenceId', 'definitionDigest', 'state'] }
  contract.directions.provider_to_agent = { forbidden_fields: identityAndSecrets.filter(name => name !== 'cron') }
  contract.messages['agent-routine.command'] = { direction: 'agent_to_provider', schema: ref('agent_routine_command') }
  contract.messages['agent-routine.command-result'] = { direction: 'provider_to_agent', schema: ref('agent_routine_command_result') }
  contract.semantics = {
    interval_schedule: {
      unit: 'elapsed_utc_hours', timezone: 'display_only_for_interval_length',
      first_run_anchor: 'accepted_create_time',
      reanchor: 'accepted_resume_false_to_true_or_schedule_or_timezone_change_time',
      preserved_anchor: 'all_other_updates_preserve_nextRunAt',
      phase_carrier: 'stored_nextRunAt',
      advancement: 'from_prior_scheduled_instant_never_completion',
      missed_slots: 'skip_to_earliest_strictly_future_scheduled_instant',
      bounds: { everyHours: { min: 1, max: 8760, meaning: 'one_year_operational_and_recurring_arithmetic_safety_limit; use_once_or_monthly_for_longer_periods' } },
      owner_route_activation: 'contract_first_until_LA9; emit_interval_only_after_LB8_and_LC7_compatibility',
      older_consumer_rule: 'retain_and_display_unknown_schedule_kinds_as_read_only_unsupported_instead_of_rejecting_the_snapshot',
    },
    executor_command: {
      authenticated_binding: 'server_derives_owner_assistant_and_agent_from_authenticated_executor_binding',
      path_binding: 'path_executorId_must_equal_authenticated_controllerCloudBinding; body_cannot_override',
      idempotency: 'exact_mutation_replay_returns_same_result; same_requestId_with_different_bytes_conflicts',
      legacy_gate: 'legacyState_remains_visible; create_run_and_enabled_update_are_denied_unless_clear',
      cron_spawn_guard: 'sandbox_consumer_refuses_scheduling_when_current_run_was_cron_spawned; not_an_authority_fence',
      pause_resume: 'full_replacement_update_with_enabled_false_or_true',
      failure_results: 'closed_refused_or_error_result; revision_conflict_includes_current_revision',
    },
  }
  const additions = {
    'fixtures/interval-owner-create.request.json': ['routine.create', 'accept', { operation: 'create', requestId: request('21'), title: 'Every six hours', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 6 }, timezone: 'Asia/Ho_Chi_Minh', enabled: true, notifications: true }],
    'fixtures/interval-min.request.json': ['routine.create', 'accept', { operation: 'create', requestId: request('31'), title: 'Hourly', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 1 }, timezone: 'UTC', enabled: true, notifications: true }],
    'fixtures/interval-max.request.json': ['routine.create', 'accept', { operation: 'create', requestId: request('32'), title: 'Annual interval', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 8760 }, timezone: 'UTC', enabled: true, notifications: true }],
    'fixtures/interval-above-max.request.json': ['routine.create', 'reject', { operation: 'create', requestId: request('33'), title: 'Too long', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 8761 }, timezone: 'UTC', enabled: true, notifications: true }, 'variant'],
    'fixtures/interval-zero.request.json': ['routine.create', 'reject', { operation: 'create', requestId: request('22'), title: 'Every six hours', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 0 }, timezone: 'Asia/Ho_Chi_Minh', enabled: true, notifications: true }, 'variant'],
    'fixtures/interval-unknown-field.request.json': ['routine.create', 'reject', { operation: 'create', requestId: request('23'), title: 'Every six hours', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 6, jitterMinutes: 5 }, timezone: 'Asia/Ho_Chi_Minh', enabled: true, notifications: true }, 'variant'],
    'fixtures/agent-command-list.request.json': ['agent-routine.command', 'accept', command('list')],
    'fixtures/agent-command-create.request.json': ['agent-routine.command', 'accept', command('create', { requestId: request('24'), title: 'Every six hours', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 6 }, timezone: 'Asia/Ho_Chi_Minh', enabled: true, notifications: true })],
    'fixtures/agent-command-create-state-injection.request.json': ['agent-routine.command', 'reject', command('create', { requestId: request('34'), routineId: id, revision: 3, title: 'Every six hours', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 6 }, timezone: 'Asia/Ho_Chi_Minh', enabled: true, notifications: true }), 'variant'],
    'fixtures/agent-command-update.request.json': ['agent-routine.command', 'accept', command('update', { requestId: request('25'), routineId: id, expectedRevision: 3, title: 'Every six hours', instruction: 'Check the queue now.', schedule: { kind: 'interval', everyHours: 6 }, timezone: 'Asia/Ho_Chi_Minh', enabled: false, notifications: false })],
    'fixtures/agent-command-update-missing-revision.request.json': ['agent-routine.command', 'reject', command('update', { requestId: request('35'), routineId: id, title: 'Every six hours', instruction: 'Check the queue now.', schedule: { kind: 'interval', everyHours: 6 }, timezone: 'Asia/Ho_Chi_Minh', enabled: false, notifications: false }), 'variant'],
    'fixtures/agent-command-run.request.json': ['agent-routine.command', 'accept', command('run', { requestId: request('26'), routineId: id, expectedRevision: 3 })],
    'fixtures/agent-command-delete.request.json': ['agent-routine.command', 'accept', command('delete', { requestId: request('27'), routineId: id, expectedRevision: 3 })],
    'fixtures/agent-command-list.response.json': ['agent-routine.command-result', 'accept', result('list', { serverTime: 1800000000000, legacyState: 'clear', routines: [routine()] })],
    'fixtures/agent-command-create.response.json': ['agent-routine.command-result', 'accept', result('create', { routine: routine() })],
    'fixtures/agent-command-update.response.json': ['agent-routine.command-result', 'accept', result('update', { routine: routine({ revision: 4, instruction: 'Check the queue now.', enabled: false, notifications: false }) })],
    'fixtures/agent-command-run.response.json': ['agent-routine.command-result', 'accept', result('run', { routine: routine() })],
    'fixtures/agent-command-delete.response.json': ['agent-routine.command-result', 'accept', result('delete', { outcome: 'deleted', routineId: id, revision: 3 })],
    'fixtures/agent-command-invalid.response.json': ['agent-routine.command-result', 'accept', result('create', { outcome: 'error', reason: 'invalid' })],
    'fixtures/agent-command-revision-conflict.response.json': ['agent-routine.command-result', 'accept', result('update', { outcome: 'refused', reason: 'revision_conflict', revision: 4 })],
    'fixtures/agent-command-request-conflict.response.json': ['agent-routine.command-result', 'accept', result('create', { outcome: 'refused', reason: 'request_conflict' })],
    'fixtures/agent-command-legacy-schedules.response.json': ['agent-routine.command-result', 'accept', result('create', { outcome: 'refused', reason: 'legacy_schedules_present' })],
    'fixtures/agent-command-quota.response.json': ['agent-routine.command-result', 'accept', result('create', { outcome: 'refused', reason: 'quota' })],
    'fixtures/agent-command-not-found.response.json': ['agent-routine.command-result', 'accept', result('run', { outcome: 'refused', reason: 'not_found' })],
    'fixtures/agent-command-denied.response.json': ['agent-routine.command-result', 'accept', result('list', { outcome: 'refused', reason: 'denied' })],
    'fixtures/agent-command-unavailable.response.json': ['agent-routine.command-result', 'accept', result('list', { outcome: 'error', reason: 'unavailable' })],
    'fixtures/agent-command-raw-cron.request.json': ['agent-routine.command', 'reject', command('create', { requestId: request('28'), title: 'Every six hours', instruction: 'Check the queue.', schedule: { kind: 'interval', everyHours: 6 }, timezone: 'Asia/Ho_Chi_Minh', enabled: true, notifications: true, cron: '0 */6 * * *' }), 'forbidden_field'],
    'fixtures/agent-command-identity-injection.request.json': ['agent-routine.command', 'reject', command('list', { agentPrincipal: '22800000-0000-4000-8000-000000000002' }), 'forbidden_field'],
    'fixtures/agent-command-token-injection.request.json': ['agent-routine.command', 'reject', command('list', { token: 'not-a-token' }), 'forbidden_field'],
    'fixtures/agent-command-secret-injection.request.json': ['agent-routine.command', 'reject', command('list', { metadata: { private_api_key: 'synthetic-only' } }), 'forbidden_field'],
    'fixtures/agent-command-occurrence-injection.request.json': ['agent-routine.command', 'reject', command('run', { requestId: request('29'), routineId: id, expectedRevision: 3, occurrenceId: request('30'), definitionDigest: 'a'.repeat(64), state: 'claimed' }), 'forbidden_field'],
    'fixtures/agent-command-unknown-field.request.json': ['agent-routine.command', 'reject', command('list', { cursor: 'opaque' }), 'variant'],
    'fixtures/agent-command-malformed-identity.response.json': ['agent-routine.command-result', 'reject', result('list', { serverTime: 1800000000000, legacyState: 'clear', routines: [], agentPrincipal: '22800000-0000-4000-8000-000000000002' }), 'forbidden_field'],
  }
  contract.fixtures = [...base.fixtures, ...Object.entries(additions).map(([file, [message, expect, value, violation]]) => ({ file, message, expect, ...(violation ? { violation } : {}) }))].sort((left, right) => compareText(left.file, right.file))
  contract.pack_files = ['README.md', 'contract.json', ...contract.fixtures.map(entry => entry.file)].sort(compareText)
  const readme = [
    '# `atum.agent-routines/1.1`: interval and executor command amendment', '',
    'This frozen additive pack carries every `atum.agent-routines/1` fixture byte-for-byte. It adds elapsed-time interval schedules and one controller-authenticated executor command route; it does not allocate a migration, alter a runtime, or create a scheduler.', '',
    '## Base and verification', '',
    'The exact `/1` digest is pinned in `contract.json.base.sha256`. Every base fixture is copied unchanged. Rebuild or compare this pack with `node spec/agent-routines/author-pack.mjs --check`; the contract verifier runs both independent standard-library validators.', '',
    '## Interval schedules', '',
    'The new schedule variant is exactly `{kind: "interval", everyHours: <integer>}`. `everyHours` is in the implementation-safety range 1 through 8,760 (one elapsed year), bounding recurring timestamp arithmetic and keeping the cadence operationally inspectable; use `once` or `monthly` for longer periods. An interval denotes elapsed UTC hours, never civil or DST hours. Its timezone remains display data and does not change interval length. Accepted create anchors the first run. Resume from disabled to enabled, or an update that changes schedule or timezone, reanchors at acceptance; every other update preserves the stored `nextRunAt`. The stored `nextRunAt` is the phase carrier. Later runs advance from that prior scheduled instant, never from completion. When execution latency or downtime has elapsed one or more slots, the scheduler skips them and chooses the earliest strictly future scheduled instant, preserving the interval phase.', '',
    'The owner create route accepts the new interval shape contract-first, but runtime emission waits for LA9 plus LB8 and LC7 consumer compatibility. A pre-1.1 consumer that encounters an unknown schedule kind must retain and show that routine as read-only/unsupported instead of rejecting the entire snapshot.', '',
    '## Controller executor command route', '',
    '`POST /cloud/controller/executors/{executorId}/routines/commands` accepts only the closed `atum.agent-routine-command/1` command variants: list (without a request ID), create, full-replacement update, run, and delete. Mutations have a stable `requestId`; update/run/delete additionally have `routineId` and `expectedRevision`. Pause/resume are full-replacement updates using `enabled: false`/`true`.', '',
    'The response is the closed `atum.agent-routine-command-result/1` form: list has `serverTime`, `legacyState`, and routines but no identities; create, update, and run have a routine; delete has outcome, routine ID, and the pre-delete revision. Refused results cover request/revision conflicts, legacy schedules, quota, missing routines, and denial; revision conflict includes the current revision. Error results cover invalid input and temporary unavailability. The server derives owner, assistant, and agent from the authenticated executor binding. The path `executorId` must equal that authenticated `controllerCloudBinding`; the body cannot override it. Command bodies cannot carry identities, executor/provider data, raw cron, secret/credential/password/auth/token/API-key/endpoint fields, billing/funding/grant or reservation data, or occurrence/definition state.', '',
    'An exact mutation replay returns its original result; the same request ID with different bytes conflicts. `legacyState` is still visible; create, run, and an enabled update are denied unless it is clear. The sandbox consumer may refuse scheduling while the current run was cron-spawned, but this existing Hermes behavior is not an authority fence and the command contract does not make it one.', '',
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
const ordered = [...files.entries()].sort(([left], [right]) => compareText(left, right))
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
else console.log(`${check ? 'checked' : 'wrote'} atum.agent-routines/1.1 sha256=${expected.get('PINNED-SHA256').toString('utf8').trim()}`)
