import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => JSON.parse(readFileSync(path, 'utf8'))
const baseRoot = 'spec/agent-routines/v1'
const packRoot = 'spec/agent-routines/v1.1'
const base = read(`${baseRoot}/contract.json`)
const contract = read(`${packRoot}/contract.json`)

test('agent-routines 1.1 carries its frozen base fixtures byte-for-byte and pins its exact base', () => {
  assert.equal(contract.base.contract, 'atum.agent-routines/1')
  assert.equal(contract.base.path, baseRoot)
  assert.equal(contract.base.sha256, readFileSync(`${baseRoot}/PINNED-SHA256`, 'utf8').trim())
  for (const file of base.pack_files.filter(file => file.startsWith('fixtures/'))) {
    assert.deepEqual(readFileSync(`${packRoot}/${file}`), readFileSync(`${baseRoot}/${file}`), file)
  }
})

test('agent-routines 1.1 adds the closed elapsed-UTC interval and executor command forms', () => {
  const interval = contract.types.schedule.anyOf.find(shape => shape.required?.kind?.const === 'interval')
  assert.deepEqual(interval, { type: 'object', required: { kind: { const: 'interval' }, everyHours: { ref: 'interval_hours' } } })
  assert.deepEqual(contract.types.interval_hours, { type: 'integer', min: 1, max: 8760 })
  assert.deepEqual(contract.semantics.interval_schedule, {
    unit: 'elapsed_utc_hours',
    timezone: 'display_only_for_interval_length',
    first_run_anchor: 'accepted_create_time',
    reanchor: 'accepted_resume_false_to_true_or_schedule_or_timezone_change_time',
    preserved_anchor: 'all_other_updates_preserve_nextRunAt',
    phase_carrier: 'stored_nextRunAt',
    advancement: 'from_prior_scheduled_instant_never_completion',
    missed_slots: 'skip_to_earliest_strictly_future_scheduled_instant',
    bounds: { everyHours: { min: 1, max: 8760, meaning: 'one_year_operational_and_recurring_arithmetic_safety_limit; use_once_or_monthly_for_longer_periods' } },
    owner_route_activation: 'contract_first_until_LA9; emit_interval_only_after_LB8_and_LC7_compatibility',
    older_consumer_rule: 'retain_and_display_unknown_schedule_kinds_as_read_only_unsupported_instead_of_rejecting_the_snapshot',
  })
  assert.deepEqual(contract.routes.operations['POST /cloud/controller/executors/{executorId}/routines/commands'], ['agent-routine.command', 'agent-routine.command-result'])
  assert.equal(contract.messages['agent-routine.command'].direction, 'agent_to_provider')
  assert.equal(contract.messages['agent-routine.command-result'].direction, 'provider_to_agent')
  for (const key of ['agentPrincipal', '*token*', '*api_key*', 'baseUrl', 'occurrence', 'occurrenceId', 'definitionDigest', 'state']) {
    assert.ok(contract.directions.agent_to_provider.forbidden_fields.includes(key), key)
  }
  for (const key of ['agentPrincipal', '*token*', '*api_key*', 'baseUrl']) {
    assert.ok(contract.directions.provider_to_agent.forbidden_fields.includes(key), key)
  }
  assert.match(contract.semantics.executor_command.cron_spawn_guard, /not_an_authority_fence/u)
  assert.match(contract.semantics.executor_command.path_binding, /controllerCloudBinding/u)
  const outcomes = contract.types.agent_routine_command_result.anyOf
  assert.ok(outcomes.some(shape => shape.required?.outcome?.const === 'refused' && shape.required?.reason?.const === 'revision_conflict' && shape.required?.revision?.ref === 'revision'))
  assert.ok(outcomes.some(shape => shape.required?.outcome?.const === 'error' && shape.required?.reason?.enum?.includes('unavailable')))
})

test('agent-routines 1.1 freezes revision, bound, and closed failure examples', () => {
  assert.equal(read(`${packRoot}/fixtures/agent-command-run.response.json`).routine.revision, 3)
  assert.equal(read(`${packRoot}/fixtures/agent-command-delete.response.json`).revision, 3)
  assert.deepEqual(read(`${packRoot}/fixtures/agent-command-update.response.json`).routine, {
    id: '22800000-0000-4000-8000-000000000003',
    title: 'Every six hours',
    instruction: 'Check the queue now.',
    schedule: { kind: 'interval', everyHours: 6 },
    timezone: 'Asia/Ho_Chi_Minh',
    enabled: false,
    notifications: false,
    revision: 4,
    nextRunAt: 1800021600000,
    lastRun: null,
  })
  assert.equal(read(`${packRoot}/fixtures/interval-min.request.json`).schedule.everyHours, 1)
  assert.equal(read(`${packRoot}/fixtures/interval-max.request.json`).schedule.everyHours, 8760)
  assert.equal(read(`${packRoot}/fixtures/interval-above-max.request.json`).schedule.everyHours, 8761)
  const reasons = contract.fixtures
    .filter(entry => entry.file.startsWith('fixtures/agent-command-') && entry.file.endsWith('.response.json'))
    .map(entry => read(`${packRoot}/${entry.file}`).reason)
    .filter(Boolean)
  assert.deepEqual(new Set(reasons), new Set([
    'invalid', 'revision_conflict', 'request_conflict', 'legacy_schedules_present',
    'quota', 'not_found', 'denied', 'unavailable',
  ]))
})

test('agent-routines 1.1 authoring generator has no drift', () => {
  assert.doesNotMatch(readFileSync('spec/agent-routines/author-pack.mjs', 'utf8'), /localeCompare/u)
  execFileSync(process.execPath, ['spec/agent-routines/author-pack.mjs', '--check'], { stdio: 'pipe' })
})
